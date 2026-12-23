-- Portable isolated runner for the existing fixture-driven plugin specs.
-- Usage: lune run plugin/tests/runExisting.luau [repo] [suite] [upgradeBaseline]
-- Upgrade reads its previous modules from Git (HEAD by default). No network or
-- installed plugin is used. Native Studio permission dialogs still need Studio.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")
local task = require("@lune/task")
local roblox = require("@lune/roblox")
local process = require("@lune/process")
local repo = process.args[1] or "."
local serial = 0
local function each(list)
	local index = 0
	return function()
		index += 1
		return list[index]
	end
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
local function result(data, epoch)
	return { ok = true, status = 200, data = data or {}, requestEpoch = epoch }
end
local function failure(message, code, status, epoch)
	return {
		ok = false,
		error = { message = message, code = code or "network", status = status or 0 },
		requestEpoch = epoch,
	}
end
-- Lune serde JSON decode changes 1.6666666666666665 by one ULP. Parse numeric
-- tokens with Luau's tonumber so the fake HttpService preserves native doubles.
local function decodeJson(text)
	if not string.find(text, "[,%[:]%s*%-?%d+[%.eE]") and not string.find(text, "^%s*%-?%d+[%.eE]") then
		return serde.decode("json", text)
	end
	local at = 1
	local parse
	local function skip()
		while string.match(string.sub(text, at, at), "%s") do
			at += 1
		end
	end
	local function quoted()
		local first = at
		at += 1
		while at <= #text do
			local c = string.sub(text, at, at)
			if c == "\\" then
				at += 2
			elseif c == '"' then
				at += 1
				return serde.decode("json", string.sub(text, first, at - 1))
			else
				at += 1
			end
		end
		error("Unterminated JSON string")
	end
	parse = function()
		skip()
		local c = string.sub(text, at, at)
		if c == '"' then
			return quoted()
		end
		if c == "{" or c == "[" then
			local object = c == "{"
			local close = if object then "}" else "]"
			local out, index = {}, 1
			at += 1
			skip()
			while string.sub(text, at, at) ~= close do
				local key = index
				if object then
					assert(string.sub(text, at, at) == '"', "Expected JSON object key")
					key = quoted()
					skip()
					assert(string.sub(text, at, at) == ":", "Expected JSON colon")
					at += 1
				end
				out[key] = parse()
				index += 1
				skip()
				if string.sub(text, at, at) == close then
					break
				end
				assert(string.sub(text, at, at) == ",", "Expected JSON comma")
				at += 1
				skip()
			end
			at += 1
			return out
		end
		for token, value in { ["true"] = true, ["false"] = false } do
			if string.sub(text, at, at + #token - 1) == token then
				at += #token
				return value
			end
		end
		if string.sub(text, at, at + 3) == "null" then
			at += 4
			return nil
		end
		local number = string.match(string.sub(text, at), "^%-?%d+%.?%d*[eE]?[%+%-]?%d*")
		assert(number and tonumber(number), "Invalid JSON number")
		at += #number
		return tonumber(number)
	end
	local value = parse()
	skip()
	assert(at > #text, "Trailing JSON input")
	return value
end
local function context(overrides, storage, revision)
	local ctx = { overrides = overrides or {}, cache = {}, storage = storage or {} }
	local nodes = {}
	local function node(path)
		path = string.gsub(path, "^/", "")
		if nodes[path] then
			return nodes[path]
		end
		local n = { path = path }
		nodes[path] = n
		local parentPath = string.match(path, "^(.*)/[^/]+$")
		if path ~= "" then
			n.Parent = node(parentPath or "")
		end
		setmetatable(n, {
			__index = function(value, key)
				local path = value.path
				if key == "Parent" then
					return nil
				end
				if key == "FindFirstChild" then
					return function(current, name)
						local keyPath = string.gsub(current.path .. "/" .. name, "^/", "")
						return ctx.overrides[keyPath] and node(keyPath) or nil
					end
				end
				if key == "GetAttribute" then
					return function()
						return nil
					end
				end
				if key == "IsA" then
					return function()
						return true
					end
				end
				return node(path .. "/" .. key)
			end,
		})
		return n
	end
	local http = {}
	function http:GenerateGUID()
		serial += 1
		return string.format("00000000-0000-0000-0000-%012d", serial)
	end
	function http:JSONEncode(value)
		return serde.encode("json", value)
	end
	function http:JSONDecode(value)
		return decodeJson(value)
	end
	function http:UrlEncode(value)
		return (string.gsub(value, "[^%w%-_%.~]", function(c)
			return string.format("%%%02X", string.byte(c))
		end))
	end
	function http:RequestAsync()
		error("Unexpected real transport in isolated existing spec")
	end
	local encoding = {}
	function encoding:ComputeBufferHash(value)
		local hash = serde.hash("sha256", buffer.tostring(value))
		local decoded = string.gsub(hash, "%x%x", function(v)
			return string.char(tonumber(v, 16))
		end)
		return buffer.fromstring(decoded)
	end
	function encoding:Base64Encode(value)
		return buffer.fromstring(ctx.load("Core/Base64").encode(buffer.tostring(value)))
	end
	local services = {
		HttpService = http,
		EncodingService = encoding,
		RunService = {
			IsRunning = function()
				return false
			end,
		},
		StudioService = {
			GetUserId = function()
				return 7
			end,
		},
		Selection = {},
		ServerScriptService = {},
		ChangeHistoryService = {},
		ScriptEditorService = {},
		CollectionService = {},
	}
	local game = { Name = "Fixture place", PlaceId = 0 }
	function game:GetService(name)
		assert(services[name], "Unexpected service " .. name)
		return services[name]
	end
	local dateTag = {}
	local dateTime = {
		now = function()
			return setmetatable({ UnixTimestampMillis = os.time() * 1000 }, dateTag)
		end,
	}
	function ctx.load(path)
		if ctx.overrides[path] ~= nil then
			return ctx.overrides[path]
		end
		if ctx.cache[path] ~= nil then
			return ctx.cache[path]
		end
		local source
		if revision then
			local fetched = process.exec("git", { "-C", repo, "show", revision .. ":plugin/src/" .. path .. ".luau" })
			assert(fetched.ok, "Could not load upgrade baseline: " .. fetched.stderr)
			source = fetched.stdout
		else
			source = fs.readFile(repo .. "/plugin/src/" .. path .. ".luau")
		end
		if path == "Studio/AiBridge" then
			source = string.gsub(
				source,
				"return AiBridge%s*$",
				[[
function AiBridge.acceptanceActivate(value) active = true; context = value end
function AiBridge.acceptanceStop() active = false; context = nil end
function AiBridge.acceptanceRun(...) return run(...) end
return AiBridge
]]
			)
		end
		local env = {
			script = node(path),
			task = task,
			game = game,
			Color3 = roblox.Color3,
			Enum = roblox.Enum,
			Instance = roblox.Instance,
			DateTime = dateTime,
			typeof = function(value)
				return if type(value) == "table" and getmetatable(value) == dateTag then "DateTime" else typeof(value)
			end,
			require = function(target)
				return ctx.load(target.path)
			end,
		}
		ctx.cache[path] = luau.load(source, { environment = env, injectGlobals = true, debugName = path })()
		return ctx.cache[path]
	end
	function ctx.spec(name, ...)
		local source = fs.readFile(repo .. "/plugin/tests/" .. name .. ".spec.luau")
		return luau.load(source, {
			environment = { task = task, game = game, Instance = roblox.Instance },
			injectGlobals = true,
			debugName = name .. ".spec",
		})()(...)
	end
	function ctx.initAuth()
		local auth = ctx.load("Api/Auth")
		auth.init({
			storage = ctx.storage,
			GetSetting = function(settings, key)
				return copy(settings.storage[key])
			end,
			SetSetting = function(settings, key, value)
				settings.storage[key] = copy(value)
			end,
		})
		return auth
	end
	ctx.http = http
	return ctx
end

local function fakeClient(ctx)
	local signal = ctx.load("Core/Signal")
	local client = {
		epoch = 1,
		localMode = false,
		calls = 0,
		finished = 0,
		updates = 0,
		members = 0,
		detailReads = 0,
		reached = signal.new(),
		onlineRequired = signal.new(),
		localChanged = signal.new(),
		null = "@@checkpointltc.null@@",
	}
	function client.generation()
		return client.epoch
	end
	function client.isResultCurrent(r)
		return r.requestEpoch == nil or r.requestEpoch == client.epoch
	end
	function client.hasSession()
		return not client.localMode
	end
	function client.isLocal()
		return client.localMode
	end
	function client.resolveLocalListId(id)
		return id
	end
	function client.retryConnection()
		client.retries = (client.retries or 0) + 1
	end
	function client.setLocal()
		client.localMode = true
		client.epoch += 1
	end
	function client.setSession()
		client.localMode = false
		client.epoch += 1
	end
	function client.unreachable(r)
		return not r.ok and r.error.code == "network"
	end
	function client.updateList()
		client.updates += 1
		return result()
	end
	function client.putMember()
		client.members += 1
		return result()
	end
	function client.userByName()
		local epoch = client.epoch
		client.lookupStarted = true
		while not client.releaseLookup do
			task.wait()
		end
		return result({ users = { { userId = 123, name = "FixtureUser" } } }, epoch)
	end
	function client.me()
		if client.localMode then
			return result({ userId = 7, limits = {} })
		end
		local epoch = client.epoch
		client.meStarted = true
		while not client.releaseMe do
			task.wait()
		end
		return result({ userId = 1, limits = {} }, epoch)
	end
	function client.getList()
		local epoch = client.epoch
		client.detailReads += 1
		client.detailStarted = true
		if client.detailReads == 1 then
			while not client.releaseDetail do
				task.wait()
			end
		end
		return failure(
			if client.detailReads == 1 then "Old denial" else "Fresh fixture response",
			"forbidden",
			403,
			epoch
		)
	end
	function client.home()
		if client.localMode then
			return result({ mine = {}, assigned = {}, opened = {} })
		end
		local epoch = client.epoch
		client.homeStarted = true
		while not client.releaseHome do
			task.wait()
		end
		return result({ marker = "older", mine = {}, assigned = {}, opened = {} }, epoch)
	end
	function client.poll()
		return result({
			home = { marker = "newer", mine = {}, assigned = {}, opened = {} },
			notifications = { notifications = {}, unread = 0 },
		})
	end
	function client.notifications()
		local epoch = client.epoch
		client.notificationsStarted = true
		while not client.releaseNotifications do
			task.wait()
		end
		return result(
			{ unread = 1, notifications = { { id = 42, actorId = 123, kind = "item.assigned", read = false } } },
			epoch
		)
	end
	function client.readNotifications()
		return result()
	end
	function client.usersByIds()
		return result({ users = {} })
	end
	function client.clearPresence()
		return result()
	end
	function client.meta()
		return result({})
	end
	function client.preferences()
		return result({ preferences = {} })
	end
	function client.savePreferences(patch)
		return result({ preferences = patch })
	end
	return client
end

local function actionsFixture(quick, login)
	local ctx = context()
	local client = fakeClient(ctx)
	ctx.overrides["Api/Client"] = client
	local offline = { maxChanges = 200 }
	for name in each({ "pause", "flush", "rememberHome", "rememberDetail", "retryStorage", "clearCache", "retry" }) do
		offline[name] = function() end
	end
	for name in each({ "enabled", "isDown", "has", "queueFirst" }) do
		offline[name] = function()
			return false
		end
	end
	function offline.unreachable(r)
		return client.unreachable(r)
	end
	function offline.cachedHome()
		return nil
	end
	function offline.cachedDetail()
		return nil
	end
	function offline.overlay(value)
		return value
	end
	function offline.load()
		return 0
	end
	function offline.start(hooks, stop)
		offline.hooks = hooks
		stop(function() end)
	end
	ctx.overrides["State/Offline"] = offline
	local config = ctx.load("Config")
	config.quickLogin = quick == true
	local savedKeys = 0
	local auth = ctx.initAuth()
	local saveKey = auth.saveKey
	auth.saveKey = function(...)
		savedKeys += 1
		saveKey(...)
	end
	if login then
		local function request()
			local epoch = client.epoch
			client.calls += 1
			client.started = true
			while not client.release do
				task.wait()
			end
			client.finished += 1
			return result(
				if quick
					then { userId = 7, key = "fixture-key" }
					else {
						code = "code",
						url = "https://fixture.invalid/login",
						pollToken = "token",
						pollSeconds = 1,
					},
				epoch
			)
		end
		client.loginStart, client.testRegister = request, request
	end
	local actions = ctx.load("State/Actions")
	return {
		ctx = ctx,
		Actions = actions,
		Client = client,
		Store = ctx.load("State/Store"),
		Debounce = ctx.load("Core/Debounce"),
		Config = config,
		savedKeys = function()
			return savedKeys
		end,
	}
end

local suites = {}
local function run(name, callback)
	if process.args[2] and process.args[2] ~= name then
		return
	end
	local ok, r = pcall(callback)
	if ok then
		local count = r.passed or #r
		print("PASS", name, count)
		table.insert(suites, { name = name, passed = count })
	else
		warn("FAIL", name, r)
		table.insert(suites, { name = name, error = tostring(r) })
	end
end

for name in each({ "TextChunks", "Deletions", "Reconciliation", "LocalJournal", "Preferences", "Offline" }) do
	run(name, function()
		local ctx = context()
		return ctx.spec(name, ctx.load((if name == "TextChunks" then "Core/" else "State/") .. name))
	end)
end
for name in each({ "LocalWorkspace", "LocalClient", "Consolidation" }) do
	run(name, function()
		local ctx = context()
		local localWorkspace, journal, reconcile =
			ctx.load("State/LocalWorkspace"), ctx.load("State/LocalJournal"), ctx.load("State/Reconciliation")
		if name == "LocalWorkspace" then
			return ctx.spec(name, localWorkspace, journal, reconcile)
		end

		return ctx.spec(
			name,
			ctx.load((if name == "LocalClient" then "Api/" else "State/") .. name),
			localWorkspace,
			journal,
			reconcile
		)
	end)
end
for name in each({ "PendingRequests", "RequestRunner" }) do
	run(name, function()
		local ctx = context()
		local pending, journal = ctx.load("State/PendingRequests"), ctx.load("State/LocalJournal")
		if name == "PendingRequests" then
			return ctx.spec(name, pending, journal)
		end
		return ctx.spec(name, ctx.load("State/RequestRunner"), pending, journal)
	end)
end
run("Client", function()
	local ctx = context()
	local http = {
		null = "@@checkpointltc.null@@",
		reached = ctx.load("Core/Signal").new(),
		unreachable = function()
			return false
		end,
		retryConnection = function() end,
	}
	function http.request(method, path, headers, payload, options)
		http.last = { method = method, path = path, headers = headers, payload = payload, options = options }
		if http.before then
			http.before()
		end
		return copy(http.next)
	end
	ctx.overrides["Api/Http"] = http
	return ctx.spec("Client", ctx.load("Api/Client"), http)
end)
run("Actions", function()
	local f = actionsFixture(false, false)
	return f.ctx.spec("Actions", f.Actions, f.Client, f.Store, f.Debounce, f.Config)
end)
run("Login", function()
	return context().spec("Login", function(quick)
		return actionsFixture(quick, true)
	end)
end)
run("AiBridge", function()
	local ctx = context()
	local client = { epoch = 1, calls = 0 }
	function client.generation()
		return client.epoch
	end
	function client.isResultCurrent(r)
		return r.requestEpoch == client.epoch
	end
	function client.addItem()
		local epoch = client.epoch
		client.calls += 1
		if client.onAdd then
			client.onAdd()
		end
		return result({}, epoch)
	end
	local store = { state = {} }
	function store.get()
		return store.state
	end
	local actions = { syncs = 0 }
	function actions.syncDetail()
		actions.syncs += 1
	end
	ctx.overrides["Api/Client"], ctx.overrides["State/Store"], ctx.overrides["State/Actions"] = client, store, actions
	return ctx.spec("AiBridge", ctx.load("Studio/AiBridge"), client, store, actions)
end)
run("ReportsModule", function()
	local ctx = context()
	return ctx.spec("ReportsModule", ctx.load("Studio/ReportsModule"))
end)
run("Upgrade", function()
	local storage = {}
	local baseline = process.args[3] or "HEAD"
	local current, previous, test =
		context(nil, storage), context(nil, storage, baseline), context({ Flavor = { isTestBuild = true } }, storage)
	local other = context(nil, storage)
	other.initAuth()
	local currentAuth, previousAuth, testAuth = current.initAuth(), previous.initAuth(), test.initAuth()
	local fixture = {
		currentConfig = current.load("Config"),
		previousConfig = previous.load("Config"),
		testConfig = test.load("Config"),
		currentAuth = currentAuth,
		previousAuth = previousAuth,
		testAuth = testAuth,
		currentOffline = current.load("State/Offline"),
		previousOffline = previous.load("State/Offline"),
		otherOffline = other.load("State/Offline"),
	}
	local function pending(ctx, userId)
		ctx.load("State/Store").set({ userId = userId })
		ctx.load("Api/Client").setSession(userId, "fixture-session")
		return ctx.load("State/PendingRequests").new({})
	end
	fixture.currentPending, fixture.previousPending = pending(current, 7), pending(previous, 7)
	fixture.otherPending = pending(other, 8)
	fixture.otherPending.load()
	return current.spec("Upgrade", function()
		return fixture
	end)
end)

local failed, passed = 0, 0
for suite in each(suites) do
	if suite.error then
		failed += 1
	else
		passed += suite.passed
	end
end
print(serde.encode("json", { suites = suites, passed = passed, failedSuites = failed }, true))
process.exit(if failed > 0 then 1 else 0)
