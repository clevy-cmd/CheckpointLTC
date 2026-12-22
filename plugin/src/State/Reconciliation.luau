--!strict

local Reconciliation = {}

Reconciliation.itemFields =
	{ "text", "done", "priority", "dueAt", "label", "section", "notes", "assigneeIds", "link", "position" }
Reconciliation.listFields = { "title", "archived", "placeId" }

function Reconciliation.copy(value: any): any
	if type(value) ~= "table" then
		return value
	end
	local result = {}
	for key, child in value do
		result[key] = Reconciliation.copy(child)
	end
	return result
end

function Reconciliation.equal(a: any, b: any): boolean
	if a == b then
		return true
	end
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	for key, value in a do
		if not Reconciliation.equal(value, b[key]) then
			return false
		end
	end
	for key in b do
		if a[key] == nil then
			return false
		end
	end
	return true
end

function Reconciliation.name(value: string): string
	local text = string.gsub(value, "^%s*(.-)%s*$", "%1")
	return string.lower((string.gsub(text, "%s+", " ")))
end

function Reconciliation.similar(a: string, b: string): boolean
	local left, right = Reconciliation.name(a), Reconciliation.name(b)
	if left == right then
		return true
	end
	if #left < 8 or #right < 8 then
		return false
	end
	local words, count, shared, total = {}, 0, 0, 0
	for word in string.gmatch(left, "[%w]+") do
		if not words[word] then
			words[word], count = true, count + 1
		end
	end
	local seen = {}
	for word in string.gmatch(right, "[%w]+") do
		if not seen[word] then
			seen[word], total = true, total + 1
			shared += if words[word] then 1 else 0
		end
	end
	return shared >= 2 and shared / math.max(1, count + total - shared) >= 0.6
end

