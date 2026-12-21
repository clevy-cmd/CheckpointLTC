return function(RequestRunner, PendingRequests, LocalJournal)
	local passed, serial = {}, 0
	local function check(value, message)
		assert(value, message or "Request runner invariant failed")
	end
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
	local function ok(data, status)
		return { ok = true, status = status or 200, data = data }
	end
	local function network()
		return { ok = false, error = { code = "network", status = 0, message = "Injected lost response" } }
	end
	local function detail()
		return ok({ list = { id = "result-list", title = "Probe" }, items = {}, revision = 1, role = "owner" })
	end
	local function fixture(storage)
		serial += 1
		local f = {
			storage = storage or {},
			state = { userId = 1 },
			epoch = 1,
			calls = {},
			received = 0,
			size = 10,
			fail = false,
		}
		local client = {
			generation = function()
				return f.epoch
			end,
			hasSession = function()
				return true
			end,
			isResultCurrent = function()
				return true
			end,
		}
		for _, name in
			{
				"operationStatus",
				"createList",
				"duplicateList",
				"importList",
				"getList",
				"startUpload",
				"getUpload",
				"uploadPart",
				"submit",
				"cancelUpload",
			}
		do
			client[name] = function(...)
				local args = { ... }
				table.insert(f.calls, { name = name, args = copy(args) })
				if f.respond then
					local result = f.respond(name, args)
					if result then
						return result
					end
				end
				if name == "operationStatus" then
					return ok({ state = "unknown" })
				end
				if name == "startUpload" then
					f.size = args[2]
					return ok({
						uploadId = "probe-upload",
						parts = math.ceil(f.size / 4),
						received = f.received,
						chunkBytes = 4,
						status = "pending",
						size = f.size,
						expired = false,
					})
				end
				if name == "getUpload" then
					return ok({
						uploadId = "probe-upload",
						parts = math.ceil(f.size / 4),
						received = f.received,
						chunkBytes = 4,
						status = if f.received == math.ceil(f.size / 4) then "complete" else "pending",
						size = f.size,
						expired = false,
					})
				end
				if name == "uploadPart" then
					f.received = args[2] + 1
					return ok({
						parts = math.ceil(f.size / 4),
						received = f.received,
						complete = f.received == math.ceil(f.size / 4),
					})
				end
				if name == "submit" then
					return ok({ sent = true, submissionId = "probe-submission", nextAllowedAt = 123, message = "Sent" })
				end
				if name == "cancelUpload" then
					error("A recoverable upload must not be cancelled")
				end
				return detail()
			end
		end
		f.pending = PendingRequests.new({}, {
			Client = client,
			LocalJournal = LocalJournal,
			journalOptions = { owner = "runner-" .. serial, firstSlot = 1 },
			Store = {
				get = function()
					return f.state
				end,
			},
			Auth = {
				getSetting = function(key)
					return copy(f.storage[key])
				end,
				setSetting = function(key, value)
					if f.fail then
						return false
					end
					f.storage[key] = copy(value)
					return true
				end,
			},
		})
		f.pending.load()
		f.runner = RequestRunner.new(f.pending, { Client = client, LocalJournal = LocalJournal })
		function f.count(name)
			local count = 0
			for _, call in f.calls do
				if call.name == name then
					count += 1
				end
			end
			return count
		end
		return f
	end
	local function test(name, work)
		work()
		table.insert(passed, name)
	end
	local attachment = { name = "probe.txt", size = 10, contents = "0123456789" }
	test("committed create recovery reads its resource instead of creating another", function()
		local first = fixture()
		local entry = first.runner.create("Probe")
		first.respond = function(name)
			if name == "createList" then
				return network()
			end
		end
		check(not first.runner.run(entry).ok)
		local restarted = fixture(first.storage)
		restarted.respond = function(name)
			if name == "operationStatus" then
				return ok({ state = "complete", kind = "createList", listId = "result-list" })
			end
		end
		check(restarted.runner.run(restarted.pending.list()[1]).ok)
		check(restarted.count("createList") == 0 and restarted.count("getList") == 1)
		check(#fixture(first.storage).pending.list() == 0)
	end)
	test("unknown create retry keeps its original operation identity", function()
		local f = fixture()
		local entry = f.runner.create("Probe")
		local attempts = 0
		f.respond = function(name, args)
			if name == "createList" then
				attempts += 1
				check(args[3] == entry.id)
				if attempts == 1 then
					return network()
				end
			end
		end
		check(not f.runner.run(entry).ok)
		check(f.runner.run(f.pending.list()[1]).ok)
		check(attempts == 2 and f.count("operationStatus") == 1)
	end)
	test("pending report delivery is checked without posting it again", function()
		local f = fixture()
		local entry = f.runner.submission("bug", { title = "Probe", body = "Details" })
		f.respond = function(name)
			if name == "submit" then
				return ok({
					sent = false,
					pending = true,
					submissionId = "probe-submission",
					message = "Awaiting confirmation",
				}, 202)
			end
			if name == "operationStatus" then
				return ok({ state = "pending", kind = "submitSupport", submissionId = "probe-submission" })
			end
		end
		check(f.runner.run(entry).data.pending)
		check(f.runner.run(f.pending.list()[1]).data.pending)
		check(f.count("submit") == 1 and #f.pending.list() == 1)
	end)
	test("import recovery does not persist file contents and verifies the original repicked file", function()
		local first = fixture()
		local contents = "unique original import payload"
		local entry = first.runner.import("json", contents)
		check(entry.input.content == nil and entry.input.contentBytes == #contents)
		first.respond = function(name)
			if name == "importList" then
				return network()
			end
		end
		check(not first.runner.run(entry).ok)
		local restarted = fixture(first.storage)
		local saved = restarted.pending.list()[1]
		local needsFile = restarted.runner.run(saved)
		check(not needsFile.ok and needsFile.error.code == "needs_file")
		check(restarted.count("importList") == 0)
		check(not restarted.runner.supplyFile(saved, { contents = "different" }))
		check(restarted.runner.supplyFile(saved, { contents = contents }))
		check(restarted.runner.run(restarted.pending.list()[1]).ok)
		check(restarted.count("importList") == 1)
	end)
	test("lost part acknowledgements recover progress without resending or cancelling", function()
		local f = fixture()
		local entry = f.runner.submission("bug", { title = "Probe", body = "Details" }, attachment)
		f.respond = function(name, args)
			if name == "uploadPart" and args[2] == 0 then
				f.received = 1
				return network()
			end
		end
		check(f.runner.run(entry).ok)
		check(f.count("startUpload") == 1 and f.count("uploadPart") == 3 and f.count("getUpload") == 1)
		check(f.count("cancelUpload") == 0 and f.count("submit") == 1)
	end)
	test("completed upload survives restart and can submit without reading the file again", function()
		local first = fixture()
		local entry = first.runner.submission("bug", { title = "Probe", body = "Details" }, attachment)
		first.respond = function(name)
			if name == "submit" then
				return network()
			end
		end
		check(not first.runner.run(entry).ok)
		local restarted = fixture(first.storage)
		restarted.received = 3
		check(restarted.runner.run(restarted.pending.list()[1]).ok)
		check(
			restarted.count("startUpload") == 0
				and restarted.count("uploadPart") == 0
				and restarted.count("submit") == 1
		)
	end)
	test("incomplete upload recovery asks for the same file and resumes its existing ID", function()
		local first = fixture()
		local entry = first.runner.submission("bug", { title = "Probe", body = "Details" }, attachment)
		first.respond = function(name)
			if name == "uploadPart" then
				return network()
			end
		end
		check(not first.runner.run(entry).ok)
		local restarted = fixture(first.storage)
		local recovered = restarted.pending.list()[1]
		local result = restarted.runner.run(recovered)
		check(not result.ok and result.error.code == "needs_file")
		check(restarted.runner.supplyFile(recovered, attachment))
		check(restarted.runner.run(restarted.pending.list()[1]).ok)
		check(restarted.count("startUpload") == 0 and restarted.count("uploadPart") == 3)
	end)
	test("an account change during upload stops all later requests", function()
		local f = fixture()
		local entry = f.runner.submission("bug", { title = "Probe", body = "Details" }, attachment)
		f.respond = function(name)
			if name == "startUpload" then
				f.epoch += 1
				f.state.userId = 2
				f.pending.load()
			end
		end
		local result = f.runner.run(entry)
		check(not result.ok and result.error.code == "context_changed")
		check(f.count("uploadPart") == 0 and f.count("submit") == 0)
	end)
	test("a removed result never starts a replacement request", function()
		local f = fixture()
		local entry = f.runner.create("Probe")
		f.respond = function(name)
			if name == "createList" then
				return network()
			end
		end
		f.runner.run(entry)
		f.respond = function(name)
			if name == "operationStatus" then
				return ok({ state = "unavailable", kind = "createList" })
			end
		end
		local result = f.runner.run(f.pending.list()[1])
		check(not result.ok and result.error.code == "request_unavailable")
		check(f.count("createList") == 1)
	end)
	return { passed = #passed, cases = passed }
end
