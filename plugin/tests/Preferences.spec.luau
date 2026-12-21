return function(Preferences)
	local passed, guid = {}, 0
	local function copy(value)
		if type(value) ~= "table" then
			return value
		end
		local result = {}
		for key, child in value do
			result[key] = copy(child)
		end
		return result
	end
	local function eq(actual, expected)
		assert(actual == expected, "Expected " .. tostring(expected) .. ", got " .. tostring(actual))
	end
	local defaults = { compact = false, accent = "brand", notifyAssigned = true }
	local function fixture(storage, server)
		local f = {
			storage = storage or {},
			server = server or { [1] = copy(defaults), [2] = copy(defaults) },
			jobs = {},
			warnings = {},
			calls = {},
			epoch = 1,
			time = 0,
			offline = true,
		}
		f.state = { userId = 1, prefs = copy(defaults) }
		local reached
		local client = {
			null = "@@checkpointltc.null@@",
			generation = function()
				return f.epoch
			end,
			hasSession = function()
				return true
			end,
			isResultCurrent = function(result)
				return result.requestEpoch == nil or result.requestEpoch == f.epoch
			end,
			unreachable = function(result)
				return not result.ok and result.error.code == "network"
			end,
			reached = {
				connect = function(_, callback)
					reached = callback
					return {
						disconnect = function()
							reached = nil
						end,
					}
				end,
			},
			preferences = function()
				local epoch, values = f.epoch, copy(f.server[f.state.userId])
				if f.onGet then
					f.onGet()
				end
				return { ok = true, data = { preferences = values }, requestEpoch = epoch }
			end,
			savePreferences = function(patch)
				local user, epoch = f.state.userId, f.epoch
				table.insert(f.calls, { userId = user, patch = copy(patch) })
				if f.fail then
					return {
						ok = false,
						error = { code = "network", status = 0, message = "Fixture offline" },
						requestEpoch = epoch,
					}
				end
				if f.onSave then
					f.onSave(patch)
				end
				for field, value in patch do
					f.server[user][field] = value
				end
				return { ok = true, data = { preferences = copy(f.server[user]) }, requestEpoch = epoch }
			end,
		}
		f.queue = Preferences.new({
			changed = function() end,
			failed = function() end,
			warning = function(text)
				table.insert(f.warnings, text)
			end,
		}, {
			Auth = {
				getSetting = function(key)
					return copy(f.storage[key])
				end,
				setSetting = function(key, value)
					if f.storageFail then
						return false
					end
					f.storage[key] = copy(value)
					return true
				end,
			},
			Client = client,
			Store = {
				defaultPrefs = defaults,
				get = function()
					return f.state
				end,
				set = function(patch)
					for key, value in patch do
						f.state[key] = value
					end
				end,
			},
			Offline = {
				enabled = function()
					return f.offline
				end,
			},
			task = {
				spawn = function(fn)
					table.insert(f.jobs, fn)
				end,
				delay = function() end,
			},
			HttpService = {
				GenerateGUID = function()
					guid += 1
					return "fixture-id-" .. tostring(guid)
				end,
			},
			clock = function()
				return f.time
			end,
		})
		function f.drain()
			local count = 0
			while #f.jobs > 0 do
				count += 1
				assert(count < 20, "Unexpected preference retry loop")
				table.remove(f.jobs, 1)()
			end
		end
		function f.resume()
			if reached then
				reached(true)
			end
		end
		return f
	end
	local function test(name, run)
		local ok, problem = pcall(run)
		assert(ok, name .. ": " .. tostring(problem))
		table.insert(passed, name)
	end

	test("newer per-key edits survive an older save acknowledgement", function()
		local f = fixture()
		f.queue.set("compact", true)
		local first = true
		f.onSave = function()
			if first then
				first = false
				f.queue.set("compact", false)
			end
		end
		f.queue.flush()
		f.drain()
		eq(#f.calls, 2)
		eq(f.server[1].compact, false)
		eq(f.state.prefs.compact, false)
		eq(f.storage["preferenceAck:1:compact"], f.storage["preferencePending:1:compact"].id)
	end)
	test("an older load cannot overwrite an edit that already finished saving", function()
		local f = fixture()
		f.onGet = function()
			f.queue.set("compact", true)
			f.queue.flush()
			f.drain()
		end
		f.queue.load()
		f.drain()
		eq(f.state.prefs.compact, true)
	end)
	test("offline restart restores pending values including false", function()
		local f = fixture()
		f.queue.set("notifyAssigned", false)
		f.fail = true
		f.queue.flush()
		f.drain()
		local restarted = fixture(f.storage, f.server)
		restarted.queue.load()
		eq(restarted.state.prefs.notifyAssigned, false)
		restarted.drain()
		eq(restarted.server[1].notifyAssigned, false)
	end)
	test("different windows retain independent preference keys", function()
		local a = fixture()
		local b = fixture(a.storage, a.server)
		a.queue.set("compact", true)
		b.queue.set("accent", "blue")
		a.queue.flush()
		b.queue.flush()
		a.drain()
		b.drain()
		eq(a.server[1].compact, true)
		eq(a.server[1].accent, "blue")
	end)
	test("old same-key receipt cannot erase a newer pending value", function()
		local a = fixture()
		local b = fixture(a.storage, a.server)
		a.queue.set("compact", true)
		a.queue.flush()
		a.onSave = function()
			b.queue.set("compact", false)
		end
		a.drain()
		local restart = fixture(a.storage, a.server)
		restart.queue.load()
		restart.drain()
		eq(a.server[1].compact, false)
	end)
	test("account transition cannot replay old settings into a new account", function()
		local f = fixture()
		f.queue.set("compact", true)
		f.onSave = function()
			f.state.userId, f.epoch = 2, 2
			f.queue.load()
		end
		f.queue.flush()
		f.drain()
		eq(f.state.prefs.compact, false)
		eq(f.server[1].compact, true)
		eq(f.server[2].compact, false)
		eq(f.storage["preferenceAck:1:compact"], nil)
	end)
	test("offline-disabled failure preserves the existing rollback behavior", function()
		local f = fixture()
		f.offline, f.fail = false, true
		f.queue.set("compact", true)
		f.queue.flush()
		f.drain()
		eq(f.state.prefs.compact, false)
		f.fail = false
		f.queue.load()
		f.drain()
		eq(f.server[1].compact, false)
	end)
	test("shutdown keeps the durable patch for a later plugin instance", function()
		local f = fixture()
		f.queue.set("accent", "blue")
		f.queue.stop()
		f.drain()
		local restarted = fixture(f.storage, f.server)
		restarted.queue.load()
		restarted.drain()
		eq(restarted.server[1].accent, "blue")
	end)
	test("failed persistence cannot silently replace a new intent with its old record", function()
		local f = fixture()
		f.queue.set("compact", false)
		f.queue.flush()
		f.drain()
		f.storageFail = true
		f.queue.set("compact", true)
		f.queue.flush()
		f.drain()
		eq(f.state.prefs.compact, true)
		eq(f.server[1].compact, false)
		f.storageFail = false
		f.queue.flush()
		f.drain()
		eq(f.server[1].compact, true)
	end)
	return { passed = #passed, cases = passed }
end