local function key(...: string): string
	local parts = {}
	for _, part in { ... } do
		table.insert(parts, tostring(#part) .. ":" .. part)
	end
	return table.concat(parts)
end

local function value(record: any, field: string): any
	local result = record and record[field]
	if field == "assigneeIds" then
		local ids = table.clone(result or {})
		table.sort(ids)
		return ids
	end
	return result
end

function Reconciliation.choose(issue: any, choice: string): any
	assert(table.find(issue.choices, choice), "That choice is not available for this issue.")
	return { issue = Reconciliation.copy(issue), choice = choice }
end

function Reconciliation.plan(workspace: any, cloud: any, decisions: any?): any
	assert(type(cloud.accountId) == "number" and cloud.accountId > 0, "A verified account is required.")
	assert(
		not workspace.accountId or workspace.accountId == cloud.accountId,
		"This workspace belongs to another account."
	)
	assert(cloud.complete == true, "A complete online inventory is required before comparison.")
	local result: any = {
		localChanges = {},
		operations = {},
		conflicts = {},
		matches = {},
		localRevision = workspace.revision,
		accountId = cloud.accountId,
	}
	local copy, equal = Reconciliation.copy, Reconciliation.equal
	local byId, byName, reserved, destinations = {}, {}, {}, {}
	for _, detail in cloud.lists do
		byId[detail.list.id] = detail
		if detail.role == "owner" then
			local name = Reconciliation.name(detail.list.title)
			byName[name] = byName[name] or {}
			table.insert(byName[name], detail)
		end
	end
	for _, list in workspace.lists do
		if list.remoteId and not list.localOnly and not list.aliasOf then
			reserved[list.remoteId] = true
		end
	end
	local function issue(
		id: string,
		kind: string,
		localValue: any,
		online: any,
		base: any,
		choices: { string }
	): string?
		local conflict = {
			id = id,
			kind = kind,
			localValue = copy(localValue),
			online = copy(online),
			base = copy(base),
			choices = choices,
		}
		local decision = decisions and decisions[id]
		if decision and equal(decision.issue, conflict) and table.find(choices, decision.choice) then
			return decision.choice
		end
		table.insert(result.conflicts, conflict)
		return nil
	end
	local function operation(kind: string, list: any, item: any?, target: any?, fields: any?)
		table.insert(result.operations, {
			kind = kind,
			localListId = list.id,
			localItemId = item and item.id,
			remoteListId = target and target.list.id,
			expectedRevision = target and target.revision,
			fields = copy(fields),
			title = list.title,
			taskText = item and item.text,
		})
	end
	local function fieldsFor(localValue: any, online: any, base: any, fields: { string }, prefix: string): any
		local patch = {}
		for _, field in fields do
			local mine, theirs, before = value(localValue, field), value(online, field), value(base, field)
			if equal(mine, theirs) or base and equal(mine, before) then
				continue
			end
			if
				not base
				and (field == "title" or field == "text")
				and Reconciliation.name(mine or "") == Reconciliation.name(theirs or "")
			then
				continue
			end
			local choice = "local"
			if not base or not equal(theirs, before) then
				choice = issue(
					key(prefix, field),
					"field",
					{ field = field, value = mine, title = localValue.text or localValue.title },
					{ value = theirs, version = online.version },
					{ value = before },
					{ "local", "online" }
				)
			end
			if choice == "local" then
				patch[field] = if mine == nil then "@@checkpointltc.null@@" else copy(mine)
			end
		end
		return patch
	end
	local localNames, localLists = {}, {}
	for _, list in workspace.lists do
		if list.deleted or list.localOnly or list.aliasOf or list.forceNew then
			continue
		end
		local name = Reconciliation.name(list.title)
		local first = localNames[name]
		local approximate = false
		if not first then
			for _, candidate in localLists do
				if
					(not candidate.remoteId or not list.remoteId or candidate.remoteId == list.remoteId)
					and Reconciliation.similar(candidate.title, list.title)
				then
					first, approximate = candidate, true
					break
				end
			end
		end
		if first and (not first.remoteId or not list.remoteId or first.remoteId == list.remoteId) then
			local primary, secondary = first, list
			if list.remoteId and not first.remoteId then
				primary, secondary = list, first
			end
			if approximate then
				local choice = issue(
					key(primary.id, secondary.id, "similar-list"),
					"local_list_similarity",
					secondary,
					primary,
					nil,
					{ "merge_local", "keep_separate" }
				)
				if choice ~= "merge_local" then
					if choice == "keep_separate" then
						table.insert(result.localChanges, { listId = secondary.id, fields = { forceNew = true } })
					end
					result.ready = #result.conflicts == 0
					return result
				end
			end
			local count = 0
			for _, entry in primary.items do
				count += if entry.deleted then 0 else 1
			end
			for _, entry in secondary.items do
				count += if entry.deleted then 0 else 1
			end
			if count > 500 then
				local choice = issue(
					key(primary.id, secondary.id, "capacity"),
					"local_capacity",
					secondary,
					primary,
					nil,
					{ "keep_separate" }
				)
				if choice then
					table.insert(result.localChanges, { listId = secondary.id, fields = { forceNew = true } })
				end
				continue
			end
			local patch = {}
			for _, field in if approximate then { "title", "archived", "placeId" } else { "archived", "placeId" } do
				if not equal(primary[field], secondary[field]) then
					local choice = issue(
						key(primary.id, secondary.id, field),
						"local_field",
						{ field = field, title = primary.title, value = secondary[field] },
						{ value = primary[field] },
						nil,
						{ "local", "online" }
					)
					if choice == "local" then
						patch[field] = if secondary[field] == nil then "@@checkpointltc.null@@" else secondary[field]
					end
				end
			end
			table.insert(
				result.localChanges,
				{ kind = "joinLocalList", listId = primary.id, secondaryId = secondary.id, fields = patch }
			)
			result.ready = #result.conflicts == 0
			return result
		else
			localNames[name] = list
			table.insert(localLists, list)
		end
	end
	if #result.localChanges > 0 or #result.conflicts > 0 then
		result.ready = #result.conflicts == 0
		return result
	end
	for _, list in workspace.lists do
		if list.deleted or list.localOnly or list.aliasOf then
			continue
		end
		local texts, seenItems = {}, {}
		for _, item in list.items do
			if item.deleted or item.localOnly or item.forceNew then
				continue
			end
			local name = Reconciliation.name(item.text)
			local first = texts[name]
			if not first then
				for _, candidate in seenItems do
					if Reconciliation.similar(candidate.text, item.text) then
						first = candidate
						break
					end
				end
			end
			if first and (not first.remoteId or not item.remoteId or first.remoteId == item.remoteId) then
				local primary, secondary = first, item
				if item.remoteId and not first.remoteId then
					primary, secondary = item, first
				end
				local choice = issue(
					key(list.id, primary.id, secondary.id, "duplicate"),
					"local_task_match",
					secondary,
					primary,
					nil,
					{ "combine", "keep_both" }
				)
				if choice == "keep_both" then
					table.insert(
						result.localChanges,
						{ listId = list.id, itemId = secondary.id, fields = { forceNew = true } }
					)
				elseif choice == "combine" then
					local patch = {}
					for _, field in Reconciliation.itemFields do
						if
							(
								field == "text"
								and Reconciliation.name(primary.text) == Reconciliation.name(secondary.text)
							)
							or field == "position"
							or equal(value(primary, field), value(secondary, field))
						then
							continue
						end
						local picked = issue(
							key(list.id, primary.id, secondary.id, field),
							"local_field",
							{ field = field, title = primary.text, value = secondary[field] },
							{ value = primary[field] },
							nil,
							{ "local", "online" }
						)
						if picked == "local" then
							patch[field] = if secondary[field] == nil
								then "@@checkpointltc.null@@"
								else copy(secondary[field])
						end
					end
					table.insert(result.localChanges, { listId = list.id, itemId = primary.id, fields = patch })
					table.insert(
						result.localChanges,
						{ listId = list.id, itemId = secondary.id, fields = { localOnly = true, deleted = true } }
					)
				end
				result.ready = #result.conflicts == 0
				return result
			else
				texts[name] = item
				table.insert(seenItems, item)
			end
		end
	end
	if #result.localChanges > 0 or #result.conflicts > 0 then
		result.ready = #result.conflicts == 0
		return result
	end
	for _, list in workspace.lists do
		local target = list.remoteId and byId[list.remoteId]
		if list.localOnly then
			continue
		end
		if list.remoteId and not target then
			if list.deleted then
				continue
			end
			local choice = issue(
				key(list.id, "missing"),
				"list_unavailable",
				list,
				nil,
				list.base,
				{ "keep_local", "restore_online", "create_new" }
			)
			if choice == "restore_online" then
				table.insert(result.localChanges, {
					kind = "restoreList",
					listId = list.id,
					remoteId = list.remoteId,
					issueId = key(list.id, "missing"),
				})
			elseif choice == "create_new" then
				table.insert(result.localChanges, { kind = "forkList", listId = list.id })
			end
			continue
		elseif not target and not list.deleted and not list.forceNew then
			local candidates = byName[Reconciliation.name(list.title)] or {}
			local approximate = false
			if #candidates == 0 then
				candidates = {}
				for _, candidate in cloud.lists do
					if candidate.role == "owner" and Reconciliation.similar(list.title, candidate.list.title) then
						table.insert(candidates, candidate)
					end
				end
				approximate = #candidates > 0
			end
			if #candidates == 1 and not approximate and not reserved[candidates[1].list.id] then
				target = candidates[1]
			elseif #candidates > 0 then
				local choices, summaries = { "create_new", "keep_local" }, {}
				for _, candidate in candidates do
					table.insert(choices, candidate.list.id)
					table.insert(
						summaries,
						{ id = candidate.list.id, title = candidate.list.title, revision = candidate.revision }
					)
				end
				local choice = issue(key(list.id, "match"), "list_match", list, summaries, nil, choices)
				if not choice or choice == "keep_local" then
					continue
				end
				target = byId[choice]
			end
		end
		if target and target.role ~= "owner" then
			issue(
				key(list.id, "access"),
				"list_access",
				list,
				{ id = target.list.id, role = target.role },
				list.base,
				{ "keep_local" }
			)
			continue
		end
		if target and destinations[target.list.id] then
			local choice = issue(
				key(list.id, "multiple"),
				"local_list_match",
				list,
				destinations[target.list.id],
				nil,
				{ "merge_local", "create_new", "keep_local" }
			)
			if choice == "merge_local" then
				table.insert(result.localChanges, {
					kind = "joinLocalList",
					listId = destinations[target.list.id],
					secondaryId = list.id,
					fields = {},
				})
			elseif choice == "create_new" then
				table.insert(result.localChanges, { kind = "forkList", listId = list.id })
			end
			continue
		end
		if target then
			destinations[target.list.id] = list.id
			result.matches[list.id] = target.list.id
		end
		if list.deleted then
			if target then
				local choice = issue(
					key(list.id, "delete"),
					"list_delete",
					list,
					target,
					list.base,
					{ "delete_online", "restore_local" }
				)
				if choice == "delete_online" then
					operation("deleteList", list, nil, target)
				elseif choice == "restore_local" then
					table.insert(result.localChanges, { listId = list.id, fields = { deleted = false } })
				end
			end
			continue
		end
		if not target then
			operation(
				"createList",
				list,
				nil,
				nil,
				{ title = list.title, archived = list.archived, placeId = list.placeId }
			)
		else
			result.matches[list.id] = target.list.id
			local patch = fieldsFor(list, target.list, list.base, Reconciliation.listFields, key(list.id, "list"))
			if next(patch) then
				operation("updateList", list, nil, target, patch)
			end
		end
		local itemsById, names, used, known = {}, {}, {}, {}
		for _, item in if target then target.items else {} do
			itemsById[item.id] = item
			local name = Reconciliation.name(item.text)
			names[name] = names[name] or {}
			table.insert(names[name], item)
		end
		for _, item in list.items do
			if item.remoteId then
				known[item.remoteId] = true
			end
		end
		for _, item in list.items do
			local remote = item.remoteId and itemsById[item.remoteId]
			if item.localOnly then
				continue
			end
			local prefix = key(list.id, item.id)
			if target and item.remoteId and not remote then
				if not item.deleted then
					local choice = issue(
						key(prefix, "missing"),
						"task_unavailable",
						item,
						nil,
						item.base,
						{ "restore_online", "restore_as_new", "keep_deleted" }
					)
					if choice == "restore_online" then
						table.insert(result.localChanges, {
							kind = "restoreItem",
							listId = list.id,
							itemId = item.id,
							remoteId = item.remoteId,
							issueId = key(prefix, "missing"),
						})
					elseif choice == "restore_as_new" then
						table.insert(result.localChanges, { kind = "forkItem", listId = list.id, itemId = item.id })
					elseif choice == "keep_deleted" then
						table.insert(
							result.localChanges,
							{ listId = list.id, itemId = item.id, fields = { deleted = true } }
						)
					end
				end
				continue
			end
			if not remote and not item.deleted and not item.forceNew then
				local candidates = names[Reconciliation.name(item.text)] or {}
				local approximate = false
				if #candidates == 0 then
					for _, candidate in if target then target.items else {} do
						if
							not used[candidate.id]
							and not known[candidate.id]
							and Reconciliation.similar(item.text, candidate.text)
						then
							table.insert(candidates, candidate)
							approximate = true
						end
					end
				end
				if
					#candidates == 1
					and not approximate
					and not known[candidates[1].id]
					and not used[candidates[1].id]
				then
					remote = candidates[1]
				elseif #candidates > 0 then
					local choices, summaries = { "keep_both", "keep_local" }, {}
					for _, candidate in candidates do
						if not used[candidate.id] then
							table.insert(choices, candidate.id)
						end
						table.insert(summaries, copy(candidate))
					end
					local choice = issue(key(prefix, "match"), "task_match", item, summaries, nil, choices)
					if not choice or choice == "keep_local" then
						continue
					end
					remote = itemsById[choice]
				end
			end
			if item.deleted then
				if remote then
					local choice = issue(
						key(prefix, "delete"),
						"task_delete",
						item,
						remote,
						item.base,
						{ "delete_online", "restore_local" }
					)
					if choice == "delete_online" then
						operation("deleteItem", list, item, target, { itemId = remote.id, version = remote.version })
					elseif choice == "restore_local" then
						result.matches[item.id] = remote.id
					end
				end
			elseif remote then
				used[remote.id] = true
				result.matches[item.id] = remote.id
				local patch = fieldsFor(item, remote, item.base, Reconciliation.itemFields, prefix)
				if next(patch) then
					patch.itemId, patch.version = remote.id, remote.version
					operation("updateItem", list, item, target, patch)
				end
			else
				operation("addItem", list, item, target, item)
			end
		end
	end
	for _, list in workspace.lists do
		local targetId = result.matches[list.id]
		local target = targetId and byId[targetId]
		if not target or not target.list.archived then
			continue
		end
		local changesTasks, unarchiving = false, false
		for _, change in result.operations do
			if change.localListId ~= list.id then
				continue
			end
			changesTasks = changesTasks
				or change.kind == "addItem"
				or change.kind == "updateItem"
				or change.kind == "deleteItem"
			unarchiving = unarchiving or change.kind == "updateList" and change.fields.archived == false
		end
		for _, change in result.localChanges do
			if change.listId == list.id and change.kind == "restoreItem" then
				changesTasks = true
			end
		end
		if not changesTasks or unarchiving then
			continue
		end
		local choice = issue(
			key(list.id, "archived"),
			"list_archived",
			list,
			{ title = target.list.title, revision = target.revision, archived = true },
			list.base,
			{ "unarchive", "keep_local" }
		)
		if choice == "unarchive" then
			if #result.localChanges > 0 then
				table.insert(
					result.localChanges,
					1,
					{ kind = "unarchiveList", listId = list.id, remoteId = target.list.id, revision = target.revision }
				)
			else
				operation("updateList", list, nil, target, { archived = false })
			end
		elseif choice == "keep_local" then
			for index = #result.operations, 1, -1 do
				if result.operations[index].localListId == list.id then
					table.remove(result.operations, index)
				end
			end
			for index = #result.localChanges, 1, -1 do
				if result.localChanges[index].listId == list.id then
					table.remove(result.localChanges, index)
				end
			end
			result.matches[list.id] = nil
		end
	end
	local remainingLists = math.max(0, 50 - #cloud.lists)
	for _, list in workspace.lists do
		local creating, additions, removals = false, 0, 0
		for _, change in result.operations do
			if change.localListId == list.id then
				creating = creating or change.kind == "createList"
				additions += if change.kind == "addItem" then 1 else 0
				removals += if change.kind == "deleteItem" then 1 else 0
			end
		end
		local target = result.matches[list.id] and byId[result.matches[list.id]]
		local count = if target then #target.items else 0
		local reason = nil
		if creating and remainingLists == 0 then
			reason =
				"Your online account has room for 50 lists. Keep this list on this computer until you make room online."
		elseif count + additions - removals > 500 then
			reason =
				"Combining this work would exceed 500 tasks in one online list. Keep it on this computer and split or reduce the list before trying again."
		end
		if reason then
			local choice = issue(
				key(list.id, "online-capacity"),
				"online_capacity",
				{ title = list.title, reason = reason, itemCount = count + additions - removals },
				{ listCount = #cloud.lists, taskCount = count },
				nil,
				{ "keep_local" }
			)
			if choice == "keep_local" then
				for index = #result.operations, 1, -1 do
					if result.operations[index].localListId == list.id then
						table.remove(result.operations, index)
					end
				end
				result.matches[list.id] = nil
			end
		elseif creating then
			remainingLists -= 1
		end
	end
	result.ready = #result.conflicts == 0
	return result
end

return Reconciliation
