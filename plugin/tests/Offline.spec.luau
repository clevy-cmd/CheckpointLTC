-- Runs inside the local test plugin with fake storage, time and HTTP. No real
-- account writes, network requests, place changes or Play session are needed.
return function(Offline)
	local passed = {}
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
	local function eq(actual, expected, label)
		assert(
			actual == expected,
			(label or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual)
		)
	end
	local function bad(status, code)
		return { ok = false, error = { status = status, code = code or "server_error", message = "Test failure" } }
	end
	local function item(id, text, version)
		return { id = id or "real-item", text = text or "draft", version = version or 1, done = false, position = 1 }
	end
	local function success(value)
		return { ok = true, status = 200, data = { item = value or item() } }
	end
	local fixtureCount = 0
	local function fixture(storage)
		fixtureCount += 1
		local f = { storage = storage or {}, now = 2_000_000, jobs = {}, calls = {}, saveFails = false }
		f.owner = "fixture-" .. tostring(fixtureCount)
		function f.persisted(userId)
			local latest = nil
			for _, record in f.storage do
				if
					type(record) == "table"
					and record.schema == 1
					and record.owner == f.owner
					and record.userId == userId
					and (not latest or record.sequence > latest.sequence)
				then
					latest = record
				end
			end
			return if latest then latest.payload else nil
		end
		local state = { offline = {}, display = { offlineMode = true } }
		f.state = state
		local function enqueue(fn)
			table.insert(f.jobs, fn)
		end
		local client = {
			null = "@@checkpointltc.null@@",
			hasSession = function()
				return true
			end,
			isResultCurrent = function()
				return true
			end,
			unreachable = function(result)
				return not result.ok and (result.error.code == "network" or result.error.code == "invalid_response")
			end,
		}
		for _, method in { "addItem", "updateItem", "moveItem" } do
			client[method] = function(...)
				local args = { ... }
				table.insert(f.calls, { method = method, args = copy(args) })
				return if f.respond then f.respond(method, args) else success()
			end
		end
		f.offline = Offline.new({
			journalOptions = { owner = f.owner, firstSlot = 1 },
			Auth = {
				getSetting = function(key)
					if f.readNil then
						return nil
					end
					return copy(f.storage[key])
				end,
				setSetting = function(key, value)
					if f.failReceipt and string.sub(key, 1, 10) == "outboxAck:" then
						return false
					end
					if f.silentSaveFails then
						return true
					end
					if f.saveFails then
						return false
					end
					f.storage[key] = copy(value)
					return true
				end,
			},
			Client = client,
			Store = {
				get = function()
					return state
				end,
				set = function(patch)
					for key, value in patch do
						state[key] = value
					end
				end,
			},
			task = {
				spawn = enqueue,
				defer = enqueue,
				delay = function(_, fn)
					enqueue(fn)
				end,
			},
			os = {
				time = function()
					return f.now
				end,
			},
			RunService = {
				IsRunning = function()
					return false
				end,
			},
		})
		f.offline.load(1)
		function f.drain()
			local count = 0
			while #f.jobs > 0 do
				count += 1
				assert(count <= 20, "Unexpected scheduling loop")
				table.remove(f.jobs, 1)()
			end
		end
		function f.edit(fields)
			f.offline.record("list", "real-item", item(), { fields = fields or { text = "mine" }, version = 1 })
		end
		return f
	end
	local function test(name, run)
		run()
		table.insert(passed, name)
	end

	test("older unsent drafts are retained and do not auto-send", function()
		local f = fixture({
			["outbox:1"] = {
				entries = {
					{ key = "old", listId = "list", at = 1, fields = { text = "old draft" }, item = item(), rev = 0 },
				},
			},
		})
		eq(f.offline.count(), 1)
		f.offline.flush()
		f.drain()
		eq(#f.calls, 0)
		eq(f.storage["outbox:1"].entries[1].fields.text, "old draft")
	end)
	test("rate limits retain work and delay retries", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			return bad(429, "rate_limited")
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 1)
		f.offline.flush()
		f.drain()
		eq(#f.calls, 1)
		f.now += 21
		f.respond = function()
			return success()
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 0)
	end)
	test("authentication failure pauses without losing the draft", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			return bad(401, "unauthorized")
		end
		f.offline.flush()
		f.drain()
		eq(f.persisted(1).entries[1].state, "paused")
		f.now += 100
		f.offline.flush()
		f.drain()
		eq(#f.calls, 1)
	end)
	test("revoked access retains recoverable work", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			return bad(403, "forbidden")
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 1)
		eq(f.persisted(1).entries[1].state, "attention")
	end)
	test("exceptions release syncing and retain work", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			error("Injected transport exception")
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 1)
		f.respond = function()
			return success()
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 0)
	end)
	test("old account response cannot mutate a new account queue", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			f.offline.load(2)
			f.edit({ text = "account two" })
			return success()
		end
		f.offline.flush()
		f.drain()
		eq(f.persisted(1).entries[1].fields.text, "mine")
		eq(f.persisted(2).entries[1].fields.text, "account two")
		eq(f.offline.count(), 1)
	end)
	test("restart resumes completion without recreating acknowledged task", function()
		local f = fixture()
		f.offline.recordAdd("list", "temp:abc", item("temp:abc"), { text = "draft", requestKey = "stable123" })
		f.offline.record("list", "temp:abc", item("temp:abc"), { done = true, doneFrom = false })
		f.respond = function(method)
			return if method == "addItem" then success() else bad(500)
		end
		f.offline.flush()
		f.drain()
		eq(f.persisted(1).entries[1].createdId, "real-item")
		eq(f.persisted(1).entries[1].done, true)
		local restarted = fixture(f.storage)
		restarted.now += 21
		restarted.offline.retry(restarted.offline.attentionList()[1])
		restarted.drain()
		eq(#restarted.calls, 1)
		eq(restarted.calls[1].method, "updateItem")
		eq(restarted.calls[1].args[1], "real-item")
		eq(restarted.offline.count(), 0)
	end)
	test("a safe conflict rebase still uses compare-and-swap", function()
		local f = fixture()
		f.edit()
		local count = 0
		f.respond = function(_, args)
			count += 1
			if count == 1 then
				return {
					ok = false,
					error = {
						status = 409,
						code = "conflict",
						message = "Conflict",
						body = { item = item(nil, "mine", 7) },
					},
				}
			end
			eq(args[2].version, 7)
			return success(item(nil, "mine", 8))
		end
		f.offline.flush()
		f.drain()
		eq(count, 2)
		eq(f.offline.count(), 0)
	end)
	test("newer edits survive an older acknowledgement", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			f.edit({ text = "newer draft" })
			return success(item(nil, "mine", 2))
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 1)
		eq(f.persisted(1).entries[1].fields.text, "newer draft")
		eq(f.persisted(1).entries[1].version, 2)
	end)
	test("rejected movement is not reported as synced", function()
		local f = fixture()
		f.offline.record("list", "real-item", item(), { move = { aboveId = "neighbor" } })
		f.respond = function()
			return bad(403, "forbidden")
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 1)
		eq(f.persisted(1).entries[1].move.aboveId, "neighbor")
	end)
	test("failed local persistence stops requests and leaves a copyable draft", function()
		local f = fixture()
		f.edit()
		f.saveFails = true
		f.offline.flush()
		f.drain()
		eq(#f.calls, 0)
		eq(f.offline.attentionList()[1].fields.text, "mine")
	end)
	test("server retry timing is respected", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			local result = bad(429, "rate_limited")
			result.error.body = { retryAfterMs = 120_000 }
			return result
		end
		f.offline.flush()
		f.drain()
		f.now += 60
		f.offline.flush()
		f.drain()
		eq(#f.calls, 1)
		f.now += 61
		f.respond = function()
			return success()
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.count(), 0)
	end)
	test("signing in to the original account resumes an auth-paused draft", function()
		local f = fixture()
		f.edit()
		f.respond = function()
			return bad(401, "unauthorized")
		end
		f.offline.flush()
		f.drain()
		local signedIn = fixture(f.storage)
		signedIn.offline.retry(signedIn.offline.attentionList()[1])
		signedIn.drain()
		eq(signedIn.offline.count(), 0)
	end)
	test("recovering an uncertain create still sends a newer offline draft", function()
		local f = fixture()
		f.offline.recordAdd(
			"list",
			"temp:abc",
			item("temp:abc", "first draft"),
			{ text = "first draft", requestKey = "stable123" }
		)
		f.respond = function()
			return bad(0, "network")
		end
		f.offline.flush()
		f.drain()
		f.offline.record("list", "temp:abc", item("temp:abc", "newer draft"), { fields = { text = "newer draft" } })
		f.now += 21
		local updates = 0
		f.respond = function(method, args)
			if method == "addItem" then
				return success(item(nil, "first draft", 1))
			end
			updates += 1
			eq(args[2].text, "newer draft")
			eq(args[2].version, 1)
			return success(item(nil, "newer draft", 2))
		end
		f.offline.flush()
		f.drain()
		eq(updates, 1)
		eq(f.offline.count(), 0)
	end)
	test("recovered create retains its text base across another network failure", function()
		local f = fixture()
		f.offline.recordAdd("list", "temp:abc", item("temp:abc", "mine"), { text = "mine", requestKey = "stable123" })
		f.respond = function(method)
			return if method == "addItem" then success(item(nil, "teammate", 2)) else bad(503)
		end
		f.offline.flush()
		f.drain()
		eq(f.persisted(1).entries[1].version, 1)
		f.now += 21
		f.respond = function(_, args)
			eq(args[2].version, 1)
			return {
				ok = false,
				error = {
					status = 409,
					code = "conflict",
					message = "Conflict",
					body = { item = item(nil, "teammate", 2) },
				},
			}
		end
		f.offline.flush()
		f.drain()
		eq(f.offline.conflictList()[1].mine.text, "mine")
	end)
	test("sign out pauses and retains work for the original account", function()
		local f = fixture()
		f.edit()
		f.offline.pause()
		f.offline.flush()
		f.drain()
		eq(#f.calls, 0)
		eq(f.persisted(1).entries[1].state, "paused")
		f.offline.load(1)
		f.offline.flush()
		f.drain()
		eq(#f.calls, 1)
		eq(f.offline.count(), 0)
	end)
	test("silent native storage failure is detected before a server mutation", function()
		local f = fixture()
		f.silentSaveFails = true
		f.edit()
		f.offline.flush()
		f.drain()
		eq(#f.calls, 0)
		eq(f.offline.count(), 1)
		eq(f.offline.attentionList()[1].fields.text, "mine")
	end)
	test("separate windows cannot overwrite each other's queued drafts", function()
		local shared = {}
		local a, b = fixture(shared), fixture(shared)
		a.edit({ text = "window a" })
		b.edit({ text = "window b" })
		a.edit({ notes = "later a" })
		eq(a.persisted(1).entries[1].fields.text, "window a")
		eq(b.persisted(1).entries[1].fields.text, "window b")
		local recovered = fixture(shared)
		eq(recovered.offline.count(), 2)
		recovered.offline.flush()
		recovered.drain()
		eq(#recovered.calls, 0)
	end)
	test("completed recovered drafts do not reappear from an untouched old journal", function()
		local a = fixture()
		a.edit()
		local b = fixture(a.storage)
		b.offline.retry(b.offline.attentionList()[1])
		b.drain()
		eq(#b.calls, 1)
		local c = fixture(a.storage)
		eq(c.offline.count(), 0)
		eq(a.persisted(1).entries[1].fields.text, "mine")
	end)
	test("interrupted recovery retains one latest copy and acknowledges all ancestors", function()
		local a = fixture()
		a.edit()
		local b = fixture(a.storage)
		b.respond = function()
			return bad(500)
		end
		b.offline.retry(b.offline.attentionList()[1])
		b.drain()
		local c = fixture(a.storage)
		eq(c.offline.count(), 1)
		c.offline.retry(c.offline.attentionList()[1])
		c.drain()
		eq(#c.calls, 1)
		local d = fixture(a.storage)
		eq(d.offline.count(), 0)
	end)
	test("failed recovery receipt retains acknowledged progress without resending it", function()
		local a = fixture()
		a.edit()
		local b = fixture(a.storage)
		b.failReceipt = true
		b.offline.retry(b.offline.attentionList()[1])
		b.drain()
		eq(#b.calls, 1)
		eq(b.offline.count(), 1)
		local c = fixture(a.storage)
		eq(c.offline.count(), 1)
		c.offline.retry(c.offline.attentionList()[1])
		c.drain()
		eq(#c.calls, 0)
		eq(fixture(a.storage).offline.count(), 0)
	end)
	test("a failed save is visible before any reconnect or flush", function()
		local f = fixture()
		f.silentSaveFails = true
		f.edit()
		eq(f.offline.attentionList()[1].fields.text, "mine")
		eq(f.state.offline.storageWarning, true)
		eq(f.state.offline.attention, 1)
	end)
	test("acknowledged abandoned journals can be reclaimed over many restarts", function()
		local f = fixture()
		for n = 1, 40 do
			f.edit({ text = "draft " .. tostring(n) })
			local nextWindow = fixture(f.storage)
			eq(nextWindow.offline.count(), 1)
			nextWindow.offline.retry(nextWindow.offline.attentionList()[1])
			nextWindow.drain()
			eq(nextWindow.offline.count(), 0)
			f = nextWindow
		end
		eq(fixture(f.storage).offline.count(), 0)
	end)
	test("later journal discovery tolerates transient nil and preserves an open review reference", function()
		local shared = {}
		local a, b = fixture(shared), fixture(shared)
		a.edit()
		b.offline.refreshRecovery()
		local opened = b.offline.attentionList()[1]
		eq(b.offline.count(), 1)
		b.readNil = true
		b.offline.refreshRecovery()
		eq(b.offline.attentionList()[1], opened)
		b.readNil = false
		b.offline.refreshRecovery()
		eq(b.offline.attentionList()[1], opened)
		b.offline.retry(opened)
		b.drain()
		eq(b.offline.count(), 0)
	end)
	test("another window completing its own journal removes its obsolete recovery offer", function()
		local a = fixture()
		a.edit()
		local b = fixture(a.storage)
		eq(b.offline.count(), 1)
		a.offline.flush()
		a.drain()
		b.offline.refreshRecovery()
		eq(b.offline.count(), 0)
		eq(#b.calls, 0)
	end)
	return { passed = #passed, cases = passed }
end
