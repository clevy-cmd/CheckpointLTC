--!strict

local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")

local Auth = require(script.Parent.Parent.Api.Auth)
local Client = require(script.Parent.Parent.Api.Client)
local Store = require(script.Parent.Store)
local LocalJournal = require(script.Parent.LocalJournal)

type Result = Client.Result

export type Move = { aboveId: string?, belowId: string?, section: string? }

export type Entry = {
	key: string,
	listId: string,
	add: boolean?,
	requestKey: string?,
	remakeKey: string?,
	fields: { [string]: any },
	done: boolean?,
	doneFrom: boolean?,
	version: number?,
	move: Move?,
	item: { [string]: any },
	at: number,
	rev: number,
	createdId: string?,
	state: string?,
	message: string?,
	retryAt: number?,
	retryCount: number?,
	recoveryId: string?,
	recoveryIds: { string }?,
	recoveryOwner: string?,
}

export type Conflict = {
	entry: Entry,
	mine: { text: string?, notes: string? },
	theirs: { [string]: any },
}

export type Change = {
	fields: { [string]: any }?,
	done: boolean?,
	doneFrom: boolean?,
	version: number?,
	move: Move?,
}

export type Hooks = {
	applied: (listId: string, key: string, item: { [string]: any }?) -> (),
	finished: (lists: { [string]: boolean }) -> (),
	toast: (kind: string, text: string) -> (),
}

