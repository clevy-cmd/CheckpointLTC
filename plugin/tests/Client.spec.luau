return function(Client, Http)
	local passed = {}
	Client.setSession(1, "synthetic-key-no-network")
	local function test(name, work)
		work()
		table.insert(passed, name)
	end
	local function response(data, status)
		Http.next = { ok = true, status = status or 200, data = data }
	end
	local function invalid(result)
		assert(
			not result.ok and result.error.code == "invalid_response",
			"Unreadable acknowledgement must remain uncertain"
		)
	end
	test("legacy upload acknowledgement remains supported", function()
		response({ uploadId = "probe", parts = 1, chunkBytes = 256 * 1024 })
		assert(Client.startUpload("probe.txt", 10).ok, "Legacy upload response rejected")
	end)
	test("upload dimensions cannot create unbounded loops or inconsistent slices", function()
		for _, data in
			{
				{ uploadId = "probe", parts = 0, chunkBytes = 256 * 1024 },
				{ uploadId = "probe", parts = 1e12, chunkBytes = 256 * 1024 },
				{ uploadId = "probe", parts = 1, chunkBytes = 0 },
				{ uploadId = "probe", parts = 2, chunkBytes = 256 * 1024 },
				{ uploadId = "probe", parts = 1, chunkBytes = 256 * 1024, received = 2 },
			}
		do
			response(data)
			invalid(Client.startUpload("probe.txt", 10))
		end
	end)
	test("upload status accepts only recognized lifecycle metadata", function()
		response({
			uploadId = "probe",
			parts = 1,
			chunkBytes = 256 * 1024,
			received = 1,
			size = 10,
			name = "probe.txt",
			status = "complete",
			expired = false,
		})
		assert(Client.getUpload("probe").ok, "Known upload state rejected")
		Http.next.data.received = 0
		invalid(Client.getUpload("probe"))
		Http.next.data.received, Http.next.data.parts = 1, 2
		invalid(Client.getUpload("probe"))
		Http.next.data.parts = 1
		Http.next.data.status = "unknown"
		invalid(Client.getUpload("probe"))
	end)
	test("part acknowledgement must contain bounded progress", function()
		response({ parts = 1, received = 1, complete = true })
		assert(Client.uploadPart("probe", 0, "YWJj").ok, "Valid part acknowledgement rejected")
		response({ parts = 1, received = 2, complete = true })
		invalid(Client.uploadPart("probe", 0, "YWJj"))
		response({ parts = 2, received = 1, complete = true })
		invalid(Client.uploadPart("probe", 0, "YWJj"))
	end)
	test("pending report delivery remains distinct from sent", function()
		response({ sent = false, pending = true, submissionId = "probe" }, 202)
		local result = Client.submit({ kind = "bug" }, "stable-report-operation")
		assert(result.ok and not result.data.sent and result.data.pending, "Pending delivery converted to success")
		assert(Http.last.options.operationId == "stable-report-operation", "Report operation identity lost")
		response({})
		invalid(Client.submit({ kind = "bug" }))
	end)
	test("operation recovery requires an explicit state and matching resource shape", function()
		response({ state = "unknown" })
		assert(Client.operationStatus("stable-operation").ok, "Unknown state rejected")
		response({ state = "complete", kind = "createList" })
		invalid(Client.operationStatus("stable-operation"))
		response({ state = "complete", kind = "createList", listId = "probe" })
		assert(Client.operationStatus("stable-operation").ok, "Complete resource rejected")
	end)
	test("create/import/duplicate preserve the caller's stable identity", function()
		local function detail()
			response({ list = { id = "probe", title = "Probe" }, items = {}, revision = 1, role = "owner" })
		end
		detail()
		Client.createList("Probe", nil, "stable-create")
		assert(Http.last.options.operationId == "stable-create", "Create identity lost")
		detail()
		Client.importList("json", "{}", nil, "stable-import")
		assert(Http.last.options.operationId == "stable-import", "Import identity lost")
		detail()
		Client.duplicateList("probe", "stable-copy")
		assert(Http.last.options.operationId == "stable-copy", "Duplicate identity lost")
	end)
	test("valid replies from an old session remain rejected by the generation check", function()
		response({ state = "unknown" })
		Http.before = function()
			Client.setSession(2, "other-synthetic-key")
		end
		local result = Client.operationStatus("stable-operation")
		Http.before = nil
		assert(not Client.isResultCurrent(result), "Old session response became current")
	end)
	test("public login responses also retain their original account generation", function()
		response({ code = "fixture-code", pollToken = "fixture-token" })
		Http.before = function()
			Client.setSession(3, "newer-synthetic-key")
		end
		local result = Client.loginStart(1)
		Http.before = nil
		assert(not Client.isResultCurrent(result), "Late login response was allowed to replace a newer session")
	end)
	test("incomplete or mismatched sign-in responses are rejected before opening a polling loop", function()
		response({ code = "fixture" })
		invalid(Client.loginStart(1))
		response({ status = "done", userId = 1 })
		invalid(Client.loginPoll("fixture", "fixture"))
		response({ userId = 2, key = "synthetic" })
		invalid(Client.testRegister(1))
	end)
	test("local requests and update checks cannot reach HTTP", function()
		local calls = 0
		Client.setLocal({
			request = function()
				calls += 1
				return { ok = true, status = 200, data = {} }
			end,
		})
		Http.before = function()
			error("Local mode attempted a network request")
		end
		Client.home()
		Client.me()
		Client.ai("GET", "/connections")
		local meta = Client.meta()
		assert(
			calls == 3 and not meta.ok and meta.error.code == "online_required",
			"A local request escaped its provider"
		)
		assert(not Client.hasSession(), "Local mode retained an active cloud session")
		Http.before = nil
		Client.setSession(1, "synthetic-key-no-network")
	end)
	test("late local responses cannot enter a newer cloud session", function()
		Client.setLocal({
			request = function()
				Client.setSession(2, "other-synthetic-key")
				return { ok = true, status = 200, data = {} }
			end,
		})
		assert(not Client.isResultCurrent(Client.home()), "A local response crossed into a new cloud session")
	end)
	return { passed = #passed, cases = passed }
end
