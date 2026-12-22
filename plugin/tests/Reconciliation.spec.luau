return function(Reconciliation)
	local passed = {}
	local activeName = ""
	local function check(value, message)
		assert(value, message or activeName)
	end
	local copy = Reconciliation.copy
	local function test(name, work)
		activeName = name
		work()
		table.insert(passed, name)
	end
	local function taskItem(id, text)
		return {
			id = id,
			text = text or "Fix the red button",
			done = false,
			priority = 0,
			position = 1,
			version = 1,
			assigneeIds = {},
		}
	end
	local function fixture()
		local remote = taskItem("cloud-task")
		local detail = {
			list = { id = "cloud-list", title = "My list", archived = false },
			role = "owner",
			revision = 3,
			items = { remote },
		}
		local item = copy(remote)
		item.id, item.remoteId, item.base = "local-task", remote.id, copy(remote)
		local list = {
			id = "local-list",
			remoteId = detail.list.id,
			title = "My list",
			archived = false,
			base = copy(detail.list),
			items = { item },
		}
		return { revision = 4, lists = { list } },
			{ accountId = 7, complete = true, lists = { detail } },
			list,
			item,
			detail,
			remote
	end
	local function decision(plan, choice)
		local issue = plan.conflicts[1]
		return { [issue.id] = Reconciliation.choose(issue, choice) }
	end
	test("unchanged linked work creates no copies or writes", function()
		local workspace, cloud = fixture()
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and #result.operations == 0 and result.matches["local-task"] == "cloud-task")
	end)
	test("independent local and online fields compose", function()
		local workspace, cloud, _, item, _, remote = fixture()
		item.notes, remote.priority = "Local notes", 2
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and #result.operations == 1)
		check(result.operations[1].fields.notes == "Local notes" and result.operations[1].fields.priority == nil)
	end)
	test("concurrent due dates require a field choice", function()
		local workspace, cloud, _, item, _, remote = fixture()
		item.dueAt, remote.dueAt = 100, 200
		local result = Reconciliation.plan(workspace, cloud)
		check(not result.ready and #result.conflicts == 1 and result.conflicts[1].kind == "field")
		local resolved = Reconciliation.plan(workspace, cloud, decision(result, "local"))
		check(resolved.ready and resolved.operations[1].fields.dueAt == 100)
	end)
	test("keeping online does not overwrite it", function()
		local workspace, cloud, _, item, _, remote = fixture()
		item.notes, remote.notes = "Mine", "Theirs"
		local result = Reconciliation.plan(workspace, cloud)
		local resolved = Reconciliation.plan(workspace, cloud, decision(result, "online"))
		check(resolved.ready and #resolved.operations == 0)
	end)
	test("a reviewed choice expires when the online value changes", function()
		local workspace, cloud, _, item, _, remote = fixture()
		item.notes, remote.notes = "Mine", "Theirs"
		local result = Reconciliation.plan(workspace, cloud)
		local choices = decision(result, "local")
		remote.notes, remote.version = "New teammate edit", 2
		check(not Reconciliation.plan(workspace, cloud, choices).ready)
	end)
	test("known identities survive both list and task renames", function()
		local workspace, cloud, list, item = fixture()
		list.title, item.text = "Renamed list", "Completely different task wording"
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and #result.operations == 2)
		for _, operation in result.operations do
			check(operation.kind ~= "createList" and operation.kind ~= "addItem")
		end
	end)
	test("one normalized owned list and identical task consolidate without duplication", function()
		local workspace, cloud, list, item = fixture()
		list.remoteId, list.base, item.remoteId, item.base = nil, nil, nil, nil
		list.title, item.text = "  MY   LIST ", " Fix the red button "
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and #result.operations == 0 and result.matches[item.id] == "cloud-task")
	end)
	test("identical task text with different notes requires review", function()
		local workspace, cloud, _, item = fixture()
		item.remoteId, item.base, item.notes = nil, nil, "Important local notes"
		local result = Reconciliation.plan(workspace, cloud)
		check(not result.ready and result.conflicts[1].kind == "field")
	end)
	test("similar wording is suggested but never automatically merged", function()
		local workspace, cloud, _, item = fixture()
		item.remoteId, item.base, item.text = nil, nil, "Fix red button"
		local result = Reconciliation.plan(workspace, cloud)
		check(not result.ready and result.conflicts[1].kind == "task_match")
	end)
	test("multiple online lists with the same name require choosing a destination", function()
		local workspace, cloud, list = fixture()
		list.remoteId, list.base = nil, nil
		local second = copy(cloud.lists[1])
		second.list.id = "another-list"
		table.insert(cloud.lists, second)
		check(Reconciliation.plan(workspace, cloud).conflicts[1].kind == "list_match")
	end)
	test("multiple tasks with the same text are not silently paired", function()
		local workspace, cloud, _, item, detail, remote = fixture()
		item.remoteId, item.base = nil, nil
		local second = copy(remote)
		second.id = "second-task"
		table.insert(detail.items, second)
		check(Reconciliation.plan(workspace, cloud).conflicts[1].kind == "task_match")
	end)
	test("a local deletion requires review before deleting online", function()
		local workspace, cloud, _, item = fixture()
		item.deleted = true
		local result = Reconciliation.plan(workspace, cloud)
		check(not result.ready and #result.operations == 0)
		local resolved = Reconciliation.plan(workspace, cloud, decision(result, "delete_online"))
		check(resolved.ready and resolved.operations[1].kind == "deleteItem")
	end)
	test("an online deletion never silently recreates an edited local task", function()
		local workspace, cloud, _, item, detail = fixture()
		item.notes, detail.items = "Work to preserve", {}
		local result = Reconciliation.plan(workspace, cloud)
		check(not result.ready and #result.operations == 0 and result.conflicts[1].kind == "task_unavailable")
	end)
	test("a new local task is never inferred to be an online deletion", function()
		local workspace, cloud, _, item, detail = fixture()
		item.remoteId, item.base, detail.items = nil, nil, {}
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and result.operations[1].kind == "addItem")
	end)
	test("a new account receives the local list and tasks", function()
		local workspace, cloud, list, item = fixture()
		list.remoteId, list.base, item.remoteId, item.base, cloud.lists = nil, nil, nil, nil, {}
		local result = Reconciliation.plan(workspace, cloud)
		check(
			result.ready
				and #result.operations == 2
				and result.operations[1].kind == "createList"
				and result.operations[2].kind == "addItem"
		)
	end)
	test("a shared list with the same name is not chosen as a personal destination", function()
		local workspace, cloud, list, item, detail = fixture()
		list.remoteId, list.base, item.remoteId, item.base, detail.role = nil, nil, nil, nil, "editor"
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and result.operations[1].kind == "createList")
	end)
	test("lost ownership blocks consolidation into that list", function()
		local workspace, cloud, _, _, detail = fixture()
		detail.role = "viewer"
		check(Reconciliation.plan(workspace, cloud).conflicts[1].kind == "list_access")
	end)
	test("another account cannot claim already associated local work", function()
		local workspace, cloud = fixture()
		workspace.accountId = 8
		check(not pcall(Reconciliation.plan, workspace, cloud))
	end)
	test("incomplete online inventories cannot imply deletions", function()
		local workspace, cloud = fixture()
		cloud.complete = false
		check(not pcall(Reconciliation.plan, workspace, cloud))
	end)
	test("clearing a field emits an explicit clear", function()
		local workspace, cloud, _, item, _, remote = fixture()
		item.base.notes, remote.notes = "Old notes", "Old notes"
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and result.operations[1].fields.notes == "@@checkpointltc.null@@")
	end)
	test("comparison does not mutate source workspaces or server data", function()
		local workspace, cloud = fixture()
		local before, online = copy(workspace), copy(cloud)
		Reconciliation.plan(workspace, cloud)
		check(Reconciliation.equal(workspace, before) and Reconciliation.equal(cloud, online))
	end)
	test("same named local lists are joined before creating online lists", function()
		local workspace, cloud, list, item = fixture()
		list.remoteId, list.base, item.remoteId, item.base, cloud.lists = nil, nil, nil, nil, {}
		local second = copy(list)
		second.id = "second-local-list"
		second.items = {}
		table.insert(workspace.lists, second)
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and #result.operations == 0 and result.localChanges[1].kind == "joinLocalList")
	end)
	test("duplicate local tasks require a choice even for a new account", function()
		local workspace, cloud, list, item = fixture()
		list.remoteId, list.base, item.remoteId, item.base, cloud.lists = nil, nil, nil, nil, {}
		local second = copy(item)
		second.id = "second-local-task"
		table.insert(list.items, second)
		local result = Reconciliation.plan(workspace, cloud)
		check(not result.ready and result.conflicts[1].kind == "local_task_match" and #result.operations == 0)
	end)
	test("an archived online list needs explicit permission to reopen for task edits", function()
		local workspace, cloud, _, item, detail = fixture()
		item.notes, detail.list.archived = "Local notes", true
		local result = Reconciliation.plan(workspace, cloud)
		check(not result.ready and result.conflicts[1].kind == "list_archived")
		local resolved = Reconciliation.plan(workspace, cloud, decision(result, "unarchive"))
		check(resolved.ready and #resolved.operations == 2)
	end)
	test("restoring a deleted online task preserves its identity rather than blindly recreating it", function()
		local workspace, cloud, _, _, detail = fixture()
		detail.items = {}
		local result = Reconciliation.plan(workspace, cloud)
		local resolved = Reconciliation.plan(workspace, cloud, decision(result, "restore_online"))
		check(resolved.ready and #resolved.operations == 0 and resolved.localChanges[1].kind == "restoreItem")
	end)
	test("independent task order and note changes compose", function()
		local workspace, cloud, _, item, _, remote = fixture()
		item.position, remote.notes = 2.5, "Online notes"
		local result = Reconciliation.plan(workspace, cloud)
		check(result.ready and result.operations[1].fields.position == 2.5 and result.operations[1].fields.notes == nil)
	end)
	test("similar local tasks require an explicit merge and wording choice", function()
		local workspace, cloud, list, item = fixture()
		cloud.lists = {}
		list.remoteId, list.base = nil, nil
		item.remoteId, item.base = nil, nil
		local other = copy(item)
		other.id, other.text = "local-task:similar", "Fix the red button now"
		table.insert(list.items, other)
		local plan = Reconciliation.plan(workspace, cloud)
		check(not plan.ready and plan.conflicts[1].kind == "local_task_match")
		local choices = decision(plan, "combine")
		plan = Reconciliation.plan(workspace, cloud, choices)
		check(not plan.ready and plan.conflicts[1].kind == "local_field")
		check(plan.conflicts[1].localValue.field == "text")
	end)
	test("similar list names are suggestions and never automatic matches", function()
		local workspace, cloud, list = fixture()
		list.remoteId, list.base = nil, nil
		list.title = "My project task list"
		cloud.lists[1].list.title = "My project task list revised"
		local plan = Reconciliation.plan(workspace, cloud)
		check(not plan.ready and plan.conflicts[1].kind == "list_match")
		check(plan.matches[list.id] == nil)
	end)
	test("1000 conflicting due dates across 50 lists retain every reviewed choice", function()
		local workspace = { revision = 1, lists = {} }
		local cloud = { accountId = 7, complete = true, lists = {} }
		for listIndex = 1, 50 do
			local id = "cloud-list:" .. listIndex
			local base = { id = id, title = "L" .. listIndex, archived = false }
			local detail = { list = copy(base), role = "owner", revision = 2, items = {} }
			local list = {
				id = "local-list:" .. listIndex,
				remoteId = id,
				title = base.title,
				archived = false,
				base = copy(base),
				items = {},
			}
			for itemIndex = 1, 20 do
				local item = taskItem("task:" .. listIndex .. ":" .. itemIndex, "T" .. itemIndex)
				item.dueAt = 1000
				local mine, theirs = copy(item), copy(item)
				mine.id, mine.remoteId, mine.base, mine.dueAt = "local:" .. item.id, item.id, copy(item), 2000
				theirs.dueAt = 3000
				table.insert(list.items, mine)
				table.insert(detail.items, theirs)
			end
			table.insert(workspace.lists, list)
			table.insert(cloud.lists, detail)
		end
		local plan = Reconciliation.plan(workspace, cloud)
		check(not plan.ready and #plan.conflicts == 1000)
		local choices = {}
		for index, issue in plan.conflicts do
			choices[issue.id] = Reconciliation.choose(issue, if index % 2 == 0 then "local" else "online")
		end
		plan = Reconciliation.plan(workspace, cloud, choices)
		check(plan.ready and #plan.operations == 500)
		for _, operation in plan.operations do
			check(operation.kind == "updateItem" and operation.fields.dueAt == 2000)
		end
		task.wait()
	end)
	test("100 ambiguous duplicate task matches never silently select a copy", function()
		local workspace, cloud, list, _, detail = fixture()
		list.remoteId, list.base, list.items, detail.items = nil, nil, {}, {}
		for index = 1, 100 do
			local mine = taskItem("local-task:" .. index, "T" .. index)
			table.insert(list.items, mine)
			for duplicate = 1, 2 do
				local remote = copy(mine)
				remote.id = "remote-task:" .. index .. ":" .. duplicate
				table.insert(detail.items, remote)
			end
		end
		local plan = Reconciliation.plan(workspace, cloud)
		check(not plan.ready and #plan.conflicts == 100)
		local choices = {}
		for _, issue in plan.conflicts do
			check(issue.kind == "task_match" and #issue.online == 2)
			choices[issue.id] = Reconciliation.choose(issue, issue.online[1].id)
		end
		plan = Reconciliation.plan(workspace, cloud, choices)
		check(plan.ready and #plan.operations == 0)
	end)
	test("a full online account reviews a new list before any upload", function()
		local workspace, cloud, list = fixture()
		list.remoteId, list.base, list.forceNew = nil, nil, true
		cloud.lists = {}
		for index = 1, 50 do
			table.insert(cloud.lists, {
				list = { id = "remote:" .. index, title = "L" .. index, archived = false },
				role = "owner",
				revision = 1,
				items = {},
			})
		end
		local plan = Reconciliation.plan(workspace, cloud)
		check(not plan.ready and plan.conflicts[1].kind == "online_capacity")
		plan = Reconciliation.plan(workspace, cloud, decision(plan, "keep_local"))
		check(plan.ready and #plan.operations == 0)
	end)
	test("combining more than 500 tasks preserves the entire local list", function()
		local workspace, cloud, list, _, detail = fixture()
		list.items, detail.items = {}, {}
		for index = 1, 500 do
			table.insert(detail.items, taskItem("remote:" .. index, "T" .. index))
		end
		local added = taskItem("local:new", "New")
		added.forceNew = true
		table.insert(list.items, added)
		local plan = Reconciliation.plan(workspace, cloud)
		check(not plan.ready and plan.conflicts[1].kind == "online_capacity")
		plan = Reconciliation.plan(workspace, cloud, decision(plan, "keep_local"))
		check(plan.ready and #plan.operations == 0 and #list.items == 1 and #detail.items == 500)
	end)
	test("similar local list names require both a merge choice and a name choice", function()
		local workspace, cloud, list = fixture()
		list.remoteId, list.base, list.items = nil, nil, {}
		list.title = "Project release task list"
		local other = copy(list)
		other.id, other.title = "local-list:similar", "Project release task list revised"
		table.insert(workspace.lists, other)
		cloud.lists = {}
		local plan = Reconciliation.plan(workspace, cloud)
		check(not plan.ready and plan.conflicts[1].kind == "local_list_similarity")
		local choices = decision(plan, "merge_local")
		plan = Reconciliation.plan(workspace, cloud, choices)
		check(
			not plan.ready and plan.conflicts[1].kind == "local_field" and plan.conflicts[1].localValue.field == "title"
		)
		local issue = plan.conflicts[1]
		choices[issue.id] = Reconciliation.choose(issue, "local")
		plan = Reconciliation.plan(workspace, cloud, choices)
		check(
			plan.ready
				and plan.localChanges[1].kind == "joinLocalList"
				and plan.localChanges[1].fields.title == other.title
		)
	end)
	test("restoring a locally deleted list schedules a durable local restore", function()
		local workspace, cloud, list = fixture()
		list.deleted = true
		local unresolved = Reconciliation.plan(workspace, cloud)
		check(not unresolved.ready and unresolved.conflicts[1].kind == "list_delete")
		local restored = Reconciliation.plan(workspace, cloud, decision(unresolved, "restore_local"))
		check(restored.ready and #restored.operations == 0)
		check(#restored.localChanges == 1 and restored.localChanges[1].listId == list.id)
		check(restored.localChanges[1].fields.deleted == false, "Restore local left the list deleted")
	end)
	test("a reviewed local list deletion expires after an online edit", function()
		local workspace, cloud, list, _, detail = fixture()
		list.deleted = true
		local unresolved = Reconciliation.plan(workspace, cloud)
		local choices = decision(unresolved, "delete_online")
		detail.list.title, detail.revision = "Changed after review", detail.revision + 1
		local result = Reconciliation.plan(workspace, cloud, choices)
		check(not result.ready and #result.operations == 0)
	end)
	test("all missing online task choices preserve an explicit outcome", function()
		for _, choice in { "restore_online", "restore_as_new", "keep_deleted" } do
			local workspace, cloud, _, item, detail = fixture()
			item.notes, detail.items = "Keep these notes", {}
			local result = Reconciliation.plan(workspace, cloud)
			local resolved = Reconciliation.plan(workspace, cloud, decision(result, choice))
			check(resolved.ready and #resolved.operations == 0 and #resolved.localChanges == 1)
			local change = resolved.localChanges[1]
			check(change.itemId == item.id)
			if choice == "keep_deleted" then
				check(change.fields.deleted == true)
			else
				check(change.kind == (if choice == "restore_online" then "restoreItem" else "forkItem"))
			end
		end
	end)
	return passed
end
