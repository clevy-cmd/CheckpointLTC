return function(Actions, Client, Store, Debounce, Config)
	local passed = {}
	local function test(name, work)
		work()
		table.insert(passed, name)
	end
	local function waitFor(predicate)
		local deadline = os.clock() + 3
		while not predicate() and os.clock() < deadline do
			task.wait()
		end
		assert(predicate(), "Timed out waiting for the fake response")
	end
	Config.interaction.debounceSeconds = 0.02
	Store.set({ userId = 1, phase = "signedOut" })
	test("manual refresh clears connection delays but silent refresh does not", function()
		local original = Client.retryConnection
		local retries = 0
		Client.retryConnection = function()
			retries += 1
		end
		Actions.refresh(true)
		Actions.refresh(true, { background = true })
		assert(retries == 0, "An automatic refresh cleared the connection delay")
		Actions.refresh(false)
		Actions.refresh()
		assert(retries == 2, "Manual refresh did not clear the connection delay")
		Client.retryConnection = original
	end)
	test("sync retry draft and login clear connection delays", function()
		local original, originalLogin = Client.retryConnection, Client.loginStart
		local quick, userId = Config.quickLogin, Store.get().userId
		local retries = 0
		Client.retryConnection = function()
			retries += 1
		end
		Client.loginStart = function()
			return { ok = false, error = { code = "fixture", status = 0, message = "Fixture sign in stopped" } }
		end
		Config.quickLogin = false
		Actions.syncNow()
		Actions.retryOfflineDraft({})
		Actions.startLogin()
		waitFor(function()
			return not Debounce.isBusy("login")
		end)
		assert(retries == 3, "An explicit connection retry kept the old delay")
		Client.retryConnection, Client.loginStart = original, originalLogin
		Config.quickLogin = quick
		Store.set({ userId = userId })
	end)
	test("delayed setting intent cannot use a newer sign-in", function()
		Actions.setAutoAssignees("fixturelist", { 1 })
		Client.epoch += 1
		task.wait(0.08)
		assert(Client.updates == 0, "Old delayed mutation reached the newer session")
	end)
	test("account change during name lookup prevents the subsequent membership write", function()
		Actions.addPerson("fixturelist", "FixtureUser", "editor", false)
		waitFor(function()
			return Client.lookupStarted
		end)
		Client.epoch += 1
		Client.releaseLookup = true
		waitFor(function()
			return not Debounce.isBusy("addPerson")
		end)
		assert(Client.members == 0, "Membership write crossed account generations")
		assert(Store.get().names[123] == nil, "Old lookup populated the newer account cache")
	end)
	test("late account response cannot replace the current account state", function()
		Actions.loadMe()
		waitFor(function()
			return Client.meStarted
		end)
		Client.epoch += 1
		Client.releaseMe = true
		waitFor(function()
			return not Debounce.isBusy("loadMe")
		end)
		assert(Store.get().me == nil, "Old account response was applied")
	end)
	test("reset debounce cannot let an old completion release a newer operation", function()
		local oldReleased, newReleased, oldDone = false, false, false
		Debounce.run("ownership", function()
			waitFor(function()
				return oldReleased
			end)
			oldDone = true
		end, 0)
		Debounce.reset()
		Debounce.run("ownership", function()
			waitFor(function()
				return newReleased
			end)
		end, 0)
		oldReleased = true
		waitFor(function()
			return oldDone
		end)
		assert(Debounce.isBusy("ownership"), "Old completion released the newer owner's lock")
		newReleased = true
		waitFor(function()
			return not Debounce.isBusy("ownership")
		end)
	end)
	test("A to B to A navigation rejects the old denial and starts a fresh read", function()
		Store.set({ listId = "fixturelist", view = "list" })
		Actions.loadDetail("fixturelist", true)
		waitFor(function()
			return Client.detailStarted
		end)
		Store.set({ listId = "otherlist" })
		Store.set({ listId = "fixturelist" })
		Client.releaseDetail = true
		waitFor(function()
			return Client.detailReads == 2 and not Debounce.isBusy("detail:fixturelist")
		end)
		assert(Store.get().listId == "fixturelist", "Old access denial cleared the reopened list")
		assert(Store.get().detailError == "Fresh fixture response", "Fresh read did not supersede the obsolete result")
		Store.clear("listId", "detailError")
	end)
	test("an older home response cannot overwrite a newer poll or its cache", function()
		Store.set({ phase = "ready" })
		Actions.refreshHome(true)
		waitFor(function()
			return Client.homeStarted
		end)
		Actions.refresh(true, { background = true })
		waitFor(function()
			return Store.get().home and Store.get().home.marker == "newer"
		end)
		Client.releaseHome = true
		waitFor(function()
			return not Debounce.isBusy("refreshHome")
		end)
		assert(Store.get().home.marker == "newer", "Old standalone home response replaced the newer poll")
	end)
	test("an in-flight notification snapshot cannot undo a local read", function()
		Store.set({
			notifications = { unread = 1, list = { { id = 42, actorId = 123, kind = "item.assigned", read = false } } },
		})
		Actions.loadNotifications()
		waitFor(function()
			return Client.notificationsStarted
		end)
		Actions.markNotificationsRead({ "n:42" })
		Client.releaseNotifications = true
		waitFor(function()
			return not Debounce.isBusy("notifications")
		end)
		assert(
			Store.get().notifications.unread == 0 and Store.get().notifications.list[1].read,
			"Old snapshot reverted a local read"
		)
		Store.set({ phase = "signedOut" })
	end)
	test("shutdown ignores an already-running response", function()
		Client.meStarted, Client.releaseMe = false, false
		Actions.loadMe()
		waitFor(function()
			return Client.meStarted
		end)
		Actions.shutdown()
		Client.releaseMe = true
		waitFor(function()
			return not Debounce.isBusy("loadMe")
		end)
		assert(Store.get().me == nil, "Response mutated a stopped plugin")
	end)
	return passed
end
