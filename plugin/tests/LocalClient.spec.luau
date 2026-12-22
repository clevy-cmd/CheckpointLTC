return function(LocalClient, LocalWorkspace, LocalJournal, Reconciliation)
	local passed = {}
	local activeName = ""
	local function check(value, message)
		assert(value, message or activeName)
	end
	local function test(name, work)
		activeName = name
		work()
		table.insert(passed, name)
	end
	local function fixture(userId)
		local storage = {}
		local auth = {
			getSetting = function(key)
				return Reconciliation.copy(storage[key])
			end,
			setSetting = function(key, value)
				storage[key] = Reconciliation.copy(value)
				return true
			end,
		}
		local workspace = LocalWorkspace.new(
			"probe",
			{ Auth = auth, LocalJournal = LocalJournal, journalOptions = { owner = "probe", slots = 4, firstSlot = 1 } }
		)
		return LocalClient.new(workspace, userId or 7), workspace
	end
	test("local create edit and complete return saved data after refresh", function()
		local client = fixture()
		local created = client.request("POST", "/v1/lists", { title = "Local list" })
		check(created.ok)
		local id = created.data.list.id
		local added = client.request("POST", "/v1/lists/" .. id .. "/items", { text = "Original" })
		check(added.ok)
		local updated = client.request(
			"PATCH",
			"/v1/items/" .. added.data.item.id,
			{ text = "Edited", done = true, version = added.data.item.version }
		)
		check(updated.ok)
		local loaded = client.request("GET", "/v1/lists/" .. id)
		check(loaded.data.items[1].text == "Edited" and loaded.data.items[1].done and loaded.data.list.doneCount == 1)
	end)
	test("local mode works without any Roblox account identity", function()
		local client = fixture(0)
		check(client.request("POST", "/v1/lists", { title = "Guest list" }).ok)
		check(#client.request("GET", "/v1/lists").data.mine == 1)
	end)
	test("stale edits cannot silently replace a newer local value", function()
		local client = fixture()
		local id = client.request("POST", "/v1/lists", { title = "List" }).data.list.id
		local added = client.request("POST", "/v1/lists/" .. id .. "/items", { text = "Original" }).data.item
		check(client.request("PATCH", "/v1/items/" .. added.id, { notes = "First edit", version = added.version }).ok)
		local stale =
			client.request("PATCH", "/v1/items/" .. added.id, { notes = "Stale edit", version = added.version })
		check(not stale.ok and stale.error.code == "conflict")
		check(client.request("GET", "/v1/items/" .. added.id).data.item.notes == "First edit")
	end)
	test("local deletion is restorable and keeps a tombstone", function()
		local client, workspace = fixture()
		local id = client.request("POST", "/v1/lists", { title = "List" }).data.list.id
		local item = client.request("POST", "/v1/lists/" .. id .. "/items", { text = "Task" }).data.item
		check(client.request("DELETE", "/v1/items/" .. item.id).ok)
		check(#client.request("GET", "/v1/trash").data.items == 1)
		check(workspace.read().lists[1].items[1].deleted)
		check(client.request("POST", "/v1/items/" .. item.id .. "/restore").ok)
		check(#client.request("GET", "/v1/lists/" .. id).data.items == 1)
	end)
	test("local preference changes stay in the workspace", function()
		local client, workspace = fixture()
		check(client.request("PATCH", "/v1/preferences", { compact = true }).ok)
		check(workspace.read().prefs.compact == true)
	end)
	test("online features return a login requirement without pretending success", function()
		local client = fixture()
		for _, request in
			{
				{ "POST", "/v1/lists/open" },
				{ "GET", "/v1/mcp/connections" },
				{ "POST", "/v1/submissions" },
				{ "GET", "/v1/sessions" },
				{ "GET", "/v1/users?username=Somebody" },
			}
		do
			local result = client.request(request[1], request[2], {})
			check(not result.ok and result.error.code == "online_required")
		end
	end)
	test("duplicating a local list gives every copied task a new identity", function()
		local client = fixture()
		local id = client.request("POST", "/v1/lists", { title = "List" }).data.list.id
		local original = client.request("POST", "/v1/lists/" .. id .. "/items", { text = "Task" }).data.item
		local duplicate = client.request("POST", "/v1/lists/" .. id .. "/duplicate")
		check(duplicate.ok and duplicate.data.list.id ~= id and duplicate.data.items[1].id ~= original.id)
	end)
	test("bundled templates are created locally with all tasks", function()
		local client = fixture()
		local result = client.request("POST", "/v1/lists", { template = "triage" })
		check(result.ok and #result.data.items == 6 and result.data.items[1].section == "New")
	end)
	test("JSON imports preserve task fields and export without a cloud URL", function()
		local client = fixture()
		local content = game:GetService("HttpService"):JSONEncode({
			title = "Imported",
			items = { { text = "Task", notes = "Notes", dueAt = 1000, done = true, priority = 2, label = "Bug" } },
		})
		local result = client.request("POST", "/v1/lists/import", { format = "json", content = content })
		check(result.ok and result.data.items[1].dueAt == 1000 and result.data.items[1].notes == "Notes")
		local exported = client.request("POST", "/v1/lists/" .. result.data.list.id .. "/export", { format = "json" })
		local parsed = game:GetService("HttpService"):JSONDecode(exported.data.content)
		check(exported.ok and parsed.items[1].done and parsed.items[1].label == "Bug")
	end)
	test("a malformed import cannot leave a partial list", function()
		local client = fixture()
		local content = game:GetService("HttpService")
			:JSONEncode({ title = "Invalid", items = { { text = "Valid" }, { text = false } } })
		check(not client.request("POST", "/v1/lists/import", { format = "json", content = content }).ok)
		check(#client.request("GET", "/v1/lists").data.mine == 0)
	end)
	test("split and undo save atomically with increasing revisions", function()
		local client = fixture()
		local id = client.request("POST", "/v1/lists", { title = "List" }).data.list.id
		local original = client.request("POST", "/v1/lists/" .. id .. "/items", { text = "Original" }).data.item
		local split = client.request(
			"POST",
			"/v1/items/" .. original.id .. "/split",
			{ parts = { "First", "Second" }, version = original.version }
		)
		check(split.ok and #split.data.items == 2)
		local undone = client.request("POST", "/v1/lists/" .. id .. "/undo")
		check(undone.ok and #undone.data.items == 1 and undone.data.items[1].text == "Original")
		check(undone.data.revision > split.data.revision)
	end)
	test("local undo restores values without accepting old item versions", function()
		local client = fixture()
		local id = client.request("POST", "/v1/lists", { title = "List" }).data.list.id
		local original = client.request("POST", "/v1/lists/" .. id .. "/items", { text = "Original" }).data.item
		local edited =
			client.request("PATCH", "/v1/items/" .. original.id, { text = "Changed", version = original.version })
		check(edited.ok)
		local undone = client.request("POST", "/v1/lists/" .. id .. "/undo")
		check(
			undone.ok
				and undone.data.items[1].text == "Original"
				and undone.data.items[1].version > edited.data.item.version
		)
	end)
	test("invalid task updates cannot corrupt a saved local task", function()
		local client = fixture()
		local created = client.request("POST", "/v1/lists", { title = "Validation" })
		local listId = created.data.list.id
		local added = client.request("POST", "/v1/lists/" .. listId .. "/items", { text = "Keep me", done = true })
		local path = "/v1/items/" .. added.data.item.id
		for _, fields in
			{
				{ text = 42 },
				{ text = "   " },
				{ done = "yes" },
				{ priority = 7 },
				{ dueAt = -1 },
				{ notes = string.rep("x", 2001) },
				{ position = math.huge },
			}
		do
			local result = client.request("PATCH", path, fields)
			check(not result.ok and result.error.code == "bad_request")
		end
		local unchanged = client.request("GET", path).data.item
		check(unchanged.text == "Keep me" and unchanged.done == true)
		check(client.request("PATCH", path, { done = false }).ok)
		check(client.request("GET", path).data.item.done == false)
	end)
	test("invalid local list fields are rejected without changing the name", function()
		local client = fixture()
		local created = client.request("POST", "/v1/lists", { title = "Original" })
		local path = "/v1/lists/" .. created.data.list.id
		for _, fields in
			{
				{ title = {} },
				{ title = "   " },
				{ title = string.rep("x", 61) },
				{ archived = "yes" },
				{ placeId = -1 },
			}
		do
			check(not client.request("PATCH", path, fields).ok)
		end
		check(client.request("GET", path).data.list.title == "Original")
		check(not client.request("POST", "/v1/lists", { title = {} }).ok)
	end)
	test("every online feature is refused locally without changing local work", function()
		local client, workspace = fixture()
		local id = client.request("POST", "/v1/lists", { title = "Local control" }).data.list.id
		local item = client.request("POST", "/v1/lists/" .. id .. "/items", { text = "Keep this task" }).data.item.id
		local before = workspace.read()
		local routes = {
			{ "POST", "/v1/lists/open", { code = "example" } },
			{ "PUT", "/v1/lists/" .. id .. "/members/8", { role = "admin" } },
			{ "DELETE", "/v1/lists/" .. id .. "/members/8" },
			{ "POST", "/v1/lists/" .. id .. "/assignments", { userId = 8 } },
			{ "PATCH", "/v1/lists/" .. id, { autoAssignees = { 8 } } },
			{ "POST", "/v1/lists/" .. id .. "/code" },
			{ "PATCH", "/v1/items/" .. item, { assigneeIds = { 8 } } },
			{ "POST", "/v1/items/" .. item .. "/comments", { body = "Online comment" } },
			{ "DELETE", "/v1/comments/fixture" },
			{ "GET", "/v1/lists/" .. id .. "/activity" },
			{ "GET", "/v1/lists/" .. id .. "/reports" },
			{ "POST", "/v1/lists/" .. id .. "/game-keys", { label = "Test" } },
			{ "GET", "/v1/sessions" },
			{ "DELETE", "/v1/sessions/fixture" },
			{ "GET", "/v1/mcp/connections" },
			{ "POST", "/v1/uploads", { name = "example.txt", size = 1 } },
			{ "POST", "/v1/support", { kind = "bug", body = "Test" } },
			{ "POST", "/v1/local/bindings", { ids = {} } },
			{ "POST", "/v1/local/step", {} },
		}
		for _, route in routes do
			local result = client.request(route[1], route[2], route[3])
			check(not result.ok and result.error.code == "online_required", route[1] .. " " .. route[2])
		end
		check(Reconciliation.equal(workspace.read(), before), "An online feature changed local work")
	end)
	return passed
end