-- Tests can supply their own storage, timing and responses here
-- without contacting the server.
local function create(dependencies: any?)
	local deps = dependencies or {}
	local Auth = deps.Auth or Auth
	local Client = deps.Client or Client
	local Store = deps.Store or Store
	local task = deps.task or task
	local os = deps.os or os
	local RunService = deps.RunService or RunService
	local HttpService = deps.HttpService or HttpService
	local LocalJournal = deps.LocalJournal or LocalJournal
	local journalOptions = table.clone(deps.journalOptions or {})
	journalOptions.reclaimable = function(record: any): boolean
		local payload = record.payload
		if type(payload.entries) ~= "table" or type(payload.conflicts) ~= "table" then
			return false
		end
		local function completed(entry: any): boolean
			local id = LocalJournal.fingerprint({ owner = record.owner, entry = entry })
			return Auth.getSetting("outboxAck:" .. tostring(record.userId) .. ":" .. id) == true
		end
		for _, entry in payload.entries do
			if not completed(entry) then
				return false
			end
		end
		for _, conflict in payload.conflicts do
			if type(conflict) ~= "table" or not completed(conflict.entry) then
				return false
			end
		end
		return true
	end
	local journal = LocalJournal.new(Auth, "outboxJournal", journalOptions)

	local Offline = {}

	Offline.maxChanges = 200
	Offline.maxAgeSeconds = 7 * 24 * 60 * 60
	Offline.maxLists = 5
	Offline.maxCacheBytes = 400 * 1024
	Offline.probeSeconds = 20

	local textual = { text = true, notes = true }
	local itemFields = { "text", "priority", "dueAt", "label", "section", "notes", "assigneeIds", "link" }

	local userId = 0
	local entries: { Entry } = {}
	local conflicts: { Conflict } = {}
	local recoveries: { Entry } = {}
	local volatile: { [number]: any } = {}
	local cache: { home: any?, lists: { { id: string, detail: any, at: number } } } = { lists = {} }
	local down = false
	local syncing = false
	local alive = true
	local hooks: Hooks? = nil
	local cacheSerial = 0
	local generation = 0
	local paused = false
	local storageWarning = false
	local lastRecoveryScan = 0

	local function newKey(): string
		return string.lower((string.gsub(HttpService:GenerateGUID(false), "-", "")))
	end

	local function queueSetting(): string
		return "outbox:" .. tostring(userId)
	end

	local function cacheSetting(): string
		return "offlineCache:" .. tostring(userId)
	end

	local function publish()
		local current = Store.get().offline
		local attention = #recoveries
		for _, entry in entries do
			if entry.state == "attention" or entry.state == "paused" then
				attention += 1
			end
		end
		local nextStatus = {
			down = down,
			waiting = #entries + #recoveries,
			syncing = syncing,
			conflicts = #conflicts,
			attention = attention,
			storageWarning = storageWarning,
		}
		if
			current.down ~= nextStatus.down
			or current.waiting ~= nextStatus.waiting
			or current.syncing ~= nextStatus.syncing
			or current.conflicts ~= nextStatus.conflicts
			or current.attention ~= nextStatus.attention
			or current.storageWarning ~= nextStatus.storageWarning
		then
			Store.set({ offline = nextStatus })
		end
	end

	local function saveQueue(): boolean
		if userId > 0 then
			local saved =
				journal.write(userId, { entries = entries, conflicts = conflicts }, #entries > 0 or #conflicts > 0)
			if not saved and not storageWarning then
				storageWarning = true
				warn("CheckpointLTC could not save pending work on this computer. Keep Studio open and retry saving.")
			elseif saved then
				storageWarning = false
			end
			return saved
		end
		return false
	end

	local function clean(item: { [string]: any }): { [string]: any }
		local copy = table.clone(item)
		copy.pending = nil
		copy.waiting = nil
		return copy
	end

	function Offline.enabled(): boolean
		return not (Client.isLocal and Client.isLocal())
			and Store.get().display.offlineMode == true
			and not RunService:IsRunning()
	end

	function Offline.isDown(): boolean
		return down
	end

	function Offline.unreachable(result: Result): boolean
		return Client.unreachable(result)
	end

	function Offline.count(): number
		return #entries + #recoveries
	end

	function Offline.full(): boolean
		return #entries >= Offline.maxChanges
	end

	local function find(key: string): (Entry?, number?)
		for index, entry in entries do
			if entry.key == key then
				return entry, index
			end
		end
		return nil, nil
	end

	function Offline.has(key: string): boolean
		return (find(key)) ~= nil
	end

	function Offline.queueFirst(key: string): boolean
		return Offline.has(key) or (Offline.enabled() and down)
	end

	local function recoveryReceipt(id: string): string
		return "outboxAck:" .. tostring(userId) .. ":" .. id
	end

	local function acknowledgeRecovery(entry: Entry): boolean
		local ids = table.clone(entry.recoveryIds or {})
		if entry.recoveryId then
			table.insert(ids, entry.recoveryId)
		end
		for _, id in ids do
			local key = recoveryReceipt(id)
			if not Auth.setSetting(key, true) or Auth.getSetting(key) ~= true then
				return false
			end
		end
		return true
	end

	local function discover(records: { any }, legacy: any)
		local adopted: { [string]: boolean } = {}
		local function ancestry(entry: any)
			if type(entry) ~= "table" or type(entry.key) ~= "string" or type(entry.listId) ~= "string" then
				return
			end
			if type(entry.recoveryId) == "string" then
				adopted[entry.recoveryId] = true
			end
			if type(entry.recoveryIds) == "table" then
				for _, id in entry.recoveryIds do
					if type(id) == "string" then
						adopted[id] = true
					end
				end
			end
		end
		for _, entry in entries do
			ancestry(entry)
		end
		for _, conflict in conflicts do
			ancestry(conflict.entry)
		end
		-- Use the newer saved copy instead of the journal it came from,
		-- even if recovery stopped partway through.
		for _, record in records do
			if record.pending and type(record.payload) == "table" then
				for _, entry in (if type(record.payload.entries) == "table" then record.payload.entries else {}) do
					ancestry(entry)
				end
				for _, conflict in (if type(record.payload.conflicts) == "table" then record.payload.conflicts else {}) do
					if type(conflict) == "table" then
						ancestry(conflict.entry)
					end
				end
			end
		end
		local function recover(owner: string, source: any, theirs: any?)
			if
				#recoveries >= Offline.maxChanges
				or type(source) ~= "table"
				or type(source.key) ~= "string"
				or type(source.listId) ~= "string"
			then
				return
			end
			local ok, id = pcall(LocalJournal.fingerprint, { owner = owner, entry = source })
			if not ok or adopted[id] or Auth.getSetting(recoveryReceipt(id)) == true then
				return
			end
			adopted[id] = true
			local entry = table.clone(source)
			entry.recoveryIds = table.clone(if type(source.recoveryIds) == "table" then source.recoveryIds else {})
			if source.recoveryId then
				table.insert(entry.recoveryIds, source.recoveryId)
			end
			entry.recoveryId = id
			entry.recoveryOwner = owner
			entry.recoveryTheirs = theirs or source.recoveryTheirs
			entry.fields = if type(source.fields) == "table" then table.clone(source.fields) else {}
			entry.item = if type(source.item) == "table" then table.clone(source.item) else {}
			entry.rev = tonumber(source.rev) or 0
			entry.state = "attention"
			entry.message = if owner == "legacy"
				then "This draft was saved by an earlier plugin version. Keep a copy and review it before retrying."
				else "This draft was saved in another Studio session. Close that session before recovering it here, and keep a copy."
			table.insert(recoveries, entry)
		end
		local function payload(owner: string, saved: any)
			if type(saved) ~= "table" then
				return
			end
			for _, entry in (if type(saved.entries) == "table" then saved.entries else {}) do
				recover(owner, entry)
			end
			for _, conflict in (if type(saved.conflicts) == "table" then saved.conflicts else {}) do
				if type(conflict) == "table" then
					recover(owner, conflict.entry, conflict.theirs)
				end
			end
		end
		payload("legacy", legacy)
		for _, record in records do
			if record.owner ~= journal.owner and record.pending then
				payload(record.owner, record.payload)
			end
		end
	end

	function Offline.load(id: number): number
		generation += 1
		paused = false
		syncing = false
		cacheSerial += 1
		lastRecoveryScan = os.time()
		if userId > 0 then
			volatile[userId] = { entries = entries, conflicts = conflicts }
			saveQueue()
		end
		userId = id
		entries, conflicts, recoveries = {}, {}, {}
		cache = { lists = {} }
		if id <= 0 then
			publish()
			return 0
		end
		local dropped = 0
		local records = journal.scan(id)
		local saved = volatile[id]
		if not saved then
			for _, record in records do
				if record.owner == journal.owner then
					saved = record.payload
				end
			end
		end
		local cutoff = os.time() - Offline.maxAgeSeconds
		if type(saved) == "table" then
			for _, entry in (if type(saved.entries) == "table" then saved.entries else {}) :: { any } do
				if type(entry) == "table" and type(entry.key) == "string" and type(entry.listId) == "string" then
					if entry.state == "paused" then
						entry.state, entry.retryAt = nil, nil
					end
					if (tonumber(entry.at) or 0) < cutoff then
						dropped += 1
						entry.state = "attention"
						entry.message = "This older draft has been retained for recovery. Review it before sending."
					end
					entry.fields = if type(entry.fields) == "table" then entry.fields else {}
					entry.item = if type(entry.item) == "table" then entry.item else {}
					entry.rev = tonumber(entry.rev) or 0
					table.insert(entries, entry :: Entry)
				end
			end
			for _, conflict in (if type(saved.conflicts) == "table" then saved.conflicts else {}) :: { any } do
				if
					type(conflict) == "table"
					and type(conflict.entry) == "table"
					and type(conflict.theirs) == "table"
				then
					table.insert(conflicts, conflict :: Conflict)
				end
			end
		end
		if dropped > 0 then
			saveQueue()
		end
		discover(records, Auth.getSetting(queueSetting()))
		local stored = Auth.getSetting(cacheSetting())
		if type(stored) == "table" then
			cache.home = stored.home
			if type(stored.lists) == "table" then
				for _, entry in stored.lists do
					if type(entry) == "table" and type(entry.id) == "string" and type(entry.detail) == "table" then
						table.insert(cache.lists, entry)
					end
				end
			end
		end
		publish()
		return dropped
	end

	function Offline.refreshRecovery()
		if userId <= 0 then
			return
		end
		lastRecoveryScan = os.time()
		local previous = recoveries
		local records = journal.scan(userId)
		local legacy = Auth.getSetting(queueSetting())
		local observed: { [string]: boolean } = {}
		for _, record in records do
			observed[record.owner] = true
		end
		if type(legacy) == "table" then
			observed.legacy = true
		end
		recoveries = {}
		discover(records, legacy)
		local currentById: { [string]: Entry } = {}
		for _, entry in recoveries do
			if entry.recoveryId then
				currentById[entry.recoveryId] = entry
			end
		end
		local adopted: { [string]: boolean } = {}
		local function remember(entry: Entry)
			if entry.recoveryId then
				adopted[entry.recoveryId] = true
			end
			for _, id in entry.recoveryIds or {} do
				adopted[id] = true
			end
		end
		for _, entry in entries do
			remember(entry)
		end
		for _, conflict in conflicts do
			remember(conflict.entry)
		end
		for _, entry in previous do
			local id = entry.recoveryId
			if id and currentById[id] then
				-- Keep the draft used by an open recovery dialog when scanning again.
				local index = table.find(recoveries, currentById[id])
				if index then
					recoveries[index] = entry
				end
			elseif
				id
				and not adopted[id]
				and not observed[entry.recoveryOwner or ""]
				and Auth.getSetting(recoveryReceipt(id)) ~= true
				and #recoveries < Offline.maxChanges
			then
				-- A failed read should not clear a draft we already found.
				table.insert(recoveries, entry)
			end
		end
		publish()
	end

	function Offline.record(listId: string, key: string, item: { [string]: any }, change: Change): boolean
		local entry = find(key)
		if not entry then
			if Offline.full() then
				return false
			end
			entry = {
				key = key,
				listId = listId,
				fields = {},
				item = {},
				at = os.time(),
				rev = 0,
			}
			table.insert(entries, entry :: Entry)
		end
		local current = entry :: Entry
		for field, value in change.fields or {} do
			current.fields[field] = value
			if textual[field] and current.version == nil and not current.add then
				current.version = change.version
			end
		end
		if change.done ~= nil then
			if current.done == nil and current.doneFrom == nil then
				current.doneFrom = change.doneFrom
			end
			current.done = change.done
		end
		if change.move then
			current.move = change.move
		end
		current.item = clean(item)
		current.rev += 1
		if
			not current.add
			and next(current.fields) == nil
			and current.move == nil
			and current.done ~= nil
			and current.done == current.doneFrom
		then
			local _, index = find(key)
			if index then
				table.remove(entries, index)
			end
		end
		if not saveQueue() then
			current.state = "attention"
			current.message =
				"Studio could not confirm saving this draft. Keep this window open and copy it before retrying."
		end
		publish()
		return true
	end

	function Offline.recordAdd(listId: string, key: string, item: { [string]: any }, fields: { [string]: any }): boolean
		if Offline.full() then
			return false
		end
		table.insert(entries, {
			key = key,
			listId = listId,
			add = true,
			requestKey = fields.requestKey or newKey(),
			fields = (function()
				local copy = table.clone(fields)
				copy.requestKey = nil
				return copy
			end)(),
			item = clean(item),
			at = os.time(),
			rev = 0,
		})
		if not saveQueue() then
			local entry = entries[#entries]
			entry.state = "attention"
			entry.message =
				"Studio could not confirm saving this draft. Keep this window open and copy it before retrying."
		end
		publish()
		return true
	end

	function Offline.newRequestKey(): string
		return newKey()
	end

	function Offline.keepConflict(
		listId: string,
		key: string,
		fields: { [string]: any },
		mine: { [string]: any },
		theirs: { [string]: any }
	)
		local copy = table.clone(mine)
		for field, value in fields do
			copy[field] = if value == Client.null then nil else value
		end
		table.insert(conflicts, {
			entry = {
				key = key,
				listId = listId,
				fields = table.clone(fields),
				item = copy,
				at = os.time(),
				rev = 0,
				version = theirs.version,
			},
			mine = {
				text = if fields.text ~= nil then tostring(fields.text) else nil,
				notes = if fields.notes == Client.null
					then ""
					else if fields.notes ~= nil then tostring(fields.notes) else nil,
			},
			theirs = table.clone(theirs),
		})
		saveQueue()
		publish()
	end

	function Offline.forget(key: string): boolean
		local entry, index = find(key)
		if not entry or not index then
			return false
		end
		if not acknowledgeRecovery(entry) then
			return false
		end
		table.remove(entries, index)
		saveQueue()
		publish()
		return entry.add == true
	end

	local function applyEntry(item: { [string]: any }, entry: Entry): { [string]: any }
		local copy = table.clone(item)
		for field, value in entry.fields do
			copy[field] = if value == Client.null then nil else value
		end
		if entry.fields.assigneeIds then
			copy.assigneeId = entry.fields.assigneeIds[1]
		end
		if entry.done ~= nil then
			copy.done = entry.done
		end
		if entry.move then
			copy.position = entry.item.position
			if entry.move.section ~= nil then
				copy.section = if entry.move.section == "" then nil else entry.move.section
			end
		end
		copy.waiting = true
		copy.pending = nil
		return copy
	end

	function Offline.overlay(detail: any): any
		if type(detail) ~= "table" or type(detail.list) ~= "table" then
			return detail
		end
		local listId = detail.list.id
		local mine = {}
		for _, entry in entries do
			if entry.listId == listId then
				table.insert(mine, entry)
			end
		end
		if #mine == 0 then
			return detail
		end
		local copy = table.clone(detail)
		copy.items = table.clone(detail.items)
		for _, entry in mine do
			local index = nil
			for i, item in copy.items do
				if item.id == entry.key then
					index = i
					break
				end
			end
			if index then
				copy.items[index] = applyEntry(copy.items[index], entry)
			else
				local item = table.clone(entry.item)
				item.waiting = true
				item.pending = nil
				table.insert(copy.items, item)
			end
		end
		table.sort(copy.items, function(a, b)
			return a.position < b.position
		end)
		return copy
	end

	local function saveCache()
		cacheSerial += 1
		local serial = cacheSerial
		local started = generation
		task.delay(2, function()
			if started ~= generation or serial ~= cacheSerial or userId <= 0 then
				return
			end
			if not Offline.enabled() then
				return
			end
			local ok, encoded = pcall(HttpService.JSONEncode, HttpService, cache)
			while ok and #encoded > Offline.maxCacheBytes and #cache.lists > 1 do
				table.remove(cache.lists)
				ok, encoded = pcall(HttpService.JSONEncode, HttpService, cache)
			end
			if ok then
				Auth.setSetting(cacheSetting(), cache)
			end
		end)
	end

	local function stored(detail: any): any
		local copy = table.clone(detail)
		copy.presence = {}
		copy.items = {}
		for _, item in detail.items do
			if string.sub(item.id, 1, 5) ~= "temp:" then
				local plain = clean(item)
				for _, entry in entries do
					if entry.key == item.id then
						plain = clean(entry.item)
						plain.id = item.id
						break
					end
				end
				table.insert(copy.items, plain)
			end
		end
		return copy
	end

	function Offline.rememberDetail(detail: any)
		if not Offline.enabled() or type(detail) ~= "table" or type(detail.list) ~= "table" then
			return
		end
		local id = detail.list.id
		for index, entry in cache.lists do
			if entry.id == id then
				table.remove(cache.lists, index)
				break
			end
		end
		table.insert(cache.lists, 1, { id = id, detail = stored(detail), at = os.time() })
		while #cache.lists > Offline.maxLists do
			table.remove(cache.lists)
		end
		saveCache()
	end

	function Offline.rememberHome(home: any)
		if not Offline.enabled() or type(home) ~= "table" then
			return
		end
		cache.home = home
		saveCache()
	end

	function Offline.cachedDetail(listId: string): any?
		for _, entry in cache.lists do
			if entry.id == listId then
				return entry.detail
			end
		end
		return nil
	end

	function Offline.cachedHome(): any?
		return cache.home
	end

	function Offline.savedCount(): number
		return #cache.lists
	end

	function Offline.clearCache()
		cacheSerial += 1
		cache = { lists = {} }
		if userId > 0 then
			Auth.setSetting(cacheSetting(), nil)
		end
	end

	function Offline.discard()
		entries, conflicts = {}, {}
		saveQueue()
		Offline.clearCache()
		publish()
	end

	function Offline.pause()
		-- Stop syncing on sign out, but keep the drafts.
		generation += 1
		paused = true
		syncing = false
		for _, entry in entries do
			if entry.state ~= "attention" then
				entry.state = "paused"
				entry.message = "Sign in to the original account to continue this saved draft."
			end
		end
		saveQueue()
		publish()
	end

	function Offline.conflictList(): { Conflict }
		return conflicts
	end

	function Offline.retryStorage()
		saveQueue()
		publish()
	end

	function Offline.attentionList(): { Entry }
		local result = {}
		for _, entry in entries do
			if entry.state == "attention" or entry.state == "paused" then
				table.insert(result, entry)
			end
		end
		for _, entry in recoveries do
			table.insert(result, entry)
		end
		return result
	end

	function Offline.retry(entry: Entry)
		local recovery = table.find(recoveries, entry)
		if recovery then
			if Offline.full() or find(entry.key) then
				entry.message =
					"Resolve the pending draft for this task in this window first. Your recovered copy is still retained."
				publish()
				return
			end
			local adopted = table.clone(entry)
			adopted.fields, adopted.item = table.clone(entry.fields), table.clone(entry.item)
			adopted.move = if entry.move then table.clone(entry.move) else nil
			adopted.state, adopted.message, adopted.retryAt = nil, nil, nil
			table.insert(entries, adopted)
			if not saveQueue() then
				table.remove(entries, #entries)
				entry.message =
					"Studio could not save the recovered copy. Keep the original session closed and copy the draft before retrying."
				publish()
				return
			end
			table.remove(recoveries, recovery)
			entry = adopted
		end
		if not table.find(entries, entry) then
			return
		end
		entry.state, entry.message, entry.retryAt = nil, nil, nil
		if not saveQueue() then
			entry.state = "attention"
			entry.message = "Studio could not save this draft. Keep Studio open and copy it before trying again."
		end
		publish()
		Offline.flush()
	end

	local idMap: { [string]: string } = {}

	local function mapped(id: string?): string?
		if not id then
			return nil
		end
		local real = idMap[id] or id
		return if string.sub(real, 1, 5) == "temp:" then nil else real
	end

	local function sameText(a: any, b: any): boolean
		local x = if a == Client.null or a == nil then "" else tostring(a)
		local y = if b == nil then "" else tostring(b)
		return x == y
	end

	local function sameValue(a: any, b: any): boolean
		if a == Client.null then
			a = nil
		end
		if b == Client.null then
			b = nil
		end
		if type(a) == "table" and type(b) == "table" then
			return HttpService:JSONEncode(a) == HttpService:JSONEncode(b)
		end
		return a == b
	end

	local function failure(result: Result, started: number): (string, any, string?)
		if started ~= generation or not Client.isResultCurrent(result) then
			return "context", nil, nil
		end
		if result.ok then
			return "ok", result.data.item, nil
		end
		if result.error.status == 401 or result.error.code == "unauthorized" then
			return "paused", nil, "Sign in to the original account to resume this draft."
		end
		if Client.unreachable(result) or result.error.status == 429 or result.error.status >= 500 then
			return "retry", nil, result.error.message
		end
		return "attention", nil, result.error.message
	end

	-- Mark a field saved only if it still matches what we sent. Keep edits made
	-- during the request queued, and use the returned ID for the next step.
	local function acknowledge(entry: Entry, submitted: Entry, item: any, step: string, started: number): boolean
		if started ~= generation then
			return false
		end
		entry.createdId = item.id
		idMap[entry.key] = item.id
		for _, queued in entries do
			if queued.move and (queued.move.aboveId == entry.key or queued.move.belowId == entry.key) then
				local move = table.clone(queued.move)
				if move.aboveId == entry.key then
					move.aboveId = item.id
				end
				if move.belowId == entry.key then
					move.belowId = item.id
				end
				queued.move = move
			end
		end
		entry.version = item.version
		if step == "fields" or step == "create" then
			for field, value in submitted.fields do
				local current = entry.fields[field]
				local equal = sameValue(current, value) and (step ~= "create" or sameValue(value, item[field]))
				if equal then
					entry.fields[field] = nil
				end
			end
			if entry.done == submitted.done then
				entry.done, entry.doneFrom = nil, nil
			end
		elseif step == "done" and entry.done == submitted.done then
			entry.done, entry.doneFrom = nil, nil
		elseif step == "move" and entry.move == submitted.move then
			entry.move = nil
		end
		if step == "create" and (entry.fields.text ~= nil or entry.fields.notes ~= nil) then
			-- Teammates may have edited this task since it was created. Keep
			-- the original values so recovery can detect those changes.
			entry.version = 1
		end
		return saveQueue()
	end

	local function send(entry: Entry): (string, any, string?)
		local started = generation
		local submitted = table.clone(entry)
		submitted.fields = table.clone(entry.fields)
		local item: any = nil
		local remade = false
		local function checked(result: Result): (string, any, string?)
			if started == generation and not result.ok and type(result.error.body) == "table" then
				local retryMs = result.error.body.retryAfterMs
				if type(retryMs) == "number" and retryMs == retryMs and retryMs > 0 then
					entry.retryAt = os.time() + math.ceil(math.min(retryMs, 86_400_000) / 1000)
				end
			end
			return failure(result, started)
		end
		local key = entry.createdId or mapped(entry.key) or entry.key
		if entry.add and not entry.createdId then
			local payload = table.clone(submitted.fields)
			payload.requestKey = entry.requestKey
			local result = Client.addItem(entry.listId, payload)
			local outcome, _, message = checked(result)
			if outcome ~= "ok" then
				return outcome, nil, message
			end
			if result.ok and result.data.deleted then
				return "attention", nil, "The task created by this draft was deleted. Your draft is retained."
			end
			item = if result.ok then result.data.item else nil
			key = item.id
			-- Save the new ID first. Checking off or moving the task needs
			-- another request, and either one could fail.
			local created = table.clone(submitted)
			created.done = nil
			if not acknowledge(entry, created, item, "create", started) then
				return "attention",
					item,
					"The task was created, but its local checkpoint could not be saved. Keep Studio open."
			end
			-- This may be the result of an earlier create whose response was lost.
			-- Keep its ID, but still send any later edits missing from the result.
			for field, value in submitted.fields do
				if sameValue(value, item[field]) then
					submitted.fields[field] = nil
				end
			end
			submitted.version = 1
		end
		local payload: { [string]: any } = table.clone(submitted.fields)
		if submitted.done ~= nil then
			payload.done = submitted.done
		end
		if next(payload) ~= nil then
			if submitted.version ~= nil and (payload.text ~= nil or payload.notes ~= nil) then
				payload.version = submitted.version
			end
			local result = Client.updateItem(key, payload)
			if started ~= generation or not Client.isResultCurrent(result) then
				return "context", nil, nil
			end
			if
				not result.ok
				and result.error.code == "conflict"
				and type(result.error.body) == "table"
				and type(result.error.body.item) == "table"
			then
				local theirs = result.error.body.item
				local mineMatches = (payload.text == nil or sameText(payload.text, theirs.text))
					and (payload.notes == nil or sameText(payload.notes, theirs.notes))
				if mineMatches then
					-- still send their version, so we don't overwrite a newer edit
					payload.version = theirs.version
					result = Client.updateItem(key, payload)
				else
					local copy = table.clone(submitted)
					copy.key, copy.version = key, theirs.version
					table.insert(conflicts, {
						entry = copy,
						mine = {
							text = if payload.text ~= nil then tostring(payload.text) else nil,
							notes = if payload.notes == Client.null then "" else payload.notes,
						},
						theirs = theirs,
					})
					return "conflict", theirs, nil
				end
			end
			if not result.ok and result.error.code == "not_found" then
				-- The server checks list access again. Save the recreated task
				-- under its own ID before checking it off or moving it.
				if not entry.remakeKey then
					entry.remakeKey = newKey()
					saveQueue()
				end
				local replacement: { [string]: any } = { requestKey = entry.remakeKey }
				for _, field in itemFields do
					local value = submitted.item[field]
					if value ~= nil and value ~= Client.null then
						replacement[field] = value
					end
				end
				local recreated = Client.addItem(entry.listId, replacement)
				local outcome, _, message = checked(recreated)
				if outcome ~= "ok" then
					return outcome, nil, message
				end
				if recreated.ok and recreated.data.deleted then
					return "attention", nil, "The recovered task was deleted. Your draft is retained."
				end
				item = if recreated.ok then recreated.data.item else nil
				key, remade = item.id, true
				entry.createdId = key
				idMap[entry.key] = key
				if not saveQueue() then
					return "attention",
						item,
						"The recovered task needs a local checkpoint. Keep Studio open and copy the draft."
				end
				payload.version = item.version
				result = Client.updateItem(key, payload)
			end
			local outcome, after, message = checked(result)
			if outcome ~= "ok" then
				return outcome, nil, message
			end
			item = after
			if not acknowledge(entry, submitted, item, "fields", started) then
				return "attention",
					item,
					"The change was accepted, but its local checkpoint could not be saved. Keep Studio open."
			end
		end
		local move = submitted.move
		if move then
			local above, below = mapped(move.aboveId), mapped(move.belowId)
			-- Save the destination draft's server ID before moving this task.
			if (move.aboveId and not above) or (move.belowId and not below) then
				return "retry", item, "Waiting for another queued task before placing this task."
			end
			local result: Result?
			if above or below then
				result = Client.moveItem(key, above, below, move.section)
			elseif move.section ~= nil then
				result = Client.updateItem(key, { section = if move.section == "" then Client.null else move.section })
			end
			if result then
				local outcome, after, message = checked(result)
				if outcome ~= "ok" then
					return outcome, nil, message
				end
				item = after
				if not acknowledge(entry, submitted, item, "move", started) then
					return "attention",
						item,
						"The move was accepted, but its local checkpoint could not be saved. Keep Studio open."
				end
			else
				entry.move = nil
				saveQueue()
			end
		end
		return if remade then "remade" else "ok", item, nil
	end

	local function report(sent: number, lost: { string }, remade: number, conflicted: number)
		local h = hooks
		if not h then
			return
		end
		if sent > 0 then
			h.toast("success", if sent == 1 then "Synced 1 change." else string.format("Synced %d changes.", sent))
		end
		if remade > 0 then
			h.toast(
				"warning",
				if remade == 1
					then "Someone deleted a task you changed offline. I kept your version as a new task."
					else string.format(
						"Someone deleted %d tasks you changed offline. I kept your versions as new tasks.",
						remade
					)
			)
		end
		if conflicted > 0 then
			h.toast(
				"warning",
				if conflicted == 1
					then "Someone else changed a task you edited offline. Pick which version to keep."
					else string.format(
						"%d tasks you edited offline were changed by someone else. Pick which versions to keep.",
						conflicted
					)
			)
		end
		if #lost > 0 then
			h.toast(
				"error",
				(
					if #lost == 1
						then "1 draft is retained and needs attention: "
						else string.format("%d drafts are retained and need attention. ", #lost)
				) .. lost[1]
			)
		end
	end

	function Offline.flush()
		if paused or syncing or down or #entries == 0 or not Client.hasSession() then
			return
		end
		if not saveQueue() then
			for _, entry in entries do
				entry.state = "attention"
				entry.message =
					"Studio could not save pending work. Keep Studio open and copy the draft before retrying."
			end
			publish()
			return
		end
		local started = generation
		syncing = true
		publish()
		task.spawn(function()
			local sent, remade, conflicted = 0, 0, 0
			local retained: { string } = {}
			local touched: { [string]: boolean } = {}
			local processed: { [Entry]: boolean } = {}
			local ok, problem = pcall(function()
				while alive and started == generation and not down do
					local entry: Entry? = nil
					for _, candidate in entries do
						if
							not processed[candidate]
							and candidate.state ~= "attention"
							and candidate.state ~= "paused"
							and (candidate.retryAt or 0) <= os.time()
						then
							entry = candidate
							break
						end
					end
					if not entry then
						break
					end
					processed[entry] = true
					local rev, oldKey = entry.rev, entry.key
					local outcome, item, message = send(entry)
					if started ~= generation or outcome == "context" then
						return
					end
					local index = table.find(entries, entry)
					if outcome == "retry" or outcome == "paused" or outcome == "attention" then
						entry.state = if outcome == "retry" then "waiting" else outcome
						entry.message = message
						if outcome == "retry" then
							entry.retryCount = math.min((entry.retryCount or 0) + 1, 5)
							entry.retryAt = math.max(
								entry.retryAt or 0,
								os.time() + math.min(300, Offline.probeSeconds * 2 ^ ((entry.retryCount :: number) - 1))
							)
						else
							entry.retryAt = nil
						end
						if outcome ~= "retry" then
							table.insert(retained, message or "This draft needs review.")
						end
					else
						touched[entry.listId] = true
						if entry.rev == rev and index then
							if outcome == "conflict" or acknowledgeRecovery(entry) then
								table.remove(entries, index)
							else
								entry.state = "attention"
								entry.message =
									"The server accepted this draft, but Studio could not save its recovery receipt. Keep Studio open and retry."
							end
						elseif outcome == "conflict" then
							entry.state = "attention"
							entry.message = "A newer draft is retained while you review the earlier conflict."
						end
						if outcome == "ok" then
							sent += 1
						elseif outcome == "remade" then
							remade += 1
						elseif outcome == "conflict" then
							conflicted += 1
						end
					end
					saveQueue()
					publish()
					local h = hooks
					if h and item and entry.rev == rev and outcome ~= "conflict" then
						h.applied(entry.listId, oldKey, item)
					end
				end
			end)
			if started ~= generation then
				return
			end
			syncing = false
			publish()
			if not ok then
				warn("CheckpointLTC kept pending work after a sync error: " .. tostring(problem))
				table.insert(retained, "Sync stopped unexpectedly. Pending drafts have been retained.")
			end
			report(sent, retained, remade, conflicted)
			local h = hooks
			if h and next(touched) then
				h.finished(touched)
			end
		end)
	end

	function Offline.resolve(conflict: Conflict, keepMine: boolean)
		local index = table.find(conflicts, conflict)
		if not index then
			return
		end
		if not keepMine and not acknowledgeRecovery(conflict.entry) then
			return
		end
		table.remove(conflicts, index)
		if keepMine then
			local entry = conflict.entry
			entry.rev = 0
			local existing = find(entry.key)
			if existing then
				for field, value in entry.fields do
					if existing.fields[field] == nil then
						existing.fields[field] = value
					end
				end
				existing.version = entry.version
			else
				table.insert(entries, 1, entry)
			end
		end
		saveQueue()
		publish()
		if keepMine then
			Offline.flush()
		end
	end

	function Offline.start(withHooks: Hooks, onStop: (() -> ()) -> ())
		hooks = withHooks
		alive = true
		local connection = Client.reached:connect(function(reached: boolean)
			if reached then
				if down then
					down = false
					publish()
				end
				if #entries > 0 and not syncing then
					task.defer(Offline.flush)
				end
			elseif not down then
				down = true
				publish()
			end
		end)
		local probe = task.spawn(function()
			while alive do
				task.wait(Offline.probeSeconds)
				if
					alive
					and userId > 0
					and os.time() - lastRecoveryScan >= 60
					and (Offline.enabled() or #entries > 0 or #recoveries > 0)
				then
					local ok, problem = pcall(Offline.refreshRecovery)
					if not ok then
						warn("CheckpointLTC could not refresh saved draft recovery: " .. tostring(problem))
					end
				end
				if alive and Client.hasSession() and (Offline.enabled() or #entries > 0) then
					if down then
						pcall(Client.meta)
					else
						Offline.flush()
					end
				end
			end
		end)
		onStop(function()
			alive = false
			if task.cancel then
				pcall(task.cancel, probe)
			end
			connection.disconnect()
			hooks = nil
		end)
	end

	function Offline.new(dependencies: any?)
		return create(dependencies)
	end
	return Offline
end

return create(nil)
