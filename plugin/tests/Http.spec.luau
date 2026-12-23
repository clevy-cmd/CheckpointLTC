-- loadHttp evaluates the unmodified module with these fake dependencies. The
-- same cases also run against the pre-fix source; no real HTTP or waits occur.
return function(loadHttp)
	local cases, fixture = {}, nil
	local function equal(actual, expected, message)
		assert(
			actual == expected,
			(message or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual)
		)
	end
	local function makeFixture()
		local f = {
			now = 0,
			jobs = {},
			calls = {},
			results = {},
			popups = 0,
			allowed = false,
			active = 0,
			peak = 0,
			reached = {},
		}
		fixture = f
		local tasks = {}
		local sequence = 0
		local function resume(thread, ...)
			local ok, problem = coroutine.resume(thread, ...)
			assert(ok, tostring(problem))
		end
		local function schedule(at, thread)
			sequence += 1
			local job = { at = at, thread = thread, sequence = sequence }
			table.insert(f.jobs, job)
			return thread
		end
		function tasks.spawn(work, ...)
			local thread = if type(work) == "thread" then work else coroutine.create(work)
			resume(thread, ...)
			return thread
		end
		function tasks.delay(seconds, work)
			return schedule(f.now + seconds, coroutine.create(work))
		end
		function tasks.wait(seconds)
			local duration = math.max(seconds or 0.01, 0.000001)
			schedule(f.now + duration, coroutine.running())
			coroutine.yield()
			return duration
		end
		function tasks.cancel(thread)
			for _, job in f.jobs do
				if job.thread == thread then
					job.cancelled = true
				end
			end
		end
		function f.advance(untilTime)
			local steps = 0
			while true do
				table.sort(f.jobs, function(a, b)
					return if a.at == b.at then a.sequence < b.sequence else a.at < b.at
				end)
				local job = f.jobs[1]
				if not job or job.at > untilTime + 1e-8 then
					break
				end
				table.remove(f.jobs, 1)
				if not job.cancelled then
					steps += 1
					assert(steps < 100000, "Fake scheduler did not settle")
					f.now = job.at
					resume(job.thread)
				end
			end
			f.now = untilTime
		end
		function f.success(status)
			return { Success = (status or 200) < 400, StatusCode = status or 200, Body = "{}" }
		end
		local service = {}
		function service:RequestAsync(options)
			local call = { at = f.now, options = options, thread = coroutine.running() }
			table.insert(f.calls, call)
			if not f.allowed then
				f.popups += 1
			end
			f.active += 1
			f.peak = math.max(f.peak, f.active)
			local ok, result = pcall(function()
				if f.respond then
					return f.respond(#f.calls, call)
				end
				return f.success()
			end)
			f.active -= 1
			if not ok then
				error(result, 0)
			end
			return result
		end
		function service:JSONDecode()
			return {}
		end
		function service:JSONEncode()
			return "{}"
		end
		f.tasks = tasks
		f.http = loadHttp({
			HttpService = service,
			task = tasks,
			clock = function()
				return f.now
			end,
		})
		f.http.reached:connect(function(value)
			table.insert(f.reached, value)
		end)
		function f.request(method, options)
			local id = #f.results + 1
			local result = { finished = false }
			table.insert(f.results, result)
			tasks.spawn(function()
				result.value = f.http.request(method or "GET", "/fixture/" .. id, {}, nil, options)
				result.finished, result.at = true, f.now
			end)
			return result
		end
		function f.burst(count)
			for index = 1, count or 9 do
				f.request(if index == 9 then "POST" else "GET")
			end
		end
		function f.refresh()
			if f.http.retryConnection then
				f.http.retryConnection()
			end
		end
		function f.measure()
			f.measured = { popups = f.popups, requests = #f.calls, at = f.now }
		end
		return f
	end
	local function test(name, work)
		fixture = nil
		local ok, problem = pcall(work)
		table.insert(cases, {
			name = name,
			passed = ok,
			message = if ok then nil else tostring(problem),
			popups = if fixture then (fixture.measured or fixture).popups else 0,
			requests = if fixture then (if fixture.measured then fixture.measured.requests else #fixture.calls) else 0,
			at = if fixture then (if fixture.measured then fixture.measured.at else fixture.now) else 0,
		})
	end

	test("slow Allow releases concurrent startup without charging queue time", function()
		local f = makeFixture()
		f.respond = function(index)
			if not f.allowed then
				f.tasks.wait(math.max(0, 45 - f.now))
				f.allowed = true
			end
			if index ~= 1 then
				f.tasks.wait(11)
			end
			return f.success()
		end
		f.burst()
		f.advance(59)
		f.measure()
		equal(f.popups, 1, "permission popups")
		equal(#f.calls, 9, "startup requests")
		for _, result in f.results do
			assert(result.finished and result.value.ok, "Queue time used a request's own timeout")
		end
		assert(f.peak > 1, "Startup remained serialized after Allow")
	end)
	test("ignored popup holds its native lock through timeout and repeated Refresh", function()
		local f = makeFixture()
		f.respond = function()
			if not f.allowed then
				coroutine.yield()
			end
			return f.success()
		end
		f.burst()
		f.advance(61)
		f.measure()
		for _, result in f.results do
			assert(result.finished and not result.value.ok, "A caller waited beyond 60 seconds")
			assert(result.at >= 60 and result.at < 60.01, "Initial permission wait did not last 60 seconds")
			assert(
				string.find(result.value.error.message, "Allow") and string.find(result.value.error.message, "Refresh"),
				"Missing permission guidance"
			)
		end
		for _, at in { 80, 140, 220, 359, 400 } do
			f.advance(at)
			f.refresh()
			f.request()
		end
		equal(f.popups, 1, "pending native request must keep one popup")
		equal(f.active, 1)
		f.allowed = true
		f.tasks.spawn(f.calls[1].thread)
		f.advance(401)
		assert(f.reached[#f.reached] == true, "Late Allow failed to reconnect")
		assert(f.request().value.ok, "Late Allow did not open the gate")
	end)
	for _, reason in { "User denied permission", "Http request was cancelled", "The web access dialog was closed" } do
		test("denied or closed pauses automatic requests: " .. reason, function()
			local f = makeFixture()
			f.respond = function()
				f.tasks.wait(1)
				error(reason, 0)
			end
			f.burst()
			for at = 20, 300, 20 do
				f.advance(at)
				f.request("POST")
			end
			f.measure()
			equal(f.popups, 1, "automatic requests during five minute pause")
			for _, result in f.results do
				assert(result.finished and result.value.error.code == "http_blocked", "Permission result lost")
			end
			f.advance(302)
			f.allowed, f.respond = true, nil
			assert(f.request("POST").value.ok, "Five minute pause never expired")
		end)
	end
	test("fast failures use 5, 20, 40, 60 second gaps and fail queued calls promptly", function()
		local f = makeFixture()
		f.respond = function()
			error("Connection reset", 0)
		end
		f.burst()
		f.advance(6)
		f.measure()
		equal(#f.calls, 2, "second native attempt")
		for _, result in f.results do
			assert(result.finished and result.at < 6, "Offline notice waited for a third failure")
		end
		f.advance(25.1)
		f.request()
		f.advance(65.2)
		f.request()
		f.advance(125.3)
		f.request()
		equal(#f.calls, 5)
		local expected = { 0, 5, 25.1, 65.2, 125.3 }
		for index, call in f.calls do
			assert(math.abs(call.at - expected[index]) < 0.06, "Fast failure backoff changed")
		end
	end)
	test("starting offline reconnects automatically and then restores concurrency", function()
		local f = makeFixture()
		f.allowed = true
		f.respond = function()
			error("DNS resolution failed", 0)
		end
		f.burst()
		f.advance(6)
		f.measure()
		equal(#f.calls, 2)
		f.advance(26)
		f.respond = function()
			f.tasks.wait(1)
			return f.success()
		end
		local probe = f.request()
		f.advance(27.1)
		assert(probe.finished and probe.value.ok, "Reconnect probe failed")
		f.burst()
		f.advance(29)
		for index = 11, 19 do
			assert(f.results[index].finished and f.results[index].value.ok, "Reconnect failed")
		end
		assert(f.peak > 1, "Reconnect kept serializing normal traffic")
		equal(f.popups, 0)
	end)
	test("Refresh clears fast failure delay without waiting for the next probe", function()
		local f = makeFixture()
		f.respond = function()
			error("Connection reset", 0)
		end
		f.request()
		f.advance(1)
		f.refresh()
		f.respond = function()
			f.allowed = true
			return f.success()
		end
		assert(f.request().value.ok, "Refresh did not clear the delay")
		equal(#f.calls, 2)
		equal(f.calls[2].at, 1)
	end)
	test("Refresh clears denied delay", function()
		local f = makeFixture()
		f.respond = function()
			error("Permission denied", 0)
		end
		f.request()
		f.advance(1)
		f.refresh()
		f.respond = function()
			f.allowed = true
			return f.success()
		end
		assert(f.request().value.ok, "Refresh left permission delay in place")
		equal(f.calls[#f.calls].at, 1)
	end)
	test("normal startup with saved Allow has no popups", function()
		local f = makeFixture()
		f.allowed = true
		f.respond = function()
			f.tasks.wait(0.1)
			return f.success()
		end
		f.burst()
		f.advance(1)
		equal(f.popups, 0)
		equal(#f.calls, 9)
		for _, result in f.results do
			assert(result.finished and result.value.ok, "Startup request failed")
		end
		assert(f.peak > 1, "Normal startup did not resume concurrency")
	end)
	test("post-Allow timeouts and idempotent retries stay unchanged", function()
		local f = makeFixture()
		f.allowed = true
		assert(f.request().value.ok, "Expected successful request")
		f.respond = function()
			f.tasks.wait(100)
			return f.success()
		end
		local result = f.request()
		f.advance(38)
		assert(result.finished and result.value.error.code == "timeout", "Expected normal timeout")
		equal(#f.calls, 4)
		assert(math.abs(result.at - 37.8) < 0.001, "Normal 12 second retries changed")
	end)
	test("a late abandoned denial cannot reclose working access", function()
		local f = makeFixture()
		f.allowed = true
		assert(f.request().value.ok, "Expected successful request")
		f.respond = function(index)
			if index == 2 then
				f.tasks.wait(30)
				error("Permission denied", 0)
			end
			return f.success()
		end
		f.request("POST")
		f.advance(13)
		assert(f.request().value.ok, "Expected successful request")
		f.advance(31)
		assert(f.request().value.ok, "Old denial closed working access")
		equal(f.reached[#f.reached], true)
	end)
	test("late failure after ignored popup cannot shorten five minute pause", function()
		local f = makeFixture()
		f.respond = function()
			f.tasks.wait(70)
			error("Connection reset", 0)
		end
		f.request("POST")
		f.advance(80)
		f.request("POST")
		f.advance(359)
		f.request("POST")
		equal(#f.calls, 1, "Ignored-popup pause shortened by late failure")
		f.advance(361)
		f.allowed, f.respond = true, nil
		assert(f.request().value.ok, "Expected successful request")
	end)
	test("HTTP errors prove permission while preserving server errors and retries", function()
		local f = makeFixture()
		f.respond = function()
			f.allowed = true
			return f.success(503)
		end
		local result = f.request()
		f.advance(2)
		assert(result.finished and result.value.error.status == 503, "Server error was changed")
		equal(#f.calls, 3)
		equal(f.reached[#f.reached], false, "Unavailable server was marked online")
		equal(f.popups, 1)
	end)
	test("late unavailable response opens permission gate but keeps offline status", function()
		local f = makeFixture()
		f.respond = function()
			f.tasks.wait(70)
			f.allowed = true
			return f.success(503)
		end
		f.request("POST")
		f.advance(71)
		equal(f.reached[#f.reached], false, "Late 503 cleared offline notice")
		f.respond = nil
		assert(f.request().value.ok, "Late HTTP response did not release permission gate")
	end)
	test("ordinary connection closure uses network backoff", function()
		local f = makeFixture()
		f.respond = function()
			error("Connection closed", 0)
		end
		f.burst()
		f.advance(6)
		equal(#f.calls, 2, "Connection closure became a five minute permission denial")
	end)
	test("queued request deadline is separate from a long first request", function()
		local f = makeFixture()
		f.respond = function()
			coroutine.yield()
		end
		local first = f.request("POST", { timeout = 120 })
		local queued = f.request("POST", { timeout = 2 })
		f.advance(61)
		assert(not first.finished, "Long first request was shortened")
		assert(
			queued.finished and queued.at >= 60 and queued.at < 60.01,
			"Queued request ignored its 60 second deadline"
		)
		assert(string.find(queued.value.error.message, "Allow"), "Queued request lost permission guidance")
		equal(f.popups, 1)
	end)
	test("a current denial after success pauses traffic until manual retry", function()
		local f = makeFixture()
		f.allowed = true
		assert(f.request().value.ok, "Initial access failed")
		f.allowed = false
		f.respond = function()
			error("Permission denied", 0)
		end
		f.request("POST")
		f.advance(20)
		f.request("POST")
		equal(#f.calls, 2, "Current denial did not pause automatic traffic")
		f.refresh()
		f.respond = function()
			f.allowed = true
			return f.success()
		end
		assert(f.request().value.ok, "Manual retry failed after revoked access")
	end)
	for _, method in { "GET", "PUT", "DELETE", "POST", "PATCH" } do
		test("post-Allow retry count is preserved for " .. method, function()
			local f = makeFixture()
			f.allowed = true
			assert(f.request().value.ok, "Initial access failed")
			f.respond = function()
				error("Connection reset", 0)
			end
			local result = f.request(method)
			f.advance(2)
			local attempts = if method == "POST" or method == "PATCH" then 1 else 3
			equal(#f.calls, attempts + 1, "Normal retry count changed")
			assert(result.finished and not result.value.ok, "Normal retry never completed")
		end)
	end
	return cases
end
