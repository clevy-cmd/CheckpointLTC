--!strict

local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")

local Auth = require(script.Parent.Parent.Api.Auth)
local Client = require(script.Parent.Parent.Api.Client)
local Store = require(script.Parent.Store)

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
local cache: { home: any?, lists: { { id: string, detail: any, at: number } } } = { lists = {} }
local down = false
local syncing = false
local alive = true
local hooks: Hooks? = nil
local cacheSerial = 0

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
	local nextStatus = { down = down, waiting = #entries, syncing = syncing, conflicts = #conflicts }
	if
		current.down ~= nextStatus.down
		or current.waiting ~= nextStatus.waiting
		or current.syncing ~= nextStatus.syncing
		or current.conflicts ~= nextStatus.conflicts
	then
		Store.set({ offline = nextStatus })
	end
end

local function saveQueue()
	if userId > 0 then
		Auth.setSetting(queueSetting(), { entries = entries, conflicts = conflicts })
	end
end

local function clean(item: { [string]: any }): { [string]: any }
	local copy = table.clone(item)
	copy.pending = nil
	copy.waiting = nil
	return copy
end

function Offline.enabled(): boolean
	return Store.get().display.offlineMode == true and not RunService:IsRunning()
end

function Offline.isDown(): boolean
	return down
end

function Offline.unreachable(result: Result): boolean
	return Client.unreachable(result)
end

function Offline.count(): number
	return #entries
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

function Offline.load(id: number): number
	userId = id
	entries, conflicts = {}, {}
	cache = { lists = {} }
	if id <= 0 then
		publish()
		return 0
	end
	local dropped = 0
	local saved = Auth.getSetting(queueSetting())
	local cutoff = os.time() - Offline.maxAgeSeconds
	if type(saved) == "table" then
		for _, entry in (if type(saved.entries) == "table" then saved.entries else {}) :: { any } do
			if type(entry) == "table" and type(entry.key) == "string" and type(entry.listId) == "string" then
				if (tonumber(entry.at) or 0) < cutoff then
					dropped += 1
				else
					entry.fields = if type(entry.fields) == "table" then entry.fields else {}
					entry.item = if type(entry.item) == "table" then entry.item else {}
					entry.rev = tonumber(entry.rev) or 0
					table.insert(entries, entry :: Entry)
				end
			end
		end
		for _, conflict in (if type(saved.conflicts) == "table" then saved.conflicts else {}) :: { any } do
			if type(conflict) == "table" and type(conflict.entry) == "table" and type(conflict.theirs) == "table" then
				table.insert(conflicts, conflict :: Conflict)
			end
		end
	end
	if dropped > 0 then
		saveQueue()
	end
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
	saveQueue()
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
	saveQueue()
	publish()
	return true
end

function Offline.newRequestKey(): string
	return newKey()
end

function Offline.forget(key: string): boolean
	local entry, index = find(key)
	if not entry or not index then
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
	task.delay(2, function()
		if serial ~= cacheSerial or userId <= 0 then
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

function Offline.conflictList(): { Conflict }
	return conflicts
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

local function remake(entry: Entry): (string, { [string]: any }?, string?)
	local payload: { [string]: any } = {}
	for _, field in itemFields do
		local value = entry.item[field]
		if value ~= nil and value ~= Client.null then
			payload[field] = value
		end
	end
	if not entry.remakeKey then
		entry.remakeKey = newKey()
		saveQueue()
	end
	payload.requestKey = entry.remakeKey
	local result = Client.addItem(entry.listId, payload)
	if not result.ok then
		if Client.unreachable(result) then
			return "offline", nil, nil
		end
		return "drop", nil, result.error.message
	end
	local item = result.data.item
	if entry.item.done then
		local ticked = Client.updateItem(item.id, { done = true })
		if ticked.ok then
			item = ticked.data.item
		end
	end
	return "remade", item, nil
end

local function sendMove(entry: Entry, key: string, item: any): (string, any)
	local move = entry.move
	if not move then
		return "ok", item
	end
	local above, below = mapped(move.aboveId), mapped(move.belowId)
	local result: Result
	if above or below then
		result = Client.moveItem(key, above, below, move.section)
	elseif move.section ~= nil then
		result = Client.updateItem(key, { section = if move.section == "" then Client.null else move.section })
	else
		return "ok", item
	end
	if result.ok then
		return "ok", result.data.item
	elseif Client.unreachable(result) then
		return "offline", item
	end
	return "ok", item
end

local function send(entry: Entry): (string, any, string?)
	if entry.add then
		local payload: { [string]: any } = {}
		for field, value in entry.fields do
			if value ~= Client.null then
				payload[field] = value
			end
		end
		payload.requestKey = entry.requestKey
		local result = Client.addItem(entry.listId, payload)
		if not result.ok then
			if Client.unreachable(result) then
				return "offline", nil, nil
			end
			return "drop", nil, result.error.message
		end
		local item = result.data.item
		idMap[entry.key] = item.id
		if result.data.deleted then
			return "ok", nil, nil
		end
		if entry.done then
			local ticked = Client.updateItem(item.id, { done = true })
			if ticked.ok then
				item = ticked.data.item
			elseif Client.unreachable(ticked) then
				return "offline", nil, nil
			end
		end
		local moved, after = sendMove(entry, item.id, item)
		if moved == "offline" then
			return "offline", nil, nil
		end
		return "ok", after, nil
	end

	local key = mapped(entry.key) or entry.key
	local item: any = nil
	local payload: { [string]: any } = table.clone(entry.fields)
	if entry.done ~= nil then
		payload.done = entry.done
	end
	if next(payload) ~= nil then
		local checked = entry.version ~= nil and (payload.text ~= nil or payload.notes ~= nil)
		if checked then
			payload.version = entry.version
		end
		local result = Client.updateItem(key, payload)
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
				payload.version = nil
				result = Client.updateItem(key, payload)
			else
				local copy = table.clone(entry)
				copy.key = key
				copy.version = theirs.version
				table.insert(conflicts, {
					entry = copy,
					mine = {
						text = if payload.text ~= nil and payload.text ~= Client.null then payload.text else nil,
						notes = if payload.notes ~= nil and payload.notes ~= Client.null then payload.notes else nil,
					},
					theirs = theirs,
				})
				return "conflict", theirs, nil
			end
		end
		if not result.ok then
			if Client.unreachable(result) then
				return "offline", nil, nil
			elseif result.error.code == "not_found" then
				return remake(entry)
			end
			return "drop", nil, result.error.message
		end
		item = result.data.item
	end
	local moved, after = sendMove(entry, key, item)
	if moved == "offline" then
		return "offline", nil, nil
	end
	return "ok", after, nil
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
					then "1 change could not be saved: "
					else string.format("%d changes could not be saved. ", #lost)
			) .. lost[1]
		)
	end
end

function Offline.flush()
	if syncing or down or #entries == 0 or not Client.hasSession() then
		return
	end
	syncing = true
	publish()
	task.spawn(function()
		local sent, remade, conflicted = 0, 0, 0
		local lost: { string } = {}
		local touched: { [string]: boolean } = {}
		while alive and #entries > 0 and not down do
			local entry = entries[1]
			local rev = entry.rev
			local outcome, item, message = send(entry)
			if outcome == "offline" then
				down = true
				break
			end
			touched[entry.listId] = true
			local oldKey = entry.key
			local index = table.find(entries, entry)
			if entry.rev ~= rev and (outcome == "ok" or outcome == "remade") and item then
				entry.add = nil
				entry.requestKey = nil
				entry.remakeKey = nil
				entry.key = item.id
				entry.version = item.version
				entry.doneFrom = nil
				if index and index > 1 then
					table.remove(entries, index)
					table.insert(entries, entry)
				end
			elseif index then
				table.remove(entries, index)
			end
			if outcome == "ok" then
				sent += 1
			elseif outcome == "remade" then
				remade += 1
			elseif outcome == "conflict" then
				conflicted += 1
			elseif outcome == "drop" then
				table.insert(lost, message or "the server refused it.")
			end
			saveQueue()
			publish()
			local h = hooks
			if h then
				h.applied(entry.listId, oldKey, if outcome == "conflict" then nil else item)
			end
		end
		syncing = false
		idMap = {}
		publish()
		report(sent, lost, remade, conflicted)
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
	task.spawn(function()
		while alive do
			task.wait(Offline.probeSeconds)
			if alive and down and Client.hasSession() and (Offline.enabled() or #entries > 0) then
				Client.meta()
			end
		end
	end)
	onStop(function()
		alive = false
		connection.disconnect()
		hooks = nil
	end)
end

return Offline
