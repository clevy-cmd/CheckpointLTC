--!strict

local HttpService = game:GetService("HttpService")

local Auth = require(script.Parent.Auth)
local Config = require(script.Parent.Parent.Config)
local Http = require(script.Parent.Http)
local Signal = require(script.Parent.Parent.Core.Signal)

export type Result = Http.Result

local Client = {}

Client.null = Http.null
Client.reached = Http.reached
Client.unreachable = Http.unreachable
Client.retryConnection = Http.retryConnection

local session = { userId = 0, key = nil :: string? }
local epoch = 0
local localClient: any = nil

Client.onlineRequired = Signal.new() :: Signal.Signal<string>
Client.localChanged = Signal.new() :: Signal.Signal<any>

function Client.isLocal(): boolean
	return localClient ~= nil
end

function Client.resolveLocalListId(id: string): string
	return if localClient and localClient.resolveListId then localClient.resolveListId(id) else id
end

function Client.setLocal(provider: any)
	epoch += 1
	session.key = nil
	localClient = provider
end

function Client.setSession(userId: number, key: string?)
	epoch += 1
	session.userId = userId
	session.key = key
	localClient = nil
end

function Client.generation(): number
	return epoch
end

function Client.isResultCurrent(result: Result): boolean
	return result.requestEpoch == nil or result.requestEpoch == epoch
end

function Client.hasSession(): boolean
	return session.userId > 0 and session.key ~= nil
end

function Client.runtimeStream(runtimeId: string): any
	assert(session.key, "Sign in before connecting Studio.")
	if Config.isTestBuild and script.Parent.Parent:GetAttribute("SimulateStreamUnavailable") == true then
		error("The test build is simulating an unavailable Studio stream.")
	end
	local headers = Auth.headers(session.userId, session.key :: string)
	headers["X-Plugin-Version"] = Config.version
	if Config.buildKey then
		headers["X-Build-Key"] = Config.buildKey
	end
	local url = Config.apiBaseUrl .. "/v1/mcp/runtimes/" .. HttpService:UrlEncode(runtimeId) .. "/stream"
	url = string.gsub(string.gsub(url, "^https:", "wss:"), "^http:", "ws:")
	return HttpService:CreateWebStreamClient(Enum.WebStreamClientType.WebSocket, {
		Url = url,
		Method = "GET",
		Headers = headers,
	})
end

local function natural(value: any): boolean
	return type(value) == "number" and value >= 0 and value < math.huge and value == math.floor(value)
end

local function validItem(item: any): boolean
	return type(item) == "table"
		and type(item.id) == "string"
		and type(item.text) == "string"
		and natural(item.version)
		and item.version > 0
		and type(item.position) == "number"
		and math.abs(item.position) < math.huge
		and type(item.done) == "boolean"
end

local function validDetail(data: any): boolean
	if
		type(data) ~= "table"
		or type(data.list) ~= "table"
		or type(data.list.id) ~= "string"
		or type(data.list.title) ~= "string"
		or type(data.items) ~= "table"
		or not natural(data.revision)
		or type(data.role) ~= "string"
	then
		return false
	end
	for _, item in data.items do
		if not validItem(item) then
			return false
		end
	end
	return true
end

local function validHome(data: any): boolean
	if type(data) ~= "table" then
		return false
	end
	for _, key in { "mine", "assigned", "opened" } do
		if type(data[key]) ~= "table" then
			return false
		end
		for _, summary in data[key] do
			if type(summary) ~= "table" or type(summary.id) ~= "string" or type(summary.title) ~= "string" then
				return false
			end
		end
	end
	return true
end

local function validNotifications(data: any): boolean
	return type(data) == "table" and type(data.notifications) == "table" and natural(data.unread)
end

local function validChanges(data: any): boolean
	if type(data) ~= "table" then
		return false
	end
	if data.mode == "none" or data.mode == "delta" then
		if not natural(data.revision) or type(data.role) ~= "string" or type(data.presence) ~= "table" then
			return false
		end
		if data.mode == "delta" then
			if type(data.items) ~= "table" or type(data.removed) ~= "table" then
				return false
			end
			for _, item in data.items do
				if not validItem(item) then
					return false
				end
			end
			for _, id in data.removed do
				if type(id) ~= "string" then
					return false
				end
			end
		end
		return true
	end
	return validDetail(data)
end

