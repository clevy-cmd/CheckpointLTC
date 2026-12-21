--!strict

local Auth = require(script.Parent.Parent.Api.Auth)
local Client = require(script.Parent.Parent.Api.Client)
local Config = require(script.Parent.Parent.Config)
local Offline = require(script.Parent.Offline)
local Store = require(script.Parent.Store)
local HttpService = game:GetService("HttpService")

local Preferences = {}

function Preferences.new(hooks: any, dependencies: any?)
	local deps = dependencies or {}
	local auth, client, store = deps.Auth or Auth, deps.Client or Client, deps.Store or Store
	local offline, tasks = deps.Offline or Offline, deps.task or task
	local http, clock = deps.HttpService or HttpService, deps.clock or os.clock
	local owner = http:GenerateGUID(false)
	local active: any = nil
	local alive = true
	local self: any = {}
	local function current(ctx: any): boolean
		return alive and ctx == active and ctx.epoch == client.generation() and ctx.userId == store.get().userId
	end
	local function key(ctx: any, field: string, receipt: boolean): string
		return (if receipt then "preferenceAck:" else "preferencePending:") .. tostring(ctx.userId) .. ":" .. field
	end
	local function activate(): any
		local state = store.get()
		if active and active.userId == state.userId and active.epoch == client.generation() then
			return active
		end
		if active and active.timer and tasks.cancel then
			pcall(tasks.cancel, active.timer)
		end
		local ctx = {
			userId = state.userId,
			epoch = client.generation(),
			pending = {},
			edited = {},
			serial = 0,
			busy = false,
			retryAt = 0,
		}
		active = ctx
		if ctx.userId > 0 then
			-- Use one saved entry per preference so we can retry after a restart
			-- without replacing another window's changes. An old response must
			-- not clear a newer change.
			for field in store.defaultPrefs do
				local pending = auth.getSetting(key(ctx, field, false))
				local ack = auth.getSetting(key(ctx, field, true))
				if
					type(pending) == "table"
					and type(pending.id) == "string"
					and pending.value ~= nil
					and pending.id ~= ack
				then
					pending.confirmed = true
					ctx.pending[field] = pending
				end
			end
		end
		return ctx
	end
	local function notify(text: string)
		if alive and hooks.warning then
			hooks.warning(text)
		end
	end
	local function schedule(ctx: any, seconds: number)
		if ctx.timer and tasks.cancel then
			pcall(tasks.cancel, ctx.timer)
		end
		ctx.timerSerial = (ctx.timerSerial or 0) + 1
		local serial = ctx.timerSerial
		ctx.timer = tasks.delay(seconds, function()
			if current(ctx) and serial == ctx.timerSerial then
				ctx.timer = nil
				self.flush()
			end
		end)
	end
	local function receipt(ctx: any, field: string, id: string): boolean
		return auth.setSetting(key(ctx, field, true), id) and auth.getSetting(key(ctx, field, true)) == id
	end
	function self.load()
		local ctx = activate()
		local started = ctx.serial
		local localPrefs = table.clone(if ctx.loaded then store.get().prefs else store.defaultPrefs)
		ctx.loaded = true
		for field, pending in ctx.pending do
			localPrefs[field] = pending.value
		end
		store.set({ prefs = localPrefs })
		hooks.changed()
		tasks.spawn(function()
			if not current(ctx) or ctx.userId <= 0 then
				return
			end
			local ok, result = pcall(client.preferences)
			if not current(ctx) or not ok or not client.isResultCurrent(result) then
				return
			end
			if result.ok then
				local prefs = table.clone(store.defaultPrefs)
				for field, default in store.defaultPrefs do
					local value = result.data.preferences[field]
					if type(value) == type(default) then
						prefs[field] = value
					end
					if (ctx.edited[field] or 0) > started then
						prefs[field] = store.get().prefs[field]
					end
				end
				for field, pending in ctx.pending do
					prefs[field] = pending.value
				end
				store.set({ prefs = prefs })
				hooks.changed()
				self.flush()
			end
		end)
	end
	function self.flush()
		local ctx = activate()
		if not current(ctx) or ctx.userId <= 0 or not client.hasSession() or ctx.busy or next(ctx.pending) == nil then
			return
		end
		if clock() < ctx.retryAt then
			schedule(ctx, ctx.retryAt - clock())
			return
		end
		local records, patch = {}, {}
		for field, pending in ctx.pending do
			local saved = auth.getSetting(key(ctx, field, false))
			if pending.confirmed and type(saved) == "table" and saved.id ~= pending.id then
				-- Another window changed this setting. Do not replace its saved
				-- value with this older retry.
				ctx.pending[field] = nil
			else
				if not pending.confirmed and (type(saved) ~= "table" or saved.id ~= pending.id) then
					auth.setSetting(key(ctx, field, false), pending)
					saved = auth.getSetting(key(ctx, field, false))
				end
				if type(saved) == "table" and saved.id == pending.id then
					pending.confirmed = true
					records[field], patch[field] = pending, pending.value
				else
					notify(
						"Studio could not verify the saved setting. Keep Studio open; the pending value is retained."
					)
					schedule(ctx, 20)
				end
			end
		end
		if next(records) == nil then
			return
		end
		ctx.busy = true
		tasks.spawn(function()
			if not current(ctx) then
				ctx.busy = false
				return
			end
			local ok, result = pcall(client.savePreferences, patch)
			ctx.busy = false
			if not current(ctx) or ok and not client.isResultCurrent(result) then
				return
			end
			local success = ok and result.ok
			local temporary = not ok
				or not result.ok
					and (client.unreachable(result) or result.error.status == 429 or result.error.status >= 500)
			if temporary and offline.enabled() then
				local retryMs = if ok and type(result.error.body) == "table"
					then result.error.body.retryAfterMs
					else nil
				local seconds = if type(retryMs) == "number"
						and retryMs > 0
						and retryMs < math.huge
					then math.min(86_400, retryMs / 1000)
					else 20
				ctx.retryAt = clock() + seconds
				schedule(ctx, seconds)
				return
			end
			if ok and not result.ok and result.error.status == 401 then
				hooks.failed(result)
				return
			end
			local prefs = table.clone(store.get().prefs)
			local needsReceipt = false
			for field, pending in records do
				if receipt(ctx, field, pending.id) then
					if ctx.pending[field] and ctx.pending[field].id == pending.id then
						ctx.pending[field] = nil
						if not success then
							prefs[field] = pending.before
						end
					end
				else
					needsReceipt = true
				end
			end
			if not success then
				store.set({ prefs = prefs })
				hooks.changed()
				if ok then
					hooks.failed(result)
				else
					notify("The setting could not be sent. Try again.")
				end
			end
			if needsReceipt then
				notify("Studio could not confirm the local setting receipt. Your pending value is kept for recovery.")
				ctx.retryAt = clock() + 20
				schedule(ctx, 20)
			elseif next(ctx.pending) then
				self.flush()
			end
		end)
	end
	function self.set(field: string, value: any)
		local ctx = activate()
		if store.defaultPrefs[field] == nil or ctx.userId <= 0 then
			return
		end
		local before = store.get().prefs[field]
		local previous = ctx.pending[field]
		local pending = {
			id = http:GenerateGUID(false),
			owner = owner,
			value = if value == nil then client.null else value,
			before = if previous then previous.before else before,
			confirmed = false,
		}
		ctx.pending[field] = pending
		ctx.serial += 1
		ctx.edited[field] = ctx.serial
		local written = auth.setSetting(key(ctx, field, false), pending)
		local saved = auth.getSetting(key(ctx, field, false))
		pending.confirmed = written and type(saved) == "table" and saved.id == pending.id
		if not pending.confirmed then
			notify("Studio could not save this setting on your computer. Keep Studio open until it reaches the server.")
		end
		local prefs = table.clone(store.get().prefs)
		prefs[field] = value
		store.set({ prefs = prefs })
		hooks.changed()
		schedule(ctx, Config.interaction.debounceSeconds)
	end
	local reached = client.reached:connect(function(available: boolean)
		if available and active and current(active) then
			self.flush()
		end
	end)
	function self.stop()
		self.flush()
		alive = false
		if active and active.timer and tasks.cancel then
			pcall(tasks.cancel, active.timer)
		end
		reached.disconnect()
	end
	return self
end

return Preferences
