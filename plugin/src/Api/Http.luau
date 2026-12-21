--!strict

local HttpService = game:GetService("HttpService")

local Config = require(script.Parent.Parent.Config)
local Signal = require(script.Parent.Parent.Core.Signal)

export type ApiError = {
	code: string,
	message: string,
	status: number,
	body: any?,
}

export type Result =
	{ ok: true, status: number, data: any, requestEpoch: number? }
	| { ok: false, error: ApiError, requestEpoch: number? }

export type Options = { timeout: number?, attempts: number?, operationId: string? }

local Http = {}

Http.null = "@@checkpointltc.null@@"

Http.reached = Signal.new() :: Signal.Signal<boolean>

local unreachableStatus = { [502] = true, [503] = true, [504] = true }

function Http.unreachable(result: Result): boolean
	if result.ok then
		return false
	end
	local err = result.error
	return err.code == "network"
		or err.code == "timeout"
		or err.code == "invalid_response"
		or unreachableStatus[err.status] == true
end

local idempotentMethods = { GET = true, PUT = true, DELETE = true }
local retryableStatus = { [429] = true, [500] = true, [502] = true, [503] = true, [504] = true }

local function failure(code: string, message: string, status: number?, body: any?): Result
	return { ok = false, error = { code = code, message = message, status = status or 0, body = body } }
end

local function describeTransportError(err: string): Result
	local lowered = string.lower(err)
	if string.find(lowered, "not allowed") or string.find(lowered, "permission") or string.find(lowered, "denied") then
		return failure(
			"http_blocked",
			"Studio blocked the connection. Allow this plugin's web access in Plugins > Manage Plugins.",
			0
		)
	end
	return failure("network", "I couldn't reach the server. Check your connection and try again.", 0)
end

local function requestWithTimeout(options: { [string]: any }, timeout: number): (boolean, any)
	local finished = false
	local waiting = false
	local success, response = false, "timeout" :: any
	local caller = coroutine.running()

	task.spawn(function()
		local ok, result = pcall(HttpService.RequestAsync, HttpService, options :: any)
		if finished then
			return
		end
		finished = true
		success, response = ok, result
		if waiting then
			task.spawn(caller)
		end
	end)

	local timer = task.delay(timeout, function()
		if finished then
			return
		end
		finished = true
		success, response = false, "timeout"
		if waiting then
			task.spawn(caller)
		end
	end)

	if not finished then
		waiting = true
		coroutine.yield()
	end
	pcall(task.cancel, timer)
	return success, response
end

local function decode(body: string?): any
	if not body or body == "" then
		return nil
	end
	local ok, data = pcall(HttpService.JSONDecode, HttpService, body)
	return if ok then data else nil
end

local function encode(payload: any): string?
	if payload == nil then
		return nil
	end
	if type(payload) == "table" and next(payload) == nil then
		return "{}"
	end
	return (string.gsub(HttpService:JSONEncode(payload), '"@@checkpointltc%.null@@"', "null"))
end

local function backoff(attempt: number): number
	local base = Config.network.backoffBaseSeconds * 2 ^ (attempt - 1)
	return math.min(base, Config.network.backoffMaxSeconds) * (0.75 + math.random() * 0.5)
end

local function send(options: { [string]: any }, timeout: number, attempts: number): Result
	local last: Result = failure("network", "I couldn't reach the server.")

	for attempt = 1, attempts do
		local ok, response = requestWithTimeout(options, timeout)
		if not ok then
			last = if response == "timeout"
				then failure("timeout", "The server took too long to answer. Try again.")
				else describeTransportError(tostring(response))
			if last.ok == false and last.error.code == "http_blocked" then
				return last
			end
		else
			local data = decode(response.Body)
			if response.Success then
				if type(data) ~= "table" then
					return failure(
						"invalid_response",
						"The server returned an unreadable result. Your pending work is kept; check its status before retrying.",
						response.StatusCode
					)
				end
				return { ok = true, status = response.StatusCode, data = data }
			end
			local serverError = if type(data) == "table" and type(data.error) == "table" then data.error else nil
			-- Older servers put `item` beside `error`; newer ones put it inside.
			-- Read both so the conflict dialog still has the current item.
			local details = if type(data) == "table" then table.clone(data) else {}
			details.error = nil
			if serverError then
				for key, value in serverError do
					details[key] = value
				end
			end
			last = failure(
				if serverError then tostring(serverError.code) else "http_" .. response.StatusCode,
				if serverError then tostring(serverError.message) else "The server answered with an error.",
				response.StatusCode,
				details
			)
			if
				not retryableStatus[response.StatusCode]
				or (serverError and (serverError.code == "cooldown" or serverError.code == "rate_limited"))
			then
				return last
			end
		end
		if attempt < attempts then
			task.wait(backoff(attempt))
		end
	end
	return last
end

function Http.request(
	method: string,
	path: string,
	headers: { [string]: string },
	payload: any?,
	settings: Options?
): Result
	local encoded, body = pcall(encode, payload)
	if not encoded then
		return failure("invalid_request", "That change could not be prepared. Your draft has been kept.")
	end
	local options = {
		Url = Config.apiBaseUrl .. path,
		Method = method,
		Headers = headers,
		Body = body,
	}
	options.Headers["Content-Type"] = "application/json"
	options.Headers["X-Plugin-Version"] = Config.version
	if settings and settings.operationId then
		options.Headers["X-Checkpoint-Operation"] = settings.operationId
	end
	if Config.buildKey then
		options.Headers["X-Build-Key"] = Config.buildKey
	end

	local timeout = if settings and settings.timeout then settings.timeout else Config.network.timeoutSeconds
	local attempts = if settings and settings.attempts
		then settings.attempts
		elseif idempotentMethods[method] then Config.network.maxAttempts
		else 1
	local simulated = Config.isTestBuild and script.Parent.Parent:GetAttribute("SimulateOffline") == true
	local result = if simulated
		then failure("network", "I couldn't reach the server. Check your connection and try again.", 0)
		else send(options, timeout, attempts)
	if not (result.ok == false and result.error.code == "http_blocked") then
		Http.reached:fire(not Http.unreachable(result))
	end
	return result
end

return Http
