return function(LocalWorkspace, LocalJournal, Reconciliation)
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
	local function fixture()
		local f = { storage = {}, fail = false, silent = false }
		f.auth = {
			getSetting = function(key)
				return copy(f.storage[key])
			end,
			setSetting = function(key, value)
				if f.fail then
					return false
				end
				if not f.silent then
					f.storage[key] = copy(value)
				end
				return true
			end,
		}
		function f.open(scope, owner, maxBytes)
			return LocalWorkspace.new(scope or "7", {
				Auth = f.auth,
				LocalJournal = LocalJournal,
				journalOptions = { owner = owner or "window-a", slots = 4, firstSlot = 1 },
				clock = function()
					return 1000
				end,
				maxBytes = maxBytes,
			})
		end
		return f
	end
	test("local lists and tasks survive restarting the workspace", function()
		local f = fixture()
		local a = f.open()
		check(a.commit("createList", "local-list:a", nil, { title = "Saved list", archived = false }))
		check(a.commit("addItem", "local-list:a", "local-task:a", { text = "Saved task", done = false, position = 1 }))
		local restored = f.open("7", "window-b").read()
		check(
			#restored.lists == 1
				and restored.lists[1].items[1].text == "Saved task"
				and restored.lists[1].items[1].done == false
		)
	end)
	test("separate computer workspaces cannot read another Studio account", function()
		local f = fixture()
		check(f.open("7").commit("createList", "a", nil, { title = "Private list" }))
		check(#f.open("8", "another").read().lists == 0 and #f.open("guest", "guest").read().lists == 0)
	end)
	test("deletions remain explicit across restarts", function()
		local f = fixture()
		local a = f.open()
		check(a.commit("createList", "a", nil, { title = "Deleted list" }))
		check(a.commit("patch", "a", nil, { deleted = true }))
		check(f.open("7", "b").read().lists[1].deleted == true)
	end)
	test("two windows adding different lists both survive", function()
		local f = fixture()
		local a, b = f.open("7", "a"), f.open("7", "b")
		check(a.commit("createList", "a", nil, { title = "First" }))
		check(b.commit("createList", "b", nil, { title = "Second" }))
		check(#f.open("7", "restart").read().lists == 2)
	end)
	test("old journal slots can be reused only after their contents are saved elsewhere", function()
		local f = fixture()
		for index = 1, 12 do
			local workspace = f.open("7", "window-" .. index)
			check(workspace.commit("createList", "list-" .. index, nil, { title = "List " .. index }))
		end
		check(#f.open("7", "restart").read().lists == 12)
	end)
	test("a failed write is reported without replacing previously saved work", function()
		local f = fixture()
		local a = f.open()
		check(a.commit("createList", "a", nil, { title = "Original" }))
		f.fail = true
		check(not a.commit("patch", "a", nil, { title = "Unsaved" }))
		check(a.warning() and a.read().lists[1].title == "Unsaved")
		check(f.open("7", "disk-read").read().lists[1].title == "Original")
		f.fail = false
		check(a.commit("patch", "a", nil, { title = "Retried" }))
		check(not a.warning() and f.open("7", "b").read().lists[1].title == "Retried")
	end)
	test("silent native storage failures are detected", function()
		local f = fixture()
		local a = f.open()
		f.silent = true
		check(not a.commit("createList", "a", nil, { title = "Not durable" }))
		check(a.warning() and #a.read().lists == 1)
		check(#f.open("7", "disk-read").read().lists == 0)
	end)
	test("capacity errors preserve the original workspace", function()
		local f = fixture()
		local a = f.open("7", "a", 50)
		check(not a.commit("createList", "a", nil, { title = string.rep("Large", 100) }))
		check(#a.read().lists == 0)
	end)
	test("returned tables cannot mutate saved state", function()
		local f = fixture()
		local a = f.open()
		check(a.commit("createList", "a", nil, { title = "Original" }))
		a.read().lists[1].title = "Changed outside the repository"
		check(a.read().lists[1].title == "Original")
	end)
	test("independent field edits from separate windows compose", function()
		local f = fixture()
		local a = f.open("7", "a")
		check(a.commit("createList", "a", nil, { title = "Original", archived = false }))
		local b = f.open("7", "b")
		check(a.commit("patch", "a", nil, { title = "Renamed" }))
		check(b.commit("patch", "a", nil, { archived = true }))
		local list = f.open("7", "restart").read().lists[1]
		check(list.title == "Renamed" and list.archived == true)
	end)
	test("concurrent same field edits are retained as a review issue", function()
		local f = fixture()
		local a = f.open("7", "a")
		check(a.commit("createList", "a", nil, { title = "Original" }))
		local b = f.open("7", "b")
		check(a.commit("patch", "a", nil, { title = "Window A" }))
		check(b.commit("patch", "a", nil, { title = "Window B" }))
		local restored = f.open("7", "restart").read()
		check(#restored.conflicts == 1 and restored.lists[1].title == "Window A")
		check(restored.conflicts[1].localValue == "Window B")
	end)
	test("guest adoption keeps identities and cannot be repeated into another account", function()
		local f = fixture()
		local guest = f.open("guest", "guest")
		check(guest.commit("createList", "local-list:guest0001", nil, { title = "Guest work" }))
		check(guest.commit("claim", nil, nil, { accountId = 7 }))
		local destination = f.open("7", "account")
		check(destination.adopt(guest.read(), 7))
		check(destination.read().lists[1].id == "local-list:guest0001")
		check(not f.open("8", "other").adopt(guest.read(), 8))
		check(not guest.commit("claim", nil, nil, { accountId = 8 }))
		local revision = destination.read().revision
		check(destination.adopt(guest.read(), 7))
		check(destination.read().revision == revision)
	end)
	test("a reviewed local conflict resolves without creating a second conflict", function()
		local f = fixture()
		local a = f.open("7", "a")
		check(a.commit("createList", "a", nil, { title = "Original" }))
		local b = f.open("7", "b")
		check(a.commit("patch", "a", nil, { title = "First saved" }))
		check(b.commit("patch", "a", nil, { title = "Other saved" }))
		local issue = b.read().conflicts[1]
		check(b.commit("resolve", "a", nil, { title = issue.localValue }, issue.id))
		check(#b.read().conflicts == 0 and b.read().lists[1].title == "Other saved")
	end)
	test("array contents survive native settings that convert arrays into string keyed maps", function()
		local f = fixture()
		local original = f.auth.setSetting
		local function native(value)
			if type(value) ~= "table" then
				return value
			end
			local result = {}
			for key, child in value do
				result[tostring(key)] = native(child)
			end
			return result
		end
		f.auth.setSetting = function(key, value)
			return original(key, native(value))
		end
		local a = f.open("7", "a")
		check(a.commit("createList", "a", nil, { title = "List" }))
		check(a.commit("addItem", "a", "one", { text = "First", position = 1, assigneeIds = { 7 } }))
		check(a.commit("addItem", "a", "two", { text = "Second", position = 2 }))
		local restored = f.open("7", "restart").read()
		check(#restored.lists[1].items == 2 and restored.lists[1].items[1].assigneeIds[1] == 7)
	end)
	test("a stale whole list resolution preserves a newer edit", function()
		local f = fixture()
		local a = f.open("7", "a")
		check(a.commit("createList", "a", nil, { title = "Original" }))
		local b = f.open("7", "b")
		local reviewed = b.read().lists[1]
		check(a.commit("patch", "a", nil, { title = "Newer edit" }))
		check(not b.commit("resolveSnapshot", "a", nil, { list = reviewed }, "reviewed-issue"))
		check(f.open("7", "restart").read().lists[1].title == "Newer edit")
	end)
	test("a current whole list resolution survives reopening", function()
		local f = fixture()
		local a = f.open("7", "a")
		check(a.commit("createList", "a", nil, { title = "Original" }))
		local chosen = a.read().lists[1]
		chosen.title = "Reviewed choice"
		check(a.commit("resolveSnapshot", "a", nil, { list = chosen }, "reviewed-issue"))
		check(f.open("7", "restart").read().lists[1].title == "Reviewed choice")
	end)
	return passed
end
