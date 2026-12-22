return function(makeFixture)
	local passed = {}
	local function waitFor(predicate)
		local deadline = os.clock() + 2
		while not predicate() and os.clock() < deadline do
			task.wait()
		end
		assert(predicate(), "Timed out waiting for the isolated login response")
	end
	for _, quick in { false, true } do
		local fixture = makeFixture(quick)
		local actions, client, store, debounce = fixture.Actions, fixture.Client, fixture.Store, fixture.Debounce
		actions.startLogin()
		waitFor(function()
			return client.started
		end)
		for _ = 1, 100 do
			actions.startLogin()
		end
		assert(client.calls == 1, "Repeated clicks started overlapping login requests")
		actions.cancelLogin()
		client.release = true
		waitFor(function()
			return not debounce.isBusy("login")
		end)
		assert(store.get().phase == "signedOut" and store.get().login == nil, "A cancelled login reopened")
		assert(
			store.get().busyMessage == nil and fixture.savedKeys() == 0,
			"A late reply saved a key or kept startup busy"
		)
		actions.shutdown()
		table.insert(
			passed,
			if quick
				then "cancelled quick login ignores late credentials"
				else "cancelled browser login ignores late start"
		)
	end
	local fixture = makeFixture(false)
	if not fixture.Config.localWorkspaces then
		fixture.Actions.shutdown()
		return passed
	end
	fixture.Client.localMode = true
	fixture.Store.set({ phase = "ready", mode = "local" })
	fixture.Actions.startLogin()
	waitFor(function()
		return fixture.Client.started
	end)
	fixture.Actions.cancelLogin()
	fixture.Client.release = true
	waitFor(function()
		return not fixture.Debounce.isBusy("login")
	end)
	assert(fixture.Store.get().phase == "ready" and fixture.Store.get().mode == "local", "Cancellation left local mode")
	assert(
		fixture.Store.get().login == nil and fixture.savedKeys() == 0,
		"A cancelled local sign in accepted a late reply"
	)
	fixture.Actions.shutdown()
	table.insert(passed, "cancelled sign in preserves local mode")
	for _, quick in { false, true } do
		local f = makeFixture(quick)
		f.Actions.startLogin()
		waitFor(function()
			return f.Client.started
		end)
		for _ = 1, 25 do
			f.Actions.useLocally()
			f.Actions.startLogin()
		end
		task.wait()
		local calls = f.Client.calls
		f.Actions.cancelLogin()
		f.Client.release = true
		waitFor(function()
			return f.Client.finished == f.Client.calls
		end)
		assert(calls == 1, "Switching local mode started overlapping login requests")
		assert(f.Store.get().mode == "local" and f.Store.get().phase == "ready", "Login switching lost local mode")
		assert(f.savedKeys() == 0 and f.Store.get().login == nil, "An obsolete login saved credentials")
		f.Actions.shutdown()
		table.insert(
			passed,
			if quick
				then "quick login and local switching keep one request"
				else "browser login and local switching keep one request"
		)
	end
	return passed
end
