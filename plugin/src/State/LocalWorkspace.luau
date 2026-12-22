--!strict

local Auth = require(script.Parent.Parent.Api.Auth)
local LocalJournal = require(script.Parent.LocalJournal)
local Reconciliation = require(script.Parent.Reconciliation)
local HttpService = game:GetService("HttpService")

local LocalWorkspace = {}

function LocalWorkspace.new(scope: string, dependencies: any?): any
	local deps = dependencies or {}
	local auth, http = deps.Auth or Auth, deps.HttpService or HttpService
	local copy, equal = Reconciliation.copy, Reconciliation.equal
	local function sameContent(a: any, b: any): boolean
		local function normalized(value: any): any
			if type(value) ~= "table" then
				return value
			end
			local result = copy(value)
			result.revision, result.version = nil, nil
			for _, item in result.items or {} do
				item.version = nil
			end
			return result
		end
		return equal(normalized(a), normalized(b))
	end
	local journalModule = deps.LocalJournal or LocalJournal
	local options = table.clone(deps.journalOptions or {})
	local function receipt(stamp: string): string
		return "localWorkspaceCovered:" .. scope .. ":" .. stamp
	end
	options.reclaimable = function(record: any): boolean
		return auth.getSetting(receipt(record.stamp)) == true
	end
	local journal = journalModule.new(auth, "localWorkspaceV1:" .. scope, options)
	local events, state, records = {}, nil, {}
	local warning, corrupt = false, false
	local rejected = {}
	local self: any = {}
	local function restoreArrays(value: any): any
		if type(value) ~= "table" then
			return value
		end
		local count, maximum, array = 0, 0, true
		for key in value do
			local number = tonumber(key)
			if not number or number < 1 or number % 1 ~= 0 then
				array = false
				break
			end
			count, maximum = count + 1, math.max(maximum, number)
		end
		array = array and count == maximum
		local result = {}
		for key, child in value do
			result[if array then tonumber(key) else key] = restoreArrays(child)
		end
		return result
	end
	local function rebuild(): any
		local ordered = {}
		for _, event in events do
			table.insert(ordered, event)
		end
		table.sort(ordered, function(a, b)
			return if a.clock == b.clock then a.id < b.id else a.clock < b.clock
		end)
		local nextState: any =
			{ schema = 1, scope = scope, revision = #ordered, lists = {}, prefs = {}, conflicts = {}, clock = 0 }
		local lists, resolved, undone, listClocks, itemClocks = {}, {}, {}, {}, {}
		for _, event in ordered do
			if event.listId then
				listClocks[event.listId] = math.max(listClocks[event.listId] or 0, event.clock)
			end
			if event.itemId then
				itemClocks[event.itemId] = math.max(itemClocks[event.itemId] or 0, event.clock)
			end
			for _, operation in if event.kind == "batch" then event.fields.operations else {} do
				if operation.itemId then
					itemClocks[operation.itemId] = math.max(itemClocks[operation.itemId] or 0, event.clock)
				end
			end
			if event.kind == "undo" then
				undone[event.fields.eventId] = true
			end
		end
		local expanded = {}
		for _, event in ordered do
			if undone[event.id] then
				continue
			end
			if event.kind == "batch" then
				for index, operation in event.fields.operations do
					local nested = copy(operation)
					nested.id, nested.clock, nested.time = event.id .. ":" .. index, event.clock, event.time
					table.insert(expanded, nested)
				end
			else
				table.insert(expanded, event)
			end
		end
		ordered = expanded
		for _, event in ordered do
			if event.kind == "resolve" or event.kind == "resolveSnapshot" then
				resolved[event.issueId] = true
			end
		end
		for _, event in ordered do
			nextState.clock = math.max(nextState.clock, event.clock)
			if event.kind == "undo" then
				continue
			end
			local list = lists[event.listId]
			if event.kind == "createList" then
				if not list then
					list = copy(event.fields)
					list.id, list.items, list.version = event.listId, {}, 1
					lists[event.listId] = list
				end
			elseif event.kind == "capture" then
				local dirty = list and list.dirty
				for _, item in if list then list.items else {} do
					dirty = dirty or (not item.localOnly and item.dirty)
				end
				if not dirty then
					lists[event.listId] = copy(event.fields)
				end
			elseif event.kind == "preferences" then
				for field, value in event.fields do
					nextState.prefs[field] = copy(value)
				end
			elseif event.kind == "sync" then
				nextState.sync = copy(event.fields)
			elseif event.kind == "acknowledge" then
				if sameContent(list, event.fields.before) then
					lists[event.listId] = copy(event.fields.after)
					for id, other in lists do
						if
							id == event.listId
							or other.remoteId ~= event.fields.after.remoteId
							or not other.remoteId
						then
							continue
						end
						local dirty = other.dirty
						for _, item in other.items do
							dirty = dirty or item.dirty
						end
						if not dirty then
							other.aliasOf = event.listId
						end
					end
				elseif not resolved[event.id] then
					table.insert(nextState.conflicts, {
						id = event.id,
						kind = "local_consolidation",
						listId = event.listId,
						localValue = copy(list),
						online = copy(event.fields.after),
					})
				end
			elseif event.kind == "resolveSnapshot" then
				if not event.fields.before or sameContent(list, event.fields.before) then
					lists[event.listId] = copy(event.fields.list)
				elseif not resolved[event.id] then
					table.insert(nextState.conflicts, {
						id = event.id,
						kind = "local_consolidation",
						listId = event.listId,
						localValue = copy(list),
						online = copy(event.fields.list),
					})
				end
			elseif event.kind == "claim" then
				if not nextState.accountId or nextState.accountId == event.fields.accountId then
					nextState.accountId = event.fields.accountId
				end
			elseif event.kind == "adopt" then
				for _, incoming in event.fields.lists do
					if not lists[incoming.id] then
						lists[incoming.id] = copy(incoming)
					end
				end
			elseif list then
				local target = list
				if event.itemId then
					target = nil
					for _, item in list.items do
						if item.id == event.itemId then
							target = item
							break
						end
					end
					if not target and event.kind == "addItem" then
						target = { id = event.itemId, listId = list.id, version = 0 }
						table.insert(list.items, target)
					end
				end
				if target then
					for field, after in event.fields do
						local before = event.before and event.before[field]
						local current = if target[field] == nil then "@@checkpointltc.null@@" else target[field]
						local issueId = event.id .. ":" .. field
						if before ~= nil and not equal(current, before) and not equal(current, after) then
							if not resolved[issueId] then
								table.insert(nextState.conflicts, {
									id = issueId,
									listId = list.id,
									itemId = event.itemId,
									field = field,
									localValue = copy(after),
									online = copy(current),
									kind = "local_window",
								})
							end
							continue
						end
						target[field] = if after == "@@checkpointltc.null@@" then nil else copy(after)
					end
					target.version = (target.version or 0) + 1
					target.updatedAt = event.time
					target.dirty = true
					list.revision = (list.revision or 0) + 1
				end
			end
		end
		for _, list in lists do
			list.revision = (list.cloudRevision or 0) + (listClocks[list.id] or 0) + 1
			for _, item in list.items do
				item.version = ((item.base and item.base.version) or 0) + (itemClocks[item.id] or 0) + 1
			end
			table.insert(nextState.lists, list)
		end
		local conflicts = {}
		for _, issue in nextState.conflicts do
			local target = lists[issue.listId]
			if issue.field and issue.itemId then
				local found = nil
				for _, item in if target then target.items else {} do
					if item.id == issue.itemId then
						found = item
					end
				end
				target = found
			end
			if issue.field and target then
				issue.online = if target[issue.field] == nil
					then "@@checkpointltc.null@@"
					else copy(target[issue.field])
				if not equal(issue.online, issue.localValue) then
					table.insert(conflicts, issue)
				end
			elseif not issue.field and target then
				issue.localValue = copy(target)
				table.insert(conflicts, issue)
			end
		end
		nextState.conflicts = conflicts
		table.sort(nextState.lists, function(a, b)
			return a.id < b.id
		end)
		return nextState
	end
	function self.refresh(): any
		records = journal.scan(1)
		for _, record in records do
			local payload = record.payload
			if payload.encoding == "json" then
				local decoded, data = pcall(http.JSONDecode, http, payload.contents)
				payload = if decoded and type(data) == "table" then data else {}
			else
				payload = restoreArrays(payload)
			end
			if type(payload.events) == "table" then
				for _, event in payload.events do
					if
						type(event) == "table"
						and type(event.id) == "string"
						and type(event.clock) == "number"
						and type(event.kind) == "string"
						and type(event.fields) == "table"
					then
						if events[event.id] and not equal(events[event.id], event) then
							warning, corrupt = true, true
						end
						events[event.id] = events[event.id] or copy(event)
					else
						warning, corrupt = true, true
					end
				end
			else
				warning, corrupt = true, true
			end
		end
		if #records == 0 and auth.getSetting("localWorkspaceExists:" .. scope) == true and next(events) == nil then
			warning, corrupt = true, true
		end
		state = rebuild()
		return copy(state)
	end
	function self.read(): any
		return copy(state or self.refresh())
	end
	function self.warning(): boolean
		return warning
	end
	function self.commit(
		kind: string,
		listId: string?,
		itemId: string?,
		fields: any,
		issueId: string?
	): (boolean, string?)
		local beforeState = self.read()
		self.refresh()
		if kind == "resolveSnapshot" then
			fields = copy(fields)
			for _, list in beforeState.lists do
				if list.id == listId then
					fields.before = copy(list)
				end
			end
			local current = nil
			for _, list in state.lists do
				if list.id == listId then
					current = list
				end
			end
			if not fields.before or not sameContent(current, fields.before) then
				return false, "This list changed again. Review its current contents before choosing."
			end
		end
		if kind == "claim" and state.accountId and state.accountId ~= fields.accountId then
			return false, "This local workspace is already associated with another Roblox account."
		end
		local before = {}
		for _, list in beforeState.lists do
			if list.id == listId then
				local target = list
				if itemId then
					target = nil
					for _, item in list.items do
						if item.id == itemId then
							target = item
						end
					end
				end
				for field in fields do
					before[field] = if target and target[field] ~= nil
						then copy(target[field])
						else "@@checkpointltc.null@@"
				end
			end
		end
		local event = {
			id = http:GenerateGUID(false),
			clock = state.clock + 1,
			time = (deps.clock or DateTime.now)(),
			kind = kind,
			listId = listId,
			itemId = itemId,
			fields = copy(fields),
			before = before,
			issueId = issueId,
		}
		if typeof(event.time) == "DateTime" then
			event.time = event.time.UnixTimestampMillis
		end
		local saved = {}
		for _, existing in events do
			table.insert(saved, existing)
		end
		local retrying = {}
		if kind == "save" then
			for _, pending in rejected do
				local draft = copy(pending)
				draft.clock = state.clock + #retrying + 1
				table.insert(retrying, draft)
				table.insert(saved, draft)
			end
			event.clock = state.clock + #retrying + 1
		end
		table.insert(saved, event)
		local ok, encoded = pcall(http.JSONEncode, http, { events = saved })
		if not ok or #encoded > (deps.maxBytes or 4 * 1024 * 1024) then
			if kind ~= "save" then
				table.insert(rejected, copy(event))
			end
			warning = true
			return false,
				"This local workspace needs a backup before it can grow further. Your saved work has been kept."
		end
		if corrupt then
			return false, "Some local data could not be read. Keep this window open and export a recovery copy."
		end
		if not journal.write(1, { encoding = "json", contents = encoded }, true) then
			for _, draft in retrying do
				events[draft.id] = draft
			end
			if kind == "save" then
				rejected = {}
			end
			events[event.id] = event
			state = rebuild()
			warning = true
			return false, "Studio could not confirm saving this change. Keep this window open and retry the save."
		end
		for _, draft in retrying do
			events[draft.id] = draft
		end
		if kind == "save" then
			rejected = {}
		end
		events[event.id] = event
		state = rebuild()
		warning = #rejected > 0
		auth.setSetting("localWorkspaceExists:" .. scope, true)
		for _, record in records do
			if record.owner ~= journal.owner then
				auth.setSetting(receipt(record.stamp), true)
			end
		end
		return true, nil
	end
	function self.capture(detail: any, accountId: number): (boolean, string?)
		local current = self.read()
		if current.accountId and current.accountId ~= accountId then
			return false, "This local workspace belongs to another account."
		end
		if detail.role ~= "owner" then
			return true, nil
		end
		if not current.accountId then
			local saved, problem = self.commit("claim", nil, nil, { accountId = accountId })
			if not saved then
				return false, problem
			end
		end
		local previous = nil
		for _, candidate in current.lists do
			if candidate.remoteId == detail.list.id and not candidate.aliasOf then
				previous = candidate
			end
		end
		if previous and previous.base and previous.cloudRevision == detail.revision then
			return true, nil
		end
		local list = copy(detail.list)
		list.people = copy(detail.people or {})
		list.id, list.remoteId, list.base = "local-list:remote:" .. detail.list.id, detail.list.id, copy(detail.list)
		list.items, list.revision, list.version = {}, detail.revision, detail.revision
		list.cloudRevision = detail.revision
		if previous then
			list.id = previous.id
		end
		for _, item in detail.items do
			local localItem = copy(item)
			localItem.id, localItem.listId = "local-task:remote:" .. item.id, list.id
			localItem.remoteId, localItem.base = item.id, copy(item)
			for _, old in if previous then previous.items else {} do
				if old.remoteId == item.id then
					localItem.id = old.id
				end
			end
			table.insert(list.items, localItem)
		end
		return self.commit("capture", list.id, nil, list)
	end
	function self.export(): string
		local all = {}
		for _, event in events do
			table.insert(all, copy(event))
		end
		return http:JSONEncode({
			schema = 1,
			scope = scope,
			workspace = self.read(),
			events = all,
			unconfirmed = warning,
			rejected = copy(rejected),
		})
	end
	function self.undo(listId: string): (boolean, string?)
		self.refresh()
		if #state.conflicts > 0 then
			return false, "Review the changes from other Studio windows before undoing."
		end
		local skipped, latest = {}, nil
		for _, event in events do
			if event.kind == "undo" then
				skipped[event.fields.eventId] = true
			end
		end
		for _, event in events do
			if
				event.listId == listId
				and not skipped[event.id]
				and not (event.kind == "batch" and event.fields.creating)
				and (
					event.kind == "patch"
					or event.kind == "addItem"
					or event.kind == "batch"
					or event.kind == "capture"
					or event.kind == "acknowledge"
				)
			then
				if not latest or event.clock > latest.clock or event.clock == latest.clock and event.id > latest.id then
					latest = event
				end
			end
		end
		if not latest or latest.kind == "capture" or latest.kind == "acknowledge" then
			return false, "There is no local change to undo on this list."
		end
		return self.commit("undo", listId, latest.itemId, { eventId = latest.id })
	end
	function self.adopt(source: any, accountId: number): (boolean, string?)
		if source.accountId and source.accountId ~= accountId then
			return false, "This local work belongs to another account."
		end
		if self.read().accountId and self.read().accountId ~= accountId then
			return false, "This destination belongs to another account."
		end
		local known, missing = {}, {}
		for _, list in self.read().lists do
			known[list.id] = true
		end
		for _, list in source.lists do
			if not known[list.id] then
				table.insert(missing, copy(list))
			end
		end
		if #missing == 0 then
			return true, nil
		end
		local saved, problem = self.commit("claim", nil, nil, { accountId = accountId })
		if not saved then
			return false, problem
		end
		return self.commit("adopt", nil, nil, { lists = missing })
	end
	self.refresh()
	return self
end

return LocalWorkspace
