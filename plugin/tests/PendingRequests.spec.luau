return function(PendingRequests, LocalJournal)
	local passed, serial = {}, 0
	local function check(value, message)
		assert(value, message or "Pending request invariant failed")
	end
	local function copy(value)
		if type(value) ~= "table" then
			return value
		end
		local out = {}
		for key, child in value do
			out[key] = copy(child)
		end
		return out
	end
	local function fixture(storage)
		serial += 1
		local f = { storage = storage or {}, epoch = 1, state = { userId = 1 }, fail = false, failReceipt = false }
		f.requests = PendingRequests.new({
			changed = function(count, warning)
				f.indicatorCount = count
				f.indicatorWarning = warning
			end,
		}, {
			LocalJournal = LocalJournal,
			journalOptions = { owner = "requests-" .. serial, firstSlot = 1 },
			Auth = {
				getSetting = function(key)
					return copy(f.storage[key])
				end,
				setSetting = function(key, value)
					if f.fail or f.failReceipt and string.sub(key, 1, 11) == "requestAck:" then
						return false
					end
					f.storage[key] = copy(value)
					return true
				end,
			},
			Client = {
				generation = function()
					return f.epoch
				end,
				hasSession = function()
					return true
				end,
			},
			Store = {
				get = function()
					return f.state
				end,
			},
		})
		f.requests.load()
		function f.prepare(title)
			return f.requests.prepare("createList", { title = title or "Probe" })
		end
		return f
	end
	local function success()
		return { ok = true, status = 200, data = { list = { id = "probe" } } }, true
	end
	local function test(name, work)
		work()
		table.insert(passed, name)
	end
	test("new intent is saved before execution and matching uncertain intent cannot acquire a new identity", function()
		local f = fixture()
		local entry = f.prepare()
		check(entry)
		check(f.prepare() == nil)
		local result = f.requests.run(entry, function(saved, execution)
			check(saved.id == entry.id)
			check(execution.checkpoint({ attempted = true }))
			return success()
		end)
		check(result.ok and #f.requests.list() == 0)
		local nextEntry = f.prepare()
		check(nextEntry and nextEntry.id ~= entry.id)
	end)
	test("saved inputs are detached and immutable", function()
		local f = fixture()
		local input = { title = "Original", nested = { value = false } }
		local entry = f.requests.prepare("createList", input)
		input.title = "Changed elsewhere"
		check(entry.input.title == "Original")
		check(not pcall(function()
			entry.input.nested.value = true
		end))
		f.requests.run(entry, function(saved, execution)
			check(not execution.checkpoint({ id = "replacement" }))
			check(saved.id == entry.id)
			return success()
		end)
	end)
	test(
		"uncertain requests survive restart with the original identity and completion suppresses old copies",
		function()
			local f = fixture()
			local entry = f.prepare()
			f.requests.run(entry, function()
				return { ok = false, error = { message = "Network loss", code = "network", status = 0 } }
			end)
			local restarted = fixture(f.storage)
			local recovered = restarted.requests.list()[1]
			check(recovered.id == entry.id)
			check(restarted.requests.run(recovered, success).ok)
			check(#fixture(f.storage).requests.list() == 0)
		end
	)
	test("pending delivery is retained without being labeled complete", function()
		local f = fixture()
		local entry = f.requests.prepare("submitSupport", { kind = "bug", title = "Probe" })
		f.requests.run(entry, function()
			return {
				ok = true,
				status = 202,
				data = { sent = false, pending = true, message = "Awaiting confirmation" },
			},
				false
		end)
		check(#f.requests.list() == 1 and f.requests.list()[1].state == "pending")
	end)
	test("native save failures block execution and retain a copyable in-memory description", function()
		local f = fixture()
		f.fail = true
		check(f.prepare() == nil)
		local entry = f.requests.list()[1]
		check(entry.input.title == "Probe")
		local called = false
		check(not f.requests.run(entry, function()
			called = true
			return success()
		end).ok)
		check(not called)
		f.fail = false
		check(f.requests.run(entry, success).ok)
	end)
	test("old account execution cannot checkpoint or finish another account", function()
		local f = fixture()
		local entry = f.prepare()
		local result = f.requests.run(entry, function(_, execution)
			check(execution.checkpoint({ attempted = true }))
			f.state.userId = 2
			f.epoch += 1
			f.requests.load()
			check(f.prepare("Account two"))
			check(not execution.current() and not execution.checkpoint({ state = "done" }))
			return success()
		end)
		check(not result.ok and result.error.code == "context_changed")
		check(f.requests.list()[1].input.title == "Account two")
		f.state.userId = 1
		f.epoch += 1
		f.requests.load()
		check(f.requests.list()[1].id == entry.id and f.requests.list()[1].attempted)
	end)
	test("exceptions release busy state and leave the request recoverable", function()
		local f = fixture()
		local entry = f.prepare()
		check(not f.requests.run(entry, function()
			error("Injected failure")
		end).ok)
		check(f.requests.run(entry, success).ok)
	end)
	test("failed completion receipts retain accepted identity for a status-only recovery", function()
		local f = fixture()
		local entry = f.prepare()
		f.failReceipt = true
		check(f.requests.run(entry, success).ok)
		check(f.requests.list()[1].state == "accepted")
		local restarted = fixture(f.storage)
		check(restarted.requests.list()[1].id == entry.id)
		check(restarted.requests.run(restarted.requests.list()[1], success).ok)
		check(#fixture(f.storage).requests.list() == 0)
	end)
	test("two windows retain separate intents and foreign completion does not remove the other", function()
		local shared = {}
		local a, b = fixture(shared), fixture(shared)
		local first = a.prepare("A")
		local second = b.prepare("B")
		a.requests.load()
		b.requests.load()
		check(#a.requests.list() == 2 and #b.requests.list() == 2)
		check(a.requests.run(first, success).ok)
		b.requests.load()
		check(#b.requests.list() == 1 and b.requests.list()[1].id == second.id)
	end)
	test("ordinary in-flight work does not display a recovery warning", function()
		local f = fixture()
		local entry = f.prepare()
		check(f.indicatorCount == 0)
		f.requests.run(entry, function()
			check(f.indicatorCount == 0)
			return { ok = false, error = { code = "network", message = "Fixture lost response", status = 0 } }
		end)
		check(f.indicatorCount == 1)
		f.requests.run(entry, function()
			check(f.indicatorCount == 0)
			return success()
		end)
		check(f.indicatorCount == 0)
	end)
	return { passed = #passed, cases = passed }
end
