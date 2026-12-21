--!strict

local Auth = require(script.Parent.Parent.Api.Auth)
local Client = require(script.Parent.Parent.Api.Client)
local LocalJournal = require(script.Parent.LocalJournal)
local Store = require(script.Parent.Store)
local HttpService = game:GetService("HttpService")

local PendingRequests = {}

-- Save just enough to check whether the request finished. Keep imported files
-- and attachments out of Studio settings, and do not resend them during recovery.
function PendingRequests.new(hooks: any, dependencies: any?)
	local deps = dependencies or {}
	local auth, client, store = deps.Auth or Auth, deps.Client or Client, deps.Store or Store
	local journals, http = deps.LocalJournal or LocalJournal, deps.HttpService or HttpService
	local clock = deps.clock or os.time
	local options = table.clone(deps.journalOptions or {})
	local function receipt(userId: number, id: string): string
		return "requestAck:" .. tostring(userId) .. ":" .. id
	end
	options.reclaimable = function(record: any): boolean
		if type(record.payload.entries) ~= "table" then
			return false
		end
		for _, entry in record.payload.entries do
			if
				type(entry) ~= "table"
				or type(entry.id) ~= "string"
				or auth.getSetting(receipt(record.userId, entry.id)) ~= true
			then
				return false
			end
		end
		return true
	end
	local journal = journals.new(auth, "pendingRequests", options)
	local accounts: { [number]: any } = {}
	local active: any = nil
	local alive = true
	local self: any = {}
	local function current(ctx: any): boolean
		return alive and ctx == active and ctx.userId == store.get().userId and ctx.epoch == client.generation()
	end
	local function activate(): any
		local userId = store.get().userId
		if active and active.userId == userId and active.epoch == client.generation() then
			return active
		end
		accounts[userId] = accounts[userId] or {}
		active = {
			userId = userId,
			epoch = client.generation(),
			owned = accounts[userId],
			all = {},
			busy = {},
			loaded = false,
		}
		return active
	end
	local function entries(ctx: any): { any }
		local result = {}
		for _, entry in ctx.all do
			table.insert(result, entry)
		end
		table.sort(result, function(a, b)
			return if a.createdAt == b.createdAt then a.id < b.id else a.createdAt < b.createdAt
		end)
		return result
	end
	local function publish(ctx: any)
		if current(ctx) and hooks.changed then
			local count = 0
			for _, entry in ctx.all do
				if
					ctx.storageWarning
					or not ctx.busy[entry.id] and (entry.state ~= "prepared" or entry.owner ~= journal.owner)
				then
					count += 1
				end
			end
			local ok = pcall(hooks.changed, count, ctx.storageWarning == true)
			if not ok then
				warn("CheckpointLTC could not refresh its saved-request indicator.")
			end
		end
	end
	local function persist(ctx: any): boolean
		local saved = {}
		for _, entry in ctx.owned do
			table.insert(saved, entry)
		end
		local ok = journal.write(ctx.userId, { entries = saved }, #saved > 0)
		ctx.storageWarning = not ok
		return ok
	end
	local function valid(entry: any, userId: number): boolean
		return type(entry) == "table"
			and type(entry.id) == "string"
			and #entry.id >= 8
			and #entry.id <= 160
			and entry.userId == userId
			and type(entry.kind) == "string"
			and type(entry.input) == "table"
			and type(entry.fingerprint) == "string"
			and type(entry.rev) == "number"
			and entry.rev >= 0
			and entry.rev % 1 == 0
			and type(entry.createdAt) == "number"
			and entry.createdAt >= 0
			and entry.createdAt < math.huge
	end
	function self.load()
		local ctx = activate()
		ctx.loaded = true
		local previous = ctx.all
		ctx.all = {}
		local function include(raw: any, owner: string)
			if not valid(raw, ctx.userId) or auth.getSetting(receipt(ctx.userId, raw.id)) == true then
				return
			end
			local entry = table.clone(raw)
			entry.owner = owner
			local before = ctx.all[entry.id]
			if before and before.fingerprint ~= entry.fingerprint then
				before.state, before.message, before.conflictingCopy =
					"attention", "Saved request copies disagree. Keep a copy and review them before continuing.", entry
			elseif not before or entry.rev > before.rev or owner == journal.owner and entry.rev == before.rev then
				local old = previous[entry.id]
				ctx.all[entry.id] = if old
						and old.rev == entry.rev
						and old.fingerprint == entry.fingerprint
						and old.owner == owner
					then old
					else entry
			end
		end
		if ctx.userId > 0 then
			for _, record in journal.scan(ctx.userId) do
				if record.pending and type(record.payload.entries) == "table" then
					for _, entry in record.payload.entries do
						include(entry, record.owner)
					end
				end
			end
			for id, entry in ctx.owned do
				if auth.getSetting(receipt(ctx.userId, id)) == true then
					ctx.owned[id] = nil
				else
					include(entry, journal.owner)
				end
			end
		end
		publish(ctx)
	end
	function self.list(): { any }
		local ctx = activate()
		if not ctx.loaded then
			self.load()
		end
		return entries(ctx)
	end
	function self.prepare(kind: string, input: any): (any?, string?)
		if not alive then
			return nil, "This plugin session has ended."
		end
		local ctx = activate()
		self.load()
		if ctx.userId <= 0 or not client.hasSession() then
			return nil, "Sign in before starting this request."
		end
		if type(input) ~= "table" then
			return nil, "This request description is invalid."
		end
		local encodedOk, encoded = pcall(http.JSONEncode, http, input)
		if not encodedOk or #encoded > 32 * 1024 then
			return nil, "This request description could not be saved. Keep the original details and try again."
		end
		input = http:JSONDecode(encoded)
		local function freeze(value: any)
			if type(value) == "table" then
				for _, child in value do
					freeze(child)
				end
				table.freeze(value)
			end
		end
		freeze(input)
		local fingerprint = journals.fingerprint({ kind = kind, input = input })
		for _, entry in ctx.all do
			if entry.kind == kind and entry.fingerprint == fingerprint then
				return nil,
					"An earlier matching request needs checking. Review saved requests before starting another copy."
			end
		end
		if #entries(ctx) >= 20 then
			return nil, "Review your saved requests before starting more."
		end
		local entry = {
			id = "plugin:" .. string.gsub(http:GenerateGUID(false), "-", ""),
			userId = ctx.userId,
			kind = kind,
			input = input,
			fingerprint = fingerprint,
			rev = 0,
			createdAt = clock(),
			state = "prepared",
			owner = journal.owner,
		}
		ctx.owned[entry.id], ctx.all[entry.id] = entry, entry
		if not persist(ctx) then
			entry.state, entry.message =
				"attention",
				"Studio could not confirm saving this request. Keep this window open and copy its details before retrying."
			publish(ctx)
			return nil, entry.message
		end
		publish(ctx)
		return entry, nil
	end
	local function finish(ctx: any, entry: any): boolean
		local key = receipt(ctx.userId, entry.id)
		if not auth.setSetting(key, true) or auth.getSetting(key) ~= true then
			return false
		end
		ctx.owned[entry.id], ctx.all[entry.id] = nil, nil
		persist(ctx)
		return true
	end
	local function failure(message: string, code: string?): any
		return { ok = false, error = { code = code or "request_pending", message = message, status = 0 } }
	end
	function self.run(selected: any, work: (any, any) -> (any, boolean?)): any
		if not alive then
			return failure("This plugin session has ended.", "context_changed")
		end
		local ctx = activate()
		if not ctx.loaded then
			self.load()
		end
		if type(selected) ~= "table" then
			return failure("This saved request is no longer selected.")
		end
		local entry = ctx.all[selected.id]
		if not entry or entry.userId ~= ctx.userId or entry.fingerprint ~= selected.fingerprint then
			return failure("This request belongs to an earlier account or view.", "context_changed")
		end
		if entry.conflictingCopy then
			return failure(entry.message)
		end
		local fingerprintOk, fingerprint = pcall(journals.fingerprint, { kind = entry.kind, input = entry.input })
		if not fingerprintOk or fingerprint ~= entry.fingerprint then
			return failure("The saved request description changed. Keep a copy and review it before continuing.")
		end
		if ctx.busy[entry.id] then
			return failure("This request is already running.")
		end
		entry = table.clone(entry)
		entry.owner, entry.rev = journal.owner, entry.rev + 1
		ctx.owned[entry.id], ctx.all[entry.id] = entry, entry
		if not persist(ctx) then
			publish(ctx)
			return failure("Studio could not save the request checkpoint. Keep this window open.")
		end
		ctx.busy[entry.id] = true
		publish(ctx)
		local execution = {}
		function execution.current(): boolean
			return current(ctx)
		end
		function execution.checkpoint(patch: any): boolean
			if not current(ctx) then
				return false
			end
			local immutable = {
				id = true,
				userId = true,
				kind = true,
				input = true,
				fingerprint = true,
				createdAt = true,
				owner = true,
				rev = true,
			}
			for key in patch do
				if immutable[key] then
					return false
				end
			end
			for key, value in patch do
				entry[key] = value
			end
			entry.rev += 1
			local saved = persist(ctx)
			publish(ctx)
			return saved
		end
		local ok, result, complete = pcall(work, entry, execution)
		ctx.busy[entry.id] = nil
		if not current(ctx) then
			return failure(
				"The sign-in changed while this request was running. Its saved identity is retained.",
				"context_changed"
			)
		end
		if
			not ok
			or type(result) ~= "table"
			or type(result.ok) ~= "boolean"
			or result.ok and type(result.data) ~= "table"
			or result.ok == false and (type(result.error) ~= "table" or type(result.error.message) ~= "string")
		then
			result =
				failure("The request stopped unexpectedly. Check its saved status before retrying.", "invalid_response")
		end
		if result.ok and complete then
			if not finish(ctx, entry) then
				entry.state, entry.message =
					"accepted",
					"The server accepted this request, but its local receipt needs saving. Check its status again."
				persist(ctx)
			end
		else
			entry.state = if result.ok then "pending" else "attention"
			entry.message = if result.ok then result.data.message else result.error.message
			persist(ctx)
		end
		publish(ctx)
		return result
	end
	function self.dismiss(selected: any): boolean
		if not alive or type(selected) ~= "table" then
			return false
		end
		local ctx = activate()
		local entry = ctx.all[selected.id]
		if
			not entry
			or entry.userId ~= ctx.userId
			or entry.fingerprint ~= selected.fingerprint
			or ctx.busy[entry.id]
		then
			return false
		end
		local done = finish(ctx, entry)
		publish(ctx)
		return done
	end
	function self.stop()
		alive = false
	end
	return self
end

return PendingRequests
