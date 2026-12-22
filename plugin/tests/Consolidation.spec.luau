return function(Consolidation, LocalWorkspace, LocalJournal, Reconciliation)
	local passed, activeName = {}, ""
	local copy = Reconciliation.copy
	local function check(value, message)
		assert(value, message or activeName)
	end
	local function test(name, work)
		activeName = name
		work()
		table.insert(passed, name)
	end
	local function fixture()
		local f = {
			storage = {},
			epoch = 1,
			maps = {},
			cloud = {},
			writes = 0,
			nextId = 0,
			failSave = false,
			uncertain = false,
		}
		local auth = {
			getSetting = function(key)
				return copy(f.storage[key])
			end,
			setSetting = function(key, value)
				if f.failSave then
					return false
				end
				f.storage[key] = copy(value)
				return true
			end,
		}
		f.workspace = LocalWorkspace.new(
			"7",
			{ Auth = auth, LocalJournal = LocalJournal, journalOptions = { owner = "probe", slots = 8, firstSlot = 1 } }
		)
		check(
			f.workspace.commit("createList", "local-list:fixture0001", nil, { title = "Local list", archived = false })
		)
		check(
			f.workspace.commit(
				"addItem",
				"local-list:fixture0001",
				"local-task:fixture0001",
				{ text = "Local task", done = false, priority = 0, position = 1, assigneeIds = {} }
			)
		)
		local function success(data)
			return { ok = true, status = 200, data = copy(data) }
		end
		local function failure(message)
			return { ok = false, error = { code = "conflict", message = message, status = 409 } }
		end
		f.client = {
			generation = function()
				return f.epoch
			end,
			hasSession = function()
				return true
			end,
			isResultCurrent = function()
				return true
			end,
			me = function()
				return success({ userId = 7 })
			end,
			home = function()
				local mine = {}
				for _, detail in f.cloud do
					table.insert(mine, { id = detail.list.id, role = "owner" })
				end
				return success({ mine = mine })
			end,
			getList = function(id)
				return success(f.cloud[id])
			end,
			localBindings = function(ids)
				local result = {}
				for _, id in ids do
					result[id] = f.maps[id]
				end
				return success({ bindings = result })
			end,
			consolidate = function(payload)
				local id = payload.remoteListId
					or (
						if payload.localListId == "local-list:fixture0001"
							then "online-list"
							else "online:" .. payload.localListId
					)
				local detail = f.cloud[id]
				if detail and detail.revision ~= payload.expectedRevision then
					return failure("Online work changed")
				end
				f.writes += 1
				if not detail then
					detail = {
						list = { id = id, title = payload.listFields.title, archived = false },
						items = {},
						role = "owner",
						revision = 0,
					}
					f.cloud[id] = detail
				end
				f.maps[payload.localListId] = id
				local bindings = { [payload.localListId] = id }
				for _, taskItem in payload.tasks do
					local item = nil
					for _, existing in detail.items do
						if existing.id == taskItem.remoteItemId then
							item = existing
						end
					end
					if taskItem.kind == "addItem" then
						check(not f.maps[taskItem.localItemId], "Duplicate task creation attempted")
						f.nextId += 1
						item = {
							id = "online-task-" .. f.nextId,
							version = 1,
							position = f.nextId,
							done = false,
							priority = 0,
							assigneeIds = {},
						}
						table.insert(detail.items, item)
					end
					check(item ~= nil)
					for field, value in taskItem.fields or {} do
						item[field] = if value == "@@checkpointltc.null@@" then nil else copy(value)
					end
					f.maps[taskItem.localItemId], bindings[taskItem.localItemId] = item.id, item.id
				end
				detail.revision += 1
				if f.afterWrite then
					f.afterWrite()
				end
				if f.uncertain then
					f.uncertain = false
					return failure("Response was lost")
				end
				return success({ committed = true, listId = id, bindings = bindings, detail = detail })
			end,
		}
		function f.engine()
			return Consolidation.new(f.workspace, function(status)
				f.status = status
			end, { Client = f.client })
		end
		return f
	end
	test("first account consolidation confirms writes before reaching 100 percent", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		check(f.status.stage == "review" and f.status.percent < 100 and f.writes == 0)
		engine.apply()
		check(f.status.stage == "complete" and f.status.percent == 100 and f.nextId == 1)
		local list = f.workspace.read().lists[1]
		check(list.remoteId == "online-list" and list.items[1].remoteId == "online-task-1" and not list.items[1].dirty)
		check(list.items[1].base.text == "Local task" and #f.workspace.read().conflicts == 0)
	end)
	test("a lost response resumes through saved identities without creating another task", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		f.uncertain = true
		engine.apply()
		check(f.status.stage == "paused" and f.status.percent < 100 and f.nextId == 1)
		local restarted = f.engine()
		restarted.prepare()
		check(f.status.stage == "review" and f.status.plan.ready)
		restarted.apply()
		check(f.status.stage == "complete" and f.nextId == 1 and #f.workspace.read().conflicts == 0)
	end)
	test("an online change after review stops the write without overwriting", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		engine.apply()
		check(f.workspace.commit("patch", "local-list:fixture0001", "local-task:fixture0001", { notes = "Local edit" }))
		engine = f.engine()
		engine.prepare()
		f.cloud["online-list"].revision += 1
		f.cloud["online-list"].items[1].notes = "New teammate edit"
		engine.apply()
		check(f.status.stage == "paused" and f.cloud["online-list"].items[1].notes == "New teammate edit")
	end)
	test("local work changed in another window requires a fresh review", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		check(
			f.workspace.commit(
				"patch",
				"local-list:fixture0001",
				"local-task:fixture0001",
				{ notes = "New local work" }
			)
		)
		engine.apply()
		check(f.status.stage == "paused" and f.writes == 0)
	end)
	test("a failed progress save prevents the following online mutation", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		f.failSave = true
		engine.apply()
		check(f.status.stage == "paused" and f.writes == 0)
	end)
	test("a changed sign in cannot acknowledge old account work", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		f.afterWrite = function()
			f.epoch += 1
		end
		engine.apply()
		local list = f.workspace.read().lists[1]
		check(list.remoteId == nil and list.items[1].dirty)
	end)
	test("already associated work cannot be consolidated into another account", function()
		local f = fixture()
		check(f.workspace.commit("claim", nil, nil, { accountId = 9 }))
		local engine = f.engine()
		engine.prepare()
		check(f.status.stage == "paused" and f.writes == 0)
	end)
	test("duplicate local lists consolidate into one online list and one visible local list", function()
		local f = fixture()
		check(
			f.workspace.commit("createList", "local-list:fixture0002", nil, { title = "Local list", archived = false })
		)
		check(
			f.workspace.commit(
				"addItem",
				"local-list:fixture0002",
				"local-task:fixture0002",
				{ text = "Another task", position = 1, done = false, priority = 0, assigneeIds = {} }
			)
		)
		local engine = f.engine()
		engine.prepare()
		check(f.status.plan.ready and f.status.plan.localChanges[1].kind == "joinLocalList")
		engine.apply()
		check(f.status.stage == "review" and f.status.plan.ready)
		engine.apply()
		check(f.status.stage == "complete" and f.nextId == 2)
		local visible = 0
		for _, list in f.workspace.read().lists do
			if not list.aliasOf and not list.deleted then
				visible += 1
			end
		end
		check(visible == 1 and #f.cloud["online-list"].items == 2)
	end)
	test("keeping identical tasks separate is an explicit durable choice", function()
		local f = fixture()
		check(
			f.workspace.commit(
				"addItem",
				"local-list:fixture0001",
				"local-task:fixture0002",
				{ text = "Local task", position = 2, done = false, priority = 0, assigneeIds = {} }
			)
		)
		local engine = f.engine()
		engine.prepare()
		check(f.status.issue.kind == "local_task_match")
		engine.choose("keep_both")
		engine.apply()
		check(f.status.stage == "review" and f.status.plan.ready)
		engine.apply()
		check(f.status.stage == "complete" and f.nextId == 2)
	end)
	test("a local edit during the server request prevents a false completion acknowledgement", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		f.afterWrite = function()
			check(
				f.workspace.commit(
					"patch",
					"local-list:fixture0001",
					"local-task:fixture0001",
					{ notes = "Changed during upload" }
				)
			)
		end
		engine.apply()
		check(f.status.stage == "paused" and f.status.percent < 100 and #f.workspace.read().conflicts > 0)
		check(f.workspace.read().lists[1].items[1].notes == "Changed during upload")
	end)
	local function seedBulk(f, listCount, tasksPerList, sameNames)
		local operations = {}
		for listIndex = 1, listCount do
			local listId = if listIndex == 1 then "local-list:fixture0001" else "local-list:bulk" .. listIndex
			table.insert(operations, {
				kind = if listIndex == 1 then "patch" else "createList",
				listId = listId,
				fields = { title = if sameNames then "Bulk list" else "Bulk list " .. listIndex, archived = false },
			})
			for taskIndex = if listIndex == 1 then 2 else 1, tasksPerList do
				table.insert(operations, {
					kind = "addItem",
					listId = listId,
					itemId = "local-task:bulk" .. listIndex .. ":" .. taskIndex,
					fields = {
						text = "T" .. listIndex .. ":" .. taskIndex,
						done = false,
						priority = 0,
						position = taskIndex,
						assigneeIds = {},
					},
				})
			end
		end
		check(f.workspace.commit("batch", nil, nil, { operations = operations }))
	end
	test("500 local tasks transfer in bounded steps without omissions", function()
		local f = fixture()
		seedBulk(f, 1, 500, false)
		local engine = f.engine()
		engine.prepare()
		check(f.status.plan.ready)
		engine.apply()
		check(f.status.stage == "complete" and f.nextId == 500 and f.writes == 50)
		check(#f.cloud["online-list"].items == 500 and #f.workspace.read().conflicts == 0)
		task.wait()
	end)
	test("50 lists and 1000 tasks recover a lost mid transfer response without duplicates", function()
		local f = fixture()
		seedBulk(f, 50, 20, false)
		local engine = f.engine()
		engine.prepare()
		check(f.status.plan.ready)
		f.afterWrite = function()
			if f.writes == 23 then
				f.uncertain = true
			end
		end
		engine.apply()
		check(f.status.stage == "paused" and f.status.percent < 100)
		f.afterWrite = nil
		engine = f.engine()
		engine.prepare()
		check(f.status.plan.ready)
		engine.apply()
		check(f.status.stage == "complete" and f.nextId == 1000)
		local lists, tasks = 0, 0
		for _, detail in f.cloud do
			lists += 1
			tasks += #detail.items
		end
		check(lists == 50 and tasks == 1000 and #f.workspace.read().conflicts == 0)
		task.wait()
	end)
	test("20 same name local lists join before creating one online list", function()
		local f = fixture()
		seedBulk(f, 20, 10, true)
		local engine = f.engine()
		engine.prepare()
		for _ = 1, 20 do
			check(f.status.plan.ready)
			engine.apply()
			if f.status.stage == "complete" then
				break
			end
			task.wait()
		end
		local lists, tasks = 0, 0
		for _, detail in f.cloud do
			lists += 1
			tasks += #detail.items
		end
		check(f.status.stage == "complete" and lists == 1 and tasks == 200 and f.nextId == 200)
	end)
	test("restoring a locally deleted list survives another comparison and completion", function()
		local f = fixture()
		local engine = f.engine()
		engine.prepare()
		engine.apply()
		local list = f.workspace.read().lists[1]
		check(f.workspace.commit("patch", list.id, nil, { deleted = true }))
		engine = f.engine()
		engine.prepare()
		check(f.status.issue.kind == "list_delete")
		engine.choose("restore_local", f.status.issue)
		local writes = f.writes
		engine.apply()
		check(not f.workspace.read().lists[1].deleted, "The chosen list stayed in local trash")
		check(f.writes == writes and f.status.stage == "review", "Restoration skipped its fresh review")
		engine.apply()
		check(f.status.stage == "complete" and not f.workspace.read().lists[1].dirty)
		check(f.nextId == 1 and #f.cloud["online-list"].items == 1, "Restoration duplicated a task")
	end)
	return passed
end
