--!strict

local Client = require(script.Parent.Parent.Api.Client)
local Reconciliation = require(script.Parent.Reconciliation)
local HttpService = game:GetService("HttpService")

local Consolidation = {}

function Consolidation.new(workspace: any, changed: (any) -> (), dependencies: any?): any
	local deps = dependencies or {}
	local client, http = deps.Client or Client, deps.HttpService or HttpService
	local copy, equal = Reconciliation.copy, Reconciliation.equal
	local epoch = client.generation()
	local decisions = copy((workspace.read().sync or {}).decisions or {})
	local snapshot, cloud, plan, original = nil, nil, nil, nil
	local status: any = { stage = "idle", percent = 0, message = "Ready to compare local and online work." }
	local paused, busy = false, false
	local lastListId: string? = nil
	local self: any = {}
	local function current(): boolean
		return epoch == client.generation() and client.hasSession()
	end
	local function publish(stage: string, percent: number, message: string)
		status = {
			lastListId = lastListId,
			stage = stage,
			percent = percent,
			message = message,
			plan = plan,
			issue = plan and plan.conflicts[1],
			busy = busy,
		}
		if current() then
			changed(copy(status))
		end
	end
	local function demand(result: any): any
		if not current() or not client.isResultCurrent(result) then
			error("The sign in changed. Your local work has been kept.", 0)
		end
		if not result.ok then
			error(result.error.message, 0)
		end
		return result.data
	end
	local function save(fields: any)
		fields.decisions = copy(decisions)
		local ok, problem = workspace.commit("sync", nil, nil, fields)
		if not ok then
			error(problem or "Studio could not save consolidation progress.", 0)
		end
	end
	local function ack(source: any, before: any, detail: any, bindings: any)
		if not detail then
			local deleted = copy(source)
			deleted.deleted, deleted.dirty = true, nil
			for _, item in deleted.items do
				item.dirty = nil
			end
			local saved, problem = workspace.commit("acknowledge", source.id, nil, { before = before, after = deleted })
			if not saved then
				error(problem, 0)
			end
			if #workspace.read().conflicts > 0 then
				error(
					"The online deletion was confirmed, but local work changed. Review the saved local changes before finishing.",
					0
				)
			end
			return
		end
		local list = copy(detail.list)
		list.people = copy(detail.people or source.people or {})
		list.id, list.remoteId, list.base = source.id, detail.list.id, copy(detail.list)
		list.items, list.version, list.revision = {}, detail.revision, detail.revision
		list.cloudRevision = detail.revision
		local localIds, live = {}, {}
		for _, oldList in original.lists do
			for _, item in oldList.items do
				local remoteId = bindings[item.id] or item.remoteId or plan.matches[item.id]
				if remoteId then
					localIds[remoteId] = item.id
				end
			end
		end
		for _, item in source.items do
			local remoteId = bindings[item.id] or item.remoteId or plan.matches[item.id]
			if remoteId then
				localIds[remoteId] = item.id
			end
		end
		for _, item in detail.items do
			local localItem = copy(item)
			localItem.id, localItem.listId = localIds[item.id] or ("local-task:remote:" .. item.id), source.id
			localItem.remoteId, localItem.base, localItem.dirty = item.id, copy(item), nil
			live[localItem.id] = true
			table.insert(list.items, localItem)
		end
		for _, item in source.items do
			if not live[item.id] then
				local retained = copy(item)
				if retained.deleted or retained.localOnly then
					retained.dirty = nil
				end
				if bindings[item.id] or plan.matches[item.id] then
					retained.deleted, retained.dirty = true, nil
				end
				table.insert(list.items, retained)
			end
		end
		local ok, problem = workspace.commit("acknowledge", source.id, nil, { before = before, after = list })
		if not ok then
			error(problem, 0)
		end
		if #workspace.read().conflicts > 0 then
			error(
				"The online step was confirmed, but another Studio window changed local work. Review those saved local changes before finishing.",
				0
			)
		end
	end
	function self.prepare()
		if busy or not current() then
			return
		end
		busy, paused = true, false
		local ok, problem = pcall(function()
			publish("reading", 0, "Reading your account")
			local me = demand(client.me())
			workspace.refresh()
			local saved = workspace.read()
			if saved.accountId and saved.accountId ~= me.userId then
				error("This local workspace belongs to another Roblox account.", 0)
			end
			if #saved.conflicts > 0 then
				error("Resolve the saved changes from other Studio windows before consolidating.", 0)
			end
			if not saved.accountId then
				local claimed, claimProblem = workspace.commit("claim", nil, nil, { accountId = me.userId })
				if not claimed then
					error(claimProblem, 0)
				end
			end
			local home = demand(client.home())
			cloud = { accountId = me.userId, complete = true, lists = {} }
			local mine = {}
			for _, summary in home.mine do
				if summary.role == "owner" then
					table.insert(mine, summary)
				end
			end
			for index, summary in mine do
				if paused then
					error("Consolidation paused. Your local work stays saved.", 0)
				end
				table.insert(cloud.lists, demand(client.getList(summary.id)))
				publish(
					"reading",
					math.floor(index / math.max(1, #mine) * 20),
					"Comparing list " .. index .. " of " .. #mine
				)
			end
			original = workspace.read()
			snapshot = copy(original)
			snapshot.lists = {}
			for _, list in original.lists do
				if list.localOnly or list.aliasOf then
					continue
				end
				local dirty = list.dirty or not list.remoteId
				for _, item in list.items do
					dirty = dirty or (not item.localOnly and item.dirty)
				end
				if dirty then
					table.insert(snapshot.lists, copy(list))
				end
			end
			local ids = {}
			for _, list in snapshot.lists do
				table.insert(ids, list.id)
				for _, item in list.items do
					table.insert(ids, item.id)
				end
			end
			local mappings = {}
			for from = 1, #ids, 1000 do
				local batch = {}
				for index = from, math.min(#ids, from + 999) do
					table.insert(batch, ids[index])
				end
				for id, remoteId in demand(client.localBindings(batch)).bindings do
					mappings[id] = remoteId
				end
			end
			for _, list in snapshot.lists do
				list.remoteId = mappings[list.id] or list.remoteId
				for _, item in list.items do
					item.remoteId = mappings[item.id] or item.remoteId
				end
			end
			plan = Reconciliation.plan(snapshot, cloud, decisions)
			save({ accountId = me.userId, stage = "review" })
		end)
		busy = false
		if ok then
			publish(
				"review",
				20,
				if plan.ready
					then "Comparison ready. Review the changes before continuing."
					else "Review needed. Choose how to handle each difference."
			)
		else
			publish("paused", status.percent, tostring(problem))
		end
	end
	function self.choose(choice: string, reviewed: any?)
		if busy or not current() or not plan or not plan.conflicts[1] then
			return
		end
		local issue = plan.conflicts[1]
		if reviewed and not equal(reviewed, issue) then
			publish("review", status.percent, "The comparison changed. Review the current difference before choosing.")
			return
		end
		decisions[issue.id] = Reconciliation.choose(issue, choice)
		local ok, problem = pcall(function()
			save({ stage = "review", accountId = cloud.accountId })
		end)
		if not ok then
			publish("paused", status.percent, tostring(problem))
			return
		end
		plan = Reconciliation.plan(snapshot, cloud, decisions)
		publish(
			"review",
			20,
			if plan.ready
				then "All differences reviewed. Ready to consolidate."
				else "Review needed. Choose how to handle the next difference."
		)
	end
	function self.pause()
		paused = true
		if not busy then
			publish("paused", status.percent, "Consolidation paused. Your local work stays saved.")
		end
	end
	function self.apply()
		if busy or not current() or not plan or not plan.ready then
			return
		end
		busy, paused = true, false
		local needsReview = false
		local ok, problem = pcall(function()
			if #plan.localChanges > 0 then
				for _, change in plan.localChanges do
					if change.kind == "unarchiveList" then
						local payload = {
							localListId = change.listId,
							remoteListId = change.remoteId,
							expectedRevision = change.revision,
							listFields = { archived = false },
							tasks = {},
						}
						local id = "local-sync:" .. http:GenerateGUID(false)
						save({
							accountId = cloud.accountId,
							stage = "applying",
							pending = { id = id, payload = payload },
						})
						demand(client.consolidate(payload, id))
						continue
					end
					if change.kind == "joinLocalList" then
						local primary, secondary = nil, nil
						for _, list in workspace.read().lists do
							if list.id == change.listId then
								primary = list
							elseif list.id == change.secondaryId then
								secondary = list
							end
						end
						if not primary or not secondary then
							error("A local list changed. Refresh the review.", 0)
						end
						local known = {}
						for _, item in primary.items do
							known[item.id] = true
						end
						local operations = {
							{ kind = "patch", listId = primary.id, fields = change.fields },
							{
								kind = "patch",
								listId = secondary.id,
								fields = { aliasOf = primary.id, localOnly = true },
							},
						}
						for _, item in secondary.items do
							if not known[item.id] then
								local fields = copy(item)
								fields.listId = primary.id
								table.insert(
									operations,
									{ kind = "addItem", listId = primary.id, itemId = item.id, fields = fields }
								)
							end
						end
						local saved, saveProblem =
							workspace.commit("batch", primary.id, nil, { operations = operations })
						if not saved then
							error(saveProblem, 0)
						end
						continue
					end
					if change.kind == "restoreList" or change.kind == "restoreItem" then
						save({
							accountId = cloud.accountId,
							stage = "restoring",
							pending = { kind = change.kind, remoteId = change.remoteId },
						})
						local restored = if change.kind == "restoreList"
							then client.restoreList(change.remoteId)
							else client.restoreItem(change.remoteId)
						if not restored.ok then
							decisions[change.issueId] = nil
							save({ accountId = cloud.accountId, stage = "review" })
						end
						demand(restored)
						continue
					end
					local kind, listId, itemId, fields = "patch", change.listId, change.itemId, change.fields
					if change.kind == "forkList" or change.kind == "forkItem" then
						local source = nil
						for _, list in workspace.read().lists do
							if list.id == listId then
								source = list
							end
						end
						if not source then
							error("The local source changed. Refresh the comparison.", 0)
						end
						local operations = {}
						local destination = listId
						if change.kind == "forkList" then
							destination = "local-list:" .. http:GenerateGUID(false)
							table.insert(operations, {
								kind = "createList",
								listId = destination,
								fields = {
									title = source.title,
									archived = source.archived,
									placeId = source.placeId,
									forceNew = true,
								},
							})
							table.insert(
								operations,
								{ kind = "patch", listId = listId, fields = { localOnly = true, deleted = true } }
							)
						end
						for _, item in source.items do
							if (change.kind == "forkList" and not item.deleted) or item.id == itemId then
								local copied = {}
								for _, field in Reconciliation.itemFields do
									copied[field] = copy(item[field])
								end
								copied.position, copied.assigneeIds, copied.forceNew = item.position, {}, true
								table.insert(operations, {
									kind = "addItem",
									listId = destination,
									itemId = "local-task:" .. http:GenerateGUID(false),
									fields = copied,
								})
								if change.kind == "forkItem" then
									table.insert(operations, {
										kind = "patch",
										listId = listId,
										itemId = item.id,
										fields = { localOnly = true, deleted = true },
									})
								end
							end
						end
						kind, itemId, fields = "batch", nil, { operations = operations }
					end
					local saved, saveProblem = workspace.commit(kind, listId, itemId, fields)
					if not saved then
						error(saveProblem, 0)
					end
				end
				needsReview = true
				return
			end
			local groups, order = {}, {}
			for _, list in snapshot.lists do
				local before = nil
				for _, saved in original.lists do
					if saved.id == list.id then
						before = saved
					end
				end
				groups[list.id] = {
					source = list,
					before = before,
					operations = {},
					bindings = {},
					tasks = {},
					payload = { localListId = list.id, remoteListId = plan.matches[list.id] },
				}
				table.insert(order, list.id)
			end
			for _, operation in plan.operations do
				local group = groups[operation.localListId]
				local fields = operation.fields or {}
				if operation.kind == "createList" or operation.kind == "updateList" then
					group.payload.listFields = group.payload.listFields or {}
					for field, value in fields do
						group.payload.listFields[field] = value
					end
				elseif operation.kind == "deleteList" then
					group.payload.deleteList = true
				else
					local taskFields = {}
					for _, field in Reconciliation.itemFields do
						if fields[field] ~= nil then
							taskFields[field] = fields[field]
						end
					end
					if fields.position then
						taskFields.position = fields.position
					end
					table.insert(group.tasks, {
						kind = operation.kind,
						localItemId = operation.localItemId,
						remoteItemId = fields.itemId,
						expectedVersion = fields.version,
						fields = if operation.kind == "deleteItem" then nil else taskFields,
					})
					group.operations[operation.localItemId] = true
				end
				group.payload.expectedRevision = operation.expectedRevision or group.payload.expectedRevision
			end
			for _, group in groups do
				if group.payload.remoteListId and not group.payload.deleteList then
					for _, detail in cloud.lists do
						if detail.list.id == group.payload.remoteListId then
							group.payload.expectedRevision = detail.revision
						end
					end
					for _, item in group.source.items do
						local remoteId = plan.matches[item.id]
						if remoteId and not item.remoteId and not group.operations[item.id] then
							for _, detail in cloud.lists do
								if detail.list.id == group.payload.remoteListId then
									for _, remote in detail.items do
										if remote.id == remoteId then
											table.insert(group.tasks, {
												kind = "matchItem",
												localItemId = item.id,
												remoteItemId = remote.id,
												expectedVersion = remote.version,
											})
										end
									end
								end
							end
						end
					end
				end
				table.sort(group.tasks, function(a, b)
					local rank = { deleteItem = 1, updateItem = 2, matchItem = 3, addItem = 4 }
					return if rank[a.kind] == rank[b.kind]
						then a.localItemId < b.localItemId
						else rank[a.kind] < rank[b.kind]
				end)
			end
			local total, completed = 0, 0
			for _, group in groups do
				total += math.max(1, math.ceil(#group.tasks / 10))
			end
			for _, listId in order do
				local group = groups[listId]
				if not group.payload.remoteListId and not group.payload.listFields then
					continue
				end
				local latestDetail = nil
				for from = 1, math.max(1, #group.tasks), 10 do
					if paused or not current() then
						error("Consolidation paused. Completed steps stay saved.", 0)
					end
					workspace.refresh()
					local currentList = nil
					for _, candidate in workspace.read().lists do
						if candidate.id == group.source.id then
							currentList = candidate
						end
					end
					if not equal(currentList, group.before) then
						error(
							"Local work changed in another Studio window. Refresh the comparison before continuing.",
							0
						)
					end
					local payload = copy(group.payload)
					if from > 1 then
						payload.listFields = nil
					end
					payload.tasks = {}
					for index = from, math.min(from + 9, #group.tasks) do
						table.insert(payload.tasks, group.tasks[index])
					end
					local operationId = "local-sync:" .. http:GenerateGUID(false)
					save({
						accountId = cloud.accountId,
						stage = "applying",
						pending = { id = operationId, payload = payload },
					})
					publish(
						"applying",
						20 + math.floor(completed / math.max(1, total) * 79),
						"Consolidating your lists and tasks"
					)
					local response = demand(client.consolidate(payload, operationId))
					if response.committed ~= true then
						error("The server did not confirm this step. Your local work has been kept.", 0)
					end
					for id, remoteId in response.bindings do
						group.bindings[id] = remoteId
					end
					latestDetail = response.detail
					group.payload.remoteListId = response.listId
					lastListId = response.listId
					if response.detail then
						group.payload.expectedRevision = response.detail.revision
					end
					completed += 1
					save({ accountId = cloud.accountId, stage = "applying", completed = completed })
				end
				ack(group.source, group.before, latestDetail, group.bindings)
			end
			save({ accountId = cloud.accountId, stage = "complete" })
		end)
		busy = false
		if ok and needsReview then
			self.prepare()
		elseif ok then
			publish(
				"complete",
				100,
				"Your confirmed work is consolidated. Local recovery copies stay on this computer."
			)
		else
			publish("paused", status.percent, tostring(problem))
		end
	end
	return self
end

return Consolidation
