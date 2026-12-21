--!strict

local HttpService = game:GetService("HttpService")

local LocalJournal = {}

function LocalJournal.hashBytes(value: string): string
	local encoding = game:GetService("EncodingService")
	local bytes = encoding:ComputeBufferHash(buffer.fromstring(value), Enum.HashAlgorithm.Sha256)
	local encoded = buffer.tostring(encoding:Base64Encode(bytes))
	return (string.gsub(string.gsub(string.gsub(encoded, "%+", "-"), "/", "_"), "=", ""))
end

function LocalJournal.fingerprint(value: any): string
	local function ordered(input: any): any
		if type(input) ~= "table" then
			return { typeof(input), input }
		end
		local keys = {}
		for key in input do
			table.insert(keys, key)
		end
		table.sort(keys, function(a, b)
			if type(a) == type(b) then
				return a < b
			end
			return type(a) < type(b)
		end)
		local result = {}
		for _, key in keys do
			table.insert(result, { typeof(key), key, ordered(input[key]) })
		end
		return { "table", result }
	end
	return LocalJournal.hashBytes(HttpService:JSONEncode(ordered(value)))
end

-- Studio cannot list setting keys or lock them across windows. Use known slots
-- so we can find unfinished saves without keeping another shared index.
-- Each window uses its own slot. Read back both copies to catch failed saves,
-- but keep recovery available: another window can still write at the same time.
function LocalJournal.new(auth: any, namespace: string, options: any?)
	local opts = options or {}
	local http = opts.HttpService or HttpService
	local owner = opts.owner or http:GenerateGUID(false)
	local slots = opts.slots or 32
	local first = opts.firstSlot or ((tonumber(string.sub(string.gsub(owner, "-", ""), 1, 6), 16) or 0) % slots + 1)
	local contexts: { [number]: any } = {}
	local reclaimMemo: { [string]: boolean } = {}
	local self: any = {}
	local function key(userId: number, slot: number, backup: boolean): string
		return namespace .. ":" .. tostring(userId) .. ":" .. tostring(slot) .. (if backup then ":backup" else "")
	end
	local function valid(record: any, userId: number): boolean
		return type(record) == "table"
			and record.schema == 1
			and record.userId == userId
			and type(record.owner) == "string"
			and type(record.stamp) == "string"
			and type(record.sequence) == "number"
			and record.sequence >= 1
			and record.sequence % 1 == 0
			and type(record.pending) == "boolean"
			and type(record.payload) == "table"
	end
	local function read(userId: number, slot: number, backup: boolean): any
		return auth.getSetting(key(userId, slot, backup))
	end
	local function checkpointKey(userId: number, accountOwner: string): string
		return namespace .. ":" .. tostring(userId) .. ":checkpoint:" .. accountOwner
	end
	local function checkpoint(userId: number, accountOwner: string): number
		local value = auth.getSetting(checkpointKey(userId, accountOwner))
		return if type(value) == "number" and value >= 0 and value % 1 == 0 then value else 0
	end
	local function seal(userId: number, accountOwner: string, sequence: number): boolean
		if checkpoint(userId, accountOwner) >= sequence then
			return true
		end
		return auth.setSetting(checkpointKey(userId, accountOwner), sequence)
			and checkpoint(userId, accountOwner) >= sequence
	end
	function self.scan(userId: number): { any }
		local latest: { [string]: any } = {}
		if userId <= 0 then
			return {}
		end
		for slot = 1, slots do
			for _, backup in { false, true } do
				local record = read(userId, slot, backup)
				if valid(record, userId) then
					local previous = latest[record.owner]
					if not previous or record.sequence > previous.sequence then
						record.slot = slot
						latest[record.owner] = record
					end
				end
			end
		end
		local result = {}
		for _, record in latest do
			if record.pending and record.sequence <= checkpoint(userId, record.owner) then
				record.pending = false
				record.payload = {}
			end
			table.insert(result, record)
		end
		table.sort(result, function(a, b)
			return a.owner < b.owner
		end)
		return result
	end
	local function available(record: any, userId: number): boolean
		if record == nil then
			return true
		end
		if not valid(record, userId) then
			return false
		end
		if record.owner == owner then
			return true
		end
		if not record.pending then
			return checkpoint(userId, record.owner) >= record.sequence
		end
		if opts.reclaimable then
			if reclaimMemo[record.stamp] == nil then
				local ok, result = pcall(opts.reclaimable, record)
				reclaimMemo[record.stamp] = ok and result == true and seal(userId, record.owner, record.sequence)
			end
			return reclaimMemo[record.stamp]
		end
		return false
	end
	local function context(userId: number): any
		if contexts[userId] then
			return contexts[userId]
		end
		local ctx = { sequence = checkpoint(userId, owner) }
		for _, record in self.scan(userId) do
			if record.owner == owner then
				ctx.sequence, ctx.slot = math.max(ctx.sequence, record.sequence), record.slot
			end
		end
		contexts[userId] = ctx
		return ctx
	end
	function self.write(userId: number, payload: any, pending: boolean): boolean
		if userId <= 0 then
			return false
		end
		reclaimMemo = {}
		local ctx = context(userId)
		if
			ctx.slot
			and (
				not available(read(userId, ctx.slot, false), userId)
				or not available(read(userId, ctx.slot, true), userId)
			)
		then
			ctx.slot = nil
		end
		if not ctx.slot then
			for offset = 0, slots - 1 do
				local slot = (first - 1 + offset) % slots + 1
				if available(read(userId, slot, false), userId) and available(read(userId, slot, true), userId) then
					ctx.slot = slot
					break
				end
			end
		end
		if not ctx.slot then
			return false
		end
		ctx.sequence += 1
		local record = {
			schema = 1,
			userId = userId,
			owner = owner,
			sequence = ctx.sequence,
			stamp = http:GenerateGUID(false),
			payload = payload,
			pending = pending,
		}
		for _, backup in { true, false } do
			-- Check that this slot is still ours before each copy. Another window
			-- can still write during the save, so keep the recovery/export option.
			if not available(read(userId, ctx.slot, backup), userId) then
				return false
			end
			if not auth.setSetting(key(userId, ctx.slot, backup), record) then
				return false
			end
			local confirmed = read(userId, ctx.slot, backup)
			if not valid(confirmed, userId) or confirmed.stamp ~= record.stamp then
				return false
			end
		end
		ctx.stamp = record.stamp
		if not pending and not seal(userId, owner, record.sequence) then
			return false
		end
		return true
	end
	function self.verify(userId: number): boolean
		local ctx = contexts[userId]
		if not ctx or not ctx.slot or not ctx.stamp then
			return false
		end
		for _, backup in { false, true } do
			local record = read(userId, ctx.slot, backup)
			if valid(record, userId) and record.owner == owner and record.stamp == ctx.stamp then
				return true
			end
		end
		return false
	end
	self.owner = owner
	return self
end

return LocalJournal
