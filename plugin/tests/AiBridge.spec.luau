-- The runner exposes run/activation only on an isolated cloned module. It never
-- starts a native connection or submits a real task.
return function(Bridge, Client, Store, Actions)
	local passed = {}
	local function check(value)
		assert(value, "AI command changed an unreviewed draft or accepted a stale session")
	end
	local function test(name, action)
		local text, link = "Reviewed draft", nil
		local ctx = {
			listView = {
				draft = function()
					return { text = text, link = link }
				end,
				composer = {
					setText = function(_, value)
						text = value
					end,
				},
				clearLink = function()
					link = nil
				end,
			},
		}
		Client.epoch, Client.calls, Actions.syncs = 1, 0, 0
		Client.onAdd = nil
		Store.state = { listId = "listA" }
		Bridge.acceptanceActivate(ctx)
		local function edit(value, attachment)
			text, link = value, attachment
		end
		action(ctx, edit)
		Bridge.acceptanceStop()
		table.insert(passed, name)
	end
	local function submit()
		return Bridge.acceptanceRun("submitTaskDraft", { text = "Reviewed draft" }, { "listA" })
	end
	test("successful submission clears only the unchanged reviewed draft", function(ctx)
		submit()
		check(ctx.listView.draft().text == "" and Client.calls == 1 and Actions.syncs == 1)
	end)
	test("typing a newer draft during submission preserves it", function(ctx, edit)
		Client.onAdd = function()
			edit("Newer draft")
		end
		submit()
		check(ctx.listView.draft().text == "Newer draft" and Client.calls == 1)
	end)
	test("changing only the attachment preserves the composer", function(ctx, edit)
		Client.onAdd = function()
			edit("Reviewed draft", { kind = "script", path = "NewScript" })
		end
		submit()
		check(ctx.listView.draft().text == "Reviewed draft" and ctx.listView.draft().link.path == "NewScript")
	end)
	test("navigation during submission does not clear the new list composer", function(ctx)
		Client.onAdd = function()
			Store.state = { listId = "listB" }
		end
		submit()
		check(ctx.listView.draft().text == "Reviewed draft")
	end)
	test("account changes reject the late result before composer or refresh changes", function(ctx)
		Client.onAdd = function()
			Client.epoch += 1
		end
		check(not pcall(submit))
		check(ctx.listView.draft().text == "Reviewed draft" and Actions.syncs == 0)
	end)
	test("shutdown rejects the late result before composer or refresh changes", function(ctx)
		Client.onAdd = Bridge.acceptanceStop
		check(not pcall(submit))
		check(ctx.listView.draft().text == "Reviewed draft" and Actions.syncs == 0)
	end)
	test("an out-of-scope open list cannot submit a task", function()
		Store.state = { listId = "listB" }
		check(not pcall(submit) and Client.calls == 0)
	end)
	return { passed = #passed, cases = passed }
end
