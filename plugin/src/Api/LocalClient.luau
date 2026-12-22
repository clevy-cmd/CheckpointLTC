--!strict

local Config = require(script.Parent.Parent.Config)
local Reconciliation = require(script.Parent.Parent.State.Reconciliation)
local LocalFormats = require(script.Parent.Parent.State.LocalFormats)
local HttpService = game:GetService("HttpService")

local LocalClient = {}

function LocalClient.new(workspace: any, userId: number): any
	local self: any = {}
	local copy = Reconciliation.copy
	local function success(data: any): any
		return { ok = true, status = 200, data = copy(data) }
	end
	local function failure(code: string, message: string, status: number?): any
		return { ok = false, error = { code = code, message = message, status = status or 0 } }
	end
	local function write(kind: string, listId: string?, itemId: string?, fields: any): any
		local ok, problem = workspace.commit(kind, listId, itemId, fields)
		return if ok then nil else failure("local_storage", problem or "Studio could not confirm saving this change.")
	end
	local function detail(list: any): any
		local items, done = {}, 0
		for _, item in list.items do
			if not item.deleted then
				local taskItem = copy(item)
				taskItem.listId, taskItem.listTitle, taskItem.updatedBy = list.id, list.title, userId
				taskItem.assigneeIds, taskItem.commentCount = taskItem.assigneeIds or {}, 0
				table.insert(items, taskItem)
				done += if taskItem.done then 1 else 0
			end
		end
		table.sort(items, function(a, b)
			return if a.position == b.position then a.id < b.id else a.position < b.position
		end)
		local summary = copy(list)
		summary.items, summary.base = nil, nil
		summary.ownerId, summary.itemCount, summary.doneCount = userId, #items, done
		summary.archived = summary.archived == true
		summary.autoAssignees = {}
		return {
			list = summary,
			items = items,
			revision = list.revision or 1,
			role = "owner",
			assigned = false,
			members = {},
			assignments = {},
			people = copy(list.people or {}),
			presence = {},
		}
	end
	local function home(state: any): any
		local mine = {}
		for _, list in state.lists do
			if not list.deleted and not list.purged and not list.aliasOf then
				local data = detail(list)
				local summary = data.list
				summary.role, summary.revision, summary.unseen = "owner", data.revision, 0
				table.insert(mine, summary)
			end
		end
		return { mine = mine, assigned = {}, opened = {} }
	end
	local function findList(id: string): any
		local lists = workspace.read().lists
		local currentId = id
		for _ = 1, #lists + 1 do
			local nextId = nil
			for _, list in lists do
				if list.id == currentId and not list.purged then
					if list.aliasOf then
						nextId = list.aliasOf
					else
						return list
					end
				end
			end
			if not nextId then
				return nil
			end
			currentId = nextId
		end
		return nil
	end
	local function findItem(id: string): (any, any)
		for _, list in workspace.read().lists do
			if not list.purged and not list.aliasOf then
				for _, item in list.items do
					if item.id == id and not item.purged then
						return item, list
					end
				end
			end
		end
		return nil, nil
	end
	local function newList(title: string, seed: any?): (any, any)
		local id = "local-list:" .. HttpService:GenerateGUID(false)
		local operations: any = {
			{
				kind = "createList",
				listId = id,
				fields = { title = title, archived = false, updatedAt = DateTime.now().UnixTimestampMillis },
			},
		}
		for index, item in seed or {} do
			local fields = copy(item)
			fields.position = index
			table.insert(operations, {
				kind = "addItem",
				listId = id,
				itemId = "local-task:" .. HttpService:GenerateGUID(false),
				fields = fields,
			})
		end
		local problem = write("batch", id, nil, { operations = operations, creating = true })
		return if problem then nil else findList(id), problem
	end
	local function addItem(list: any, fields: any): any
		local valid, normalized = pcall(LocalFormats.item, fields)
		if not valid then
			return failure("bad_request", tostring(normalized))
		end
		local id = "local-task:" .. HttpService:GenerateGUID(false)
		local payload = normalized
		payload.position = #list.items + 1
		if fields.assigneeIds and (type(fields.assigneeIds) ~= "table" or #fields.assigneeIds > 0) then
			return failure("online_required", "Log in with Roblox to assign people to tasks.")
		end
		local problem = write("addItem", list.id, id, payload)
		local item = findItem(id)
		return problem or success({ item = item })
	end
	function self.request(method: string, path: string, payload: any?): any
		workspace.refresh()
		local state = workspace.read()
		local route = string.match(path, "^[^?]+") or path
		route = string.gsub(route, "%%(%x%x)", function(hex)
			return string.char(tonumber(hex, 16) :: number)
		end)
		local body = payload or {}
		if route == "/v1/lists/open" then
			return failure("online_required", "Log in with Roblox to use this online list feature.")
		end
		if route == "/v1/lists/import" then
			local ok, parsed = pcall(LocalFormats.decode, body.format, body.content)
			if not ok then
				return failure("bad_request", tostring(parsed))
			end
			local list, problem = newList(parsed.title, parsed.items)
			return problem or success(detail(list))
		elseif route == "/v1/lists/templates" then
			local templates = {}
			for id, template in LocalFormats.templates do
				table.insert(templates, { key = id, title = template.title })
			end
			return success({ templates = templates })
		end
		if route == "/v1/me" then
			return success({ userId = userId, limits = Config.fallbackLimits, environment = "local", localMode = true })
		elseif route == "/v1/preferences" then
			if method == "PATCH" then
				local problem = write("preferences", nil, nil, body)
				if problem then
					return problem
				end
			end
			return success({ preferences = workspace.read().prefs })
		elseif route == "/v1/lists" then
			if method == "GET" then
				return success(home(state))
			end
			local template = body.template and LocalFormats.templates[body.template]
			if body.template and not template then
				return failure("bad_request", "That template is unavailable.")
			end
			local title = body.title or (template and template.title) or "Untitled list"
			if
				type(title) ~= "string"
				or not string.find(title, "%S")
				or #title > Config.fallbackLimits.titleMaxLength
			then
				return failure("bad_request", "Enter a list name within the text limit.")
			end
			local seed = {}
			for _, section in if template then template.sections else {} do
				for _, taskText in section.items do
					table.insert(seed, { text = taskText, section = section.name, done = false, priority = 0 })
				end
			end
			local list, problem = newList(title, seed)
			return problem or success(detail(list))
		elseif route == "/v1/poll" then
			local list = body.listId and findList(body.listId)
			return success({
				home = home(state),
				notifications = { notifications = {}, unread = 0 },
				changes = if list and not list.deleted then detail(list) else nil,
			})
		elseif route == "/v1/notifications" and method == "GET" then
			return success({ notifications = {}, unread = 0 })
		elseif route == "/v1/tasks/mine" or route == "/v1/search" then
			local items = {}
			local function parameter(name: string): string?
				return string.match(path, "[?&]" .. name .. "=([^&]*)")
			end
			local query = parameter("q") or ""
			query = string.lower((string.gsub(query, "%%(%x%x)", function(hex)
				return string.char(tonumber(hex, 16) :: number)
			end)))
			for _, list in state.lists do
				if not list.deleted and not list.purged and not list.aliasOf then
					for _, item in detail(list).items do
						local textMatches = query == ""
							or string.find(string.lower(item.text .. " " .. (item.notes or "")), query, 1, true)
						local doneFilter, priorityFilter, labelFilter =
							parameter("done"), parameter("priority"), parameter("label")
						if
							textMatches
							and (not doneFilter or item.done == (doneFilter == "true"))
							and (not priorityFilter or item.priority == tonumber(priorityFilter))
							and (not labelFilter or item.label == labelFilter)
						then
							table.insert(items, item)
						end
					end
				end
			end
			return success({ items = items })
		elseif route == "/v1/trash" and method == "GET" then
			local lists, items = {}, {}
			for _, list in state.lists do
				if list.purged or list.aliasOf then
					continue
				end
				if list.deleted then
					local summary = detail(list).list
					summary.deletedAt = list.updatedAt
					table.insert(lists, summary)
				else
					for _, item in list.items do
						if item.deleted and not item.purged then
							local entry = copy(item)
							entry.listTitle, entry.deletedAt = list.title, item.updatedAt
							table.insert(items, entry)
						end
					end
				end
			end
			return success({ lists = lists, items = items })
		elseif string.match(route, "^/v1/trash/") then
			local restore = route == "/v1/trash/restore"
			local all = route == "/v1/trash/empty"
			for _, list in state.lists do
				if table.find(body.lists or {}, list.id) or all and list.deleted then
					local problem = write(
						"patch",
						list.id,
						nil,
						if restore then { deleted = false } else { purged = true, deleted = true }
					)
					if problem then
						return problem
					end
				end
				for _, item in list.items do
					if table.find(body.items or {}, item.id) or all and item.deleted then
						local problem = write(
							"patch",
							list.id,
							item.id,
							if restore then { deleted = false } else { purged = true, deleted = true }
						)
						if problem then
							return problem
						end
					end
				end
			end
			return success({ restored = restore, deleted = not restore })
		end
		local listId, listAction = string.match(route, "^/v1/lists/([^/]+)/?(.*)$")
		if listId then
			local list = findList(listId)
			if not list or list.deleted and listAction ~= "restore" then
				return failure("not_found", "This local list is in trash or is unavailable.", 404)
			end
			if listAction == "" then
				if method == "PATCH" then
					for field in body do
						if not table.find(Reconciliation.listFields, field) then
							return failure("online_required", "Log in with Roblox to manage people or sharing.")
						end
					end
					if
						body.title ~= nil
						and (
							type(body.title) ~= "string"
							or not string.find(body.title, "%S")
							or #body.title > Config.fallbackLimits.titleMaxLength
						)
					then
						return failure("bad_request", "Enter a list name within the text limit.")
					end
					if body.archived ~= nil and type(body.archived) ~= "boolean" then
						return failure("bad_request", "Archive status must be true or false.")
					end
					if
						body.placeId ~= nil
						and body.placeId ~= "@@checkpointltc.null@@"
						and (
							type(body.placeId) ~= "number"
							or body.placeId <= 0
							or body.placeId % 1 ~= 0
							or body.placeId > 9007199254740991
						)
					then
						return failure("bad_request", "The linked place is invalid.")
					end
					local problem = write("patch", listId, nil, body)
					if problem then
						return problem
					end
				elseif method == "DELETE" then
					local problem = write("patch", listId, nil, { deleted = true })
					return problem or success({ deleted = true, restorableUntil = 0 })
				end
				return success(detail(findList(listId)))
			elseif listAction == "changes" then
				return success(detail(list))
			elseif listAction == "restore" then
				local problem = write("patch", listId, nil, { deleted = false })
				return problem or success(detail(findList(listId)))
			elseif listAction == "seen" or listAction == "presence" then
				return success({ saved = true })
			elseif listAction == "items" and method == "POST" then
				return addItem(list, body)
			elseif listAction == "duplicate" then
				local seed = {}
				for _, item in detail(list).items do
					table.insert(seed, LocalFormats.item(item))
				end
				local created, problem = newList(if #list.title <= 55 then list.title .. " copy" else list.title, seed)
				if problem then
					return problem
				end
				return success(detail(findList(created.id)))
			elseif listAction == "undo" then
				local saved, problem = workspace.undo(listId)
				return if saved then success(detail(findList(listId))) else failure("conflict", problem)
			elseif listAction == "export" then
				return success({ content = LocalFormats.encode(body.format or "json", list) })
			end
		end
		local itemId, itemAction = string.match(route, "^/v1/items/([^/]+)/?(.*)$")
		if itemId then
			local item, list = findItem(itemId)
			if not item then
				return failure("not_found", "This local task is unavailable.", 404)
			end
			if itemAction == "comments" and method == "GET" then
				return success({ comments = {} })
			elseif itemAction == "" and method == "GET" then
				return success({ item = item })
			elseif itemAction == "" and method == "DELETE" then
				local problem = write("patch", list.id, itemId, { deleted = true })
				return problem
					or success({ deleted = true, restorableUntil = 0, revision = findList(list.id).revision })
			elseif itemAction == "restore" then
				local problem = write("patch", list.id, itemId, { deleted = false })
				return problem or success({ item = findItem(itemId) })
			elseif itemAction == "split" then
				if body.version and body.version ~= item.version then
					return failure("conflict", "This task changed. Open the current version before splitting.", 409)
				end
				if type(body.parts) ~= "table" or #body.parts < 2 or #body.parts > 10 then
					return failure("bad_request", "Split a task into 2 to 10 parts.")
				end
				local operations = {
					{
						kind = "patch",
						listId = list.id,
						itemId = itemId,
						fields = { deleted = true },
						before = { deleted = item.deleted or "@@checkpointltc.null@@" },
					},
				}
				local nextPosition = item.position + 1
				for _, candidate in list.items do
					if not candidate.deleted and candidate.position > item.position then
						nextPosition = math.min(nextPosition, candidate.position)
					end
				end
				for index, part in body.parts do
					local raw = copy(item)
					raw.text, raw.done = part, false
					local ok, fields = pcall(LocalFormats.item, raw)
					if not ok then
						return failure("bad_request", tostring(fields))
					end
					fields.position = item.position + (nextPosition - item.position) * index / (#body.parts + 1)
					table.insert(operations, {
						kind = "addItem",
						listId = list.id,
						itemId = "local-task:" .. HttpService:GenerateGUID(false),
						fields = fields,
					})
				end
				local problem = write("batch", list.id, nil, { operations = operations })
				return problem or success(detail(findList(list.id)))
			elseif itemAction == "" and method == "PATCH" then
				if body.assigneeIds ~= nil then
					return failure("online_required", "Log in with Roblox to assign people to tasks.")
				end
				if body.version and body.version ~= item.version then
					return {
						ok = false,
						error = {
							code = "conflict",
							message = "This task changed in another Studio window. Review the current version.",
							status = 409,
							body = { item = item },
						},
					}
				end
				local fields = {}
				local merged = copy(item)
				for field, value in body do
					if field ~= "version" and not table.find(Reconciliation.itemFields, field) then
						return failure("bad_request", "That task field is unavailable.")
					end
					merged[field] = if value == "@@checkpointltc.null@@" then nil else value
				end
				local valid, normalized = pcall(LocalFormats.item, merged)
				if not valid then
					return failure("bad_request", tostring(normalized))
				end
				if
					body.position ~= nil
					and (
						type(body.position) ~= "number"
						or body.position ~= body.position
						or math.abs(body.position) == math.huge
					)
				then
					return failure("bad_request", "Task order is invalid.")
				end
				for _, field in Reconciliation.itemFields do
					if body[field] ~= nil then
						fields[field] = if field == "position"
							then body[field]
							elseif normalized[field] == nil then "@@checkpointltc.null@@"
							else normalized[field]
					end
				end
				local problem = write("patch", list.id, itemId, fields)
				return problem or success({ item = findItem(itemId) })
			elseif itemAction == "move" then
				local above = body.aboveId and findItem(body.aboveId)
				local below = body.belowId and findItem(body.belowId)
				local position = if above and below
					then (above.position + below.position) / 2
					elseif above then above.position + 1
					elseif below then below.position - 1
					else item.position
				local fields: any = { position = position }
				if body.section ~= nil then
					fields.section = body.section
				end
				local problem = write("patch", list.id, itemId, fields)
				return problem or success({ item = findItem(itemId) })
			end
		end
		return failure("online_required", "Log in with Roblox to use this online feature.")
	end
	function self.status(): any
		return { storageWarning = workspace.warning(), conflicts = workspace.read().conflicts }
	end
	function self.resolveListId(id: string): string
		local list = findList(id)
		return if list then list.id else id
	end
	return self
end

return LocalClient