local function validResponse(method: string, path: string, data: any, payload: any?): boolean
	if type(data) ~= "table" then
		return false
	end
	local route = string.match(path, "^[^?]+") or path
	if route == "/v1/local/bindings" or route == "/v1/local/step" then
		if type(data.bindings) ~= "table" then
			return false
		end
		for id, remoteId in data.bindings do
			if type(id) ~= "string" or type(remoteId) ~= "string" then
				return false
			end
		end
		if route == "/v1/local/bindings" then
			return true
		end
		return data.committed == true
			and type(data.listId) == "string"
			and type(data.deleted) == "boolean"
			and (data.deleted and data.detail == nil or not data.deleted and validDetail(data.detail))
	end
	if route == "/v1/login/start" then
		return type(data.code) == "string"
			and #data.code > 0
			and #data.code <= 32
			and type(data.url) == "string"
			and string.sub(data.url, 1, #Config.apiBaseUrl + 7) == Config.apiBaseUrl .. "/login/"
			and type(data.pollToken) == "string"
			and #data.pollToken > 0
			and #data.pollToken <= 64
			and type(data.pollSeconds) == "number"
			and data.pollSeconds >= 1
			and data.pollSeconds <= 60
	end
	if route == "/v1/login/poll" then
		return data.status == "pending"
			or data.status == "done"
				and natural(data.userId)
				and data.userId > 0
				and type(data.key) == "string"
				and #data.key > 0
	end
	if route == "/v1/register" then
		return natural(data.userId)
			and data.userId > 0
			and type(payload) == "table"
			and data.userId == payload.userId
			and type(data.key) == "string"
			and #data.key > 0
	end
	if string.match(route, "^/v1/operations/[^/]+$") then
		if data.state == "unknown" then
			return true
		end
		if type(data.kind) ~= "string" then
			return false
		end
		if data.state == "unavailable" then
			return true
		end
		if data.kind == "submitSupport" then
			return (data.state == "complete" or data.state == "pending" or data.state == "retryable")
				and type(data.submissionId) == "string"
		end
		if data.kind == "startUpload" then
			return (data.state == "complete" or data.state == "pending")
				and type(data.uploadId) == "string"
				and natural(data.received)
		end
		return data.state == "complete" and type(data.listId) == "string"
	end
	if route == "/v1/submissions" then
		return data.sent == true
				and (data.submissionId == nil or type(data.submissionId) == "string")
				and natural(data.nextAllowedAt)
			or data.sent == false and data.pending == true and type(data.submissionId) == "string"
	end
	if route == "/v1/uploads" or string.match(route, "^/v1/uploads/[^/]+$") and method == "GET" then
		local maxParts = math.ceil(Config.fallbackLimits.attachmentMaxBytes / Config.fallbackLimits.uploadChunkBytes)
		if method == "GET" then
			local states = {
				pending = true,
				complete = true,
				clean = true,
				held = true,
				rejected = true,
				evidence = true,
				sent = true,
				deleting = true,
			}
			if
				not states[data.status]
				or not natural(data.size)
				or data.size <= 0
				or data.size > Config.fallbackLimits.attachmentMaxBytes
				or type(data.name) ~= "string"
				or type(data.expired) ~= "boolean"
			then
				return false
			end
		end
		return type(data.uploadId) == "string"
			and natural(data.parts)
			and data.parts > 0
			and data.parts <= maxParts
			and natural(data.chunkBytes)
			and data.chunkBytes > 0
			and data.chunkBytes <= Config.fallbackLimits.attachmentMaxBytes
			and (data.received == nil and method == "POST" or natural(data.received) and data.received <= data.parts)
			and (method ~= "GET" or data.parts == math.ceil(data.size / data.chunkBytes))
			and (method ~= "GET" or data.status ~= "complete" or data.received == data.parts)
			and (
				method ~= "POST"
				or type(payload) == "table"
					and natural(payload.size)
					and data.parts == math.ceil(payload.size / data.chunkBytes)
			)
	end
	if string.match(route, "^/v1/uploads/[^/]+/parts/%d+$") then
		return natural(data.parts)
			and data.parts > 0
			and data.parts <= math.ceil(
				Config.fallbackLimits.attachmentMaxBytes / Config.fallbackLimits.uploadChunkBytes
			)
			and natural(data.received)
			and data.received <= data.parts
			and type(data.complete) == "boolean"
			and data.complete == (data.received == data.parts)
	end
	if route == "/v1/poll" then
		local changes = data.changes
		return validHome(data.home)
			and validNotifications(data.notifications)
			and (
				changes == nil
				or type(changes) == "table" and (type(changes.error) == "table" or validChanges(changes))
			)
	end
	if route == "/v1/notifications" and method == "GET" then
		return validNotifications(data)
	end
	if string.match(route, "^/v1/lists/[^/]+/changes$") then
		return validChanges(data)
	end
	if string.match(route, "^/v1/items/[^/]+$") and method == "DELETE" then
		return data.deleted == true
			and natural(data.restorableUntil)
			and (data.revision == nil or natural(data.revision))
	end
	if route == "/v1/lists/templates" then
		return type(data.templates) == "table"
	end
	if route == "/v1/preferences" then
		return type(data.preferences) == "table"
	end
	if route == "/v1/me" then
		return type(data.limits) == "table" and type(data.userId) == "number"
	end
	if route == "/v1/lists" and method == "GET" then
		return validHome(data)
	end
	if
		route == "/v1/lists"
		or route == "/v1/lists/import"
		or string.match(route, "^/v1/lists/[^/]+$") and (method == "GET" or method == "PATCH")
		or string.match(route, "^/v1/lists/[^/]+/undo$")
		or string.match(route, "^/v1/lists/[^/]+/duplicate$")
		or string.match(route, "^/v1/lists/[^/]+/code$")
		or string.match(route, "^/v1/items/[^/]+/split$")
		or route == "/v1/lists/open"
	then
		return validDetail(data)
	end
	if
		(string.match(route, "^/v1/items/[^/]+$") and (method == "GET" or method == "PATCH"))
		or string.match(route, "^/v1/lists/[^/]+/items$") and method == "POST"
		or string.match(route, "^/v1/items/[^/]+/move$")
		or string.match(route, "^/v1/items/[^/]+/restore$")
	then
		return validItem(data.item)
	end
	if route == "/v1/search" or route == "/v1/tasks/mine" then
		if type(data.items) ~= "table" then
			return false
		end
		for _, item in data.items do
			if not validItem(item) then
				return false
			end
		end
	end
	if route == "/v1/mcp/runtimes" and method == "POST" then
		return type(data.studioSessionId) == "string"
	end
	if string.match(route, "^/v1/mcp/runtimes/[^/]+/poll$") then
		if type(data.paused) ~= "boolean" then
			return false
		end
		local command = data.command
		return command == nil
			or type(command) == "table"
				and type(command.commandId) == "string"
				and type(command.tool) == "string"
				and type(command.arguments) == "table"
				and type(command.placeId) == "number"
				and type(command.scopes) == "table"
	end
	return true
end

local function authed(method: string, path: string, payload: any?, options: Http.Options?): Result
	if localClient then
		local provider, started = localClient, epoch
		local result = provider.request(method, path, payload)
		result.requestEpoch = started
		if started == epoch and provider.status then
			Client.localChanged:fire(provider.status())
		end
		if started == epoch and not result.ok and result.error.code == "online_required" then
			Client.onlineRequired:fire(result.error.message)
		end
		return result
	end
	local key = session.key
	if not key then
		return { ok = false, error = { code = "unauthorized", message = "Not signed in yet.", status = 401 } }
	end
	local started = epoch
	local result = Http.request(method, path, Auth.headers(session.userId, key), payload, options)
	if result.ok and not validResponse(method, path, result.data, payload) then
		result = {
			ok = false,
			error = {
				code = "invalid_response",
				message = "The server returned an incomplete result. Your pending work is kept; check its status before retrying.",
				status = result.status,
			},
		}
	end
	result.requestEpoch = started
	return result
end

local function open(method: string, path: string, payload: any?): Result
	local started = epoch
	local result = Http.request(method, path, {}, payload)
	if result.ok and not validResponse(method, path, result.data, payload) then
		result = {
			ok = false,
			error = {
				code = "invalid_response",
				message = "The server returned an incomplete sign-in result. Start sign-in again when the connection is working.",
				status = result.status,
			},
		}
	end
	result.requestEpoch = started
	return result
end

local function seg(value: string | number): string
	return HttpService:UrlEncode(tostring(value))
end

local function list(listId: string): string
	return "/v1/lists/" .. seg(listId)
end

function Client.ai(method: string, path: string, fields: any?): Result
	return authed(method, "/v1/mcp" .. path, fields, { attempts = 1 })
end

function Client.meta(): Result
	if Client.isLocal() or Config.localWorkspaces and not Client.hasSession() then
		return {
			ok = false,
			error = { code = "online_required", message = "Log in with Roblox to check for updates.", status = 0 },
		}
	end
	return open("GET", "/v1/meta")
end

function Client.localBindings(ids: { string }): Result
	return authed("POST", "/v1/local/bindings", { ids = ids })
end

function Client.consolidate(fields: any, operationId: string): Result
	return authed("POST", "/v1/local/step", fields, { operationId = operationId, attempts = 1 })
end
function Client.loginStart(userId: number): Result
	return open("POST", "/v1/login/start", { userId = userId })
end
function Client.loginPoll(code: string, pollToken: string): Result
	return open("POST", "/v1/login/poll", { code = code, pollToken = pollToken, label = Auth.deviceLabel() })
end
function Client.testRegister(userId: number): Result
	return open("POST", "/v1/register", { userId = userId, label = Auth.deviceLabel() })
end

function Client.me(): Result
	return authed("GET", "/v1/me")
end
function Client.preferences(): Result
	return authed("GET", "/v1/preferences")
end
function Client.savePreferences(patch: { [string]: any }): Result
	return authed("PATCH", "/v1/preferences", patch)
end
function Client.sessions(): Result
	return authed("GET", "/v1/sessions")
end
function Client.signOutHere(): Result
	return authed("DELETE", "/v1/session")
end
function Client.signOutDevice(sessionId: string): Result
	return authed("DELETE", "/v1/sessions/" .. seg(sessionId))
end
function Client.usersByIds(ids: { number }): Result
	local parts = {}
	for _, id in ids do
		table.insert(parts, tostring(id))
	end
	return authed("GET", "/v1/users?ids=" .. table.concat(parts, ","))
end
function Client.userByName(username: string): Result
	return authed("GET", "/v1/users?username=" .. seg(username))
end
function Client.notifications(): Result
	return authed("GET", "/v1/notifications")
end
function Client.readNotifications(upTo: number?, ids: { number }?): Result
	return authed("POST", "/v1/notifications/read", { upTo = upTo, ids = ids })
end
function Client.deleteNotifications(ids: { number }): Result
	return authed("POST", "/v1/notifications/delete", { ids = ids })
end
function Client.myTasks(): Result
	return authed("GET", "/v1/tasks/mine")
end
function Client.search(query: string, filters: { [string]: string }?): Result
	local params = { "q=" .. seg(query) }
	for key, value in filters or {} do
		table.insert(params, key .. "=" .. seg(value))
	end
	return authed("GET", "/v1/search?" .. table.concat(params, "&"))
end
function Client.trash(): Result
	return authed("GET", "/v1/trash")
end
function Client.restoreTrash(items: { string }, lists: { string }, notifications: { number }?): Result
	return authed("POST", "/v1/trash/restore", { items = items, lists = lists, notifications = notifications })
end
function Client.deleteTrash(items: { string }, lists: { string }, notifications: { number }?): Result
	return authed("POST", "/v1/trash/delete", { items = items, lists = lists, notifications = notifications })
end
function Client.emptyTrash(): Result
	return authed("POST", "/v1/trash/empty", {})
end
function Client.templates(): Result
	return authed("GET", "/v1/templates")
end

function Client.poll(body: { [string]: any }): Result
	return authed("POST", "/v1/poll", body)
end

function Client.home(): Result
	return authed("GET", "/v1/lists")
end
function Client.createList(title: string?, template: string?, operationId: string?): Result
	return authed(
		"POST",
		"/v1/lists",
		{ title = title, template = template },
		{ operationId = operationId, attempts = 1 }
	)
end
function Client.openByCode(code: string): Result
	return authed("POST", "/v1/lists/open", { code = code })
end
function Client.importList(format: string, content: string, title: string?, operationId: string?): Result
	return authed(
		"POST",
		"/v1/lists/import",
		{ format = format, content = content, title = title },
		{ timeout = Config.network.longTimeoutSeconds, operationId = operationId, attempts = 1 }
	)
end
function Client.getList(listId: string): Result
	return authed("GET", list(listId))
end
function Client.changes(listId: string, since: number): Result
	return authed("GET", list(listId) .. "/changes?since=" .. tostring(since))
end
function Client.updateList(listId: string, patch: { [string]: any }): Result
	return authed("PATCH", list(listId), patch)
end
function Client.deleteList(listId: string): Result
	return authed("DELETE", list(listId))
end
function Client.restoreList(listId: string): Result
	return authed("POST", list(listId) .. "/restore")
end
function Client.duplicateList(listId: string, operationId: string?): Result
	return authed("POST", list(listId) .. "/duplicate", {}, { operationId = operationId, attempts = 1 })
end
function Client.rotateCode(listId: string): Result
	return authed("POST", list(listId) .. "/code")
end
function Client.forgetVisit(listId: string): Result
	return authed("DELETE", list(listId) .. "/visit")
end
function Client.markSeen(listId: string, revision: number): Result
	return authed("POST", list(listId) .. "/seen", { revision = revision })
end
function Client.putPresence(listId: string, itemId: string?, placeId: number?): Result
	return authed("PUT", list(listId) .. "/presence", { itemId = itemId, placeId = placeId })
end
function Client.clearPresence(listId: string): Result
	return authed("DELETE", list(listId) .. "/presence")
end
function Client.exportList(listId: string, format: string, tz: { { number } }?): Result
	return authed("POST", list(listId) .. "/export", { format = format, tz = tz })
end
function Client.undo(listId: string): Result
	return authed("POST", list(listId) .. "/undo")
end
function Client.activity(listId: string): Result
	return authed("GET", list(listId) .. "/activity")
end
function Client.gameKeys(listId: string): Result
	return authed("GET", list(listId) .. "/game-keys")
end
function Client.createGameKey(listId: string, label: string): Result
	return authed("POST", list(listId) .. "/game-keys", { label = label })
end
function Client.deleteGameKey(listId: string, keyId: string): Result
	return authed("DELETE", list(listId) .. "/game-keys/" .. seg(keyId))
end
function Client.reports(listId: string): Result
	return authed("GET", list(listId) .. "/reports")
end
function Client.approveReport(reportId: string): Result
	return authed("POST", "/v1/reports/" .. seg(reportId) .. "/approve")
end
function Client.dismissReport(reportId: string): Result
	return authed("POST", "/v1/reports/" .. seg(reportId) .. "/dismiss")
end

function Client.addItem(listId: string, fields: { [string]: any }): Result
	return authed("POST", list(listId) .. "/items", fields)
end
function Client.updateItem(itemId: string, fields: { [string]: any }): Result
	return authed("PATCH", "/v1/items/" .. seg(itemId), fields)
end
function Client.moveItem(itemId: string, aboveId: string?, belowId: string?, section: string?): Result
	local body: { [string]: any } = { aboveId = aboveId, belowId = belowId }
	if section ~= nil then
		body.section = if section == "" then Http.null else section
	end
	return authed("POST", "/v1/items/" .. seg(itemId) .. "/move", body)
end
function Client.deleteItem(itemId: string): Result
	return authed("DELETE", "/v1/items/" .. seg(itemId))
end
function Client.restoreItem(itemId: string): Result
	return authed("POST", "/v1/items/" .. seg(itemId) .. "/restore")
end
function Client.splitItem(itemId: string, parts: { string }, version: number?): Result
	return authed("POST", "/v1/items/" .. seg(itemId) .. "/split", { parts = parts, version = version })
end
function Client.comments(itemId: string): Result
	return authed("GET", "/v1/items/" .. seg(itemId) .. "/comments")
end
function Client.addComment(itemId: string, body: string): Result
	return authed("POST", "/v1/items/" .. seg(itemId) .. "/comments", { body = body })
end
function Client.deleteComment(commentId: string): Result
	return authed("DELETE", "/v1/comments/" .. seg(commentId))
end

function Client.putMember(listId: string, userId: number, role: string): Result
	return authed("PUT", list(listId) .. "/members/" .. seg(userId), { role = role })
end
function Client.removeMember(listId: string, userId: number): Result
	return authed("DELETE", list(listId) .. "/members/" .. seg(userId))
end
function Client.assign(listId: string, userId: number): Result
	return authed("PUT", list(listId) .. "/assignments/" .. seg(userId))
end
function Client.unassign(listId: string, userId: number): Result
	return authed("DELETE", list(listId) .. "/assignments/" .. seg(userId))
end

function Client.startUpload(name: string, size: number, operationId: string?): Result
	return authed("POST", "/v1/uploads", { name = name, size = size }, { operationId = operationId, attempts = 1 })
end
function Client.getUpload(uploadId: string): Result
	return authed("GET", "/v1/uploads/" .. seg(uploadId))
end
function Client.operationStatus(operationId: string): Result
	return authed("GET", "/v1/operations/" .. seg(operationId))
end
function Client.uploadPart(uploadId: string, part: number, data: string): Result
	return authed(
		"PUT",
		"/v1/uploads/" .. seg(uploadId) .. "/parts/" .. tostring(part),
		{ data = data },
		{ timeout = 60, attempts = 1 }
	)
end
function Client.cancelUpload(uploadId: string): Result
	return authed("DELETE", "/v1/uploads/" .. seg(uploadId))
end
function Client.submit(fields: { [string]: any }, operationId: string?): Result
	return authed(
		"POST",
		"/v1/submissions",
		fields,
		{ timeout = Config.network.longTimeoutSeconds, attempts = 1, operationId = operationId }
	)
end

return Client
