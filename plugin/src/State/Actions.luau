--!strict

local Auth = require(script.Parent.Parent.Api.Auth)
local Client = require(script.Parent.Parent.Api.Client)
local Config = require(script.Parent.Parent.Config)
local Debounce = require(script.Parent.Parent.Core.Debounce)
local Deletions = require(script.Parent.Deletions)
local Offline = require(script.Parent.Offline)
local Preferences = require(script.Parent.Preferences)
local PendingRequests = require(script.Parent.PendingRequests)
local RequestRunner = require(script.Parent.RequestRunner)
local LocalClient = require(script.Parent.Parent.Api.LocalClient)
local LocalWorkspace = require(script.Parent.LocalWorkspace)
local Consolidation = require(script.Parent.Consolidation)
local Reconciliation = require(script.Parent.Reconciliation)
local Signal = require(script.Parent.Parent.Core.Signal)
local Store = require(script.Parent.Store)
local Time = require(script.Parent.Parent.Core.Time)

type Detail = Store.Detail
type Item = Store.Item
type Result = Client.Result

export type ToastKind = "info" | "success" | "error" | "warning"
export type ToastAction = { label: string, run: () -> () }

local Actions = {}

Actions.retryConnection = Client.retryConnection

Actions.toasted = Signal.new() :: Signal.Signal<ToastKind, string, ToastAction?>
Actions.contentChanged = Signal.new() :: Signal.Signal<>
Actions.onlineRequired = Signal.new() :: Signal.Signal<string>

local localWorkspace: any = nil
local consolidation: any = nil

function Actions.requireOnline(feature: string): boolean
	if Client.isLocal() then
		Actions.onlineRequired:fire(feature)
		return false
	end
	return true
end

local onlinePrompt = Client.onlineRequired:connect(function(message)
	Actions.onlineRequired:fire(message)
end)
local localStatus = Client.localChanged:connect(function(status)
	local state = Store.get()
	if state.localStorageWarning ~= status.storageWarning or state.localConflicts ~= #status.conflicts then
		Store.set({ localStorageWarning = status.storageWarning, localConflicts = #status.conflicts })
	end
end)

local alive = true
-- Remember the account now. If this runs after a new login, do not send
-- the old click as the new account.
local function captureContext(): () -> boolean
	local epoch = Client.generation()
	return function()
		return alive and epoch == Client.generation()
	end
end

local function resultCurrent(result: Result): boolean
	return alive and Client.isResultCurrent(result)
end

local function runCurrent(key: string, work: () -> (), cooldown: number?): boolean
	local current = captureContext()
	return Debounce.run(key, function()
		if current() then
			work()
		end
	end, cooldown)
end

local function spawnCurrent(work: (...any) -> (), ...: any)
	local current, args = captureContext(), table.pack(...)
	return task.spawn(function()
		if current() then
			work(table.unpack(args, 1, args.n))
		end
	end)
end

local function delayCurrent(seconds: number, work: () -> ())
	local current = captureContext()
	return task.delay(seconds, function()
		if current() then
			work()
		end
	end)
end
local HttpService = game:GetService("HttpService")
local pendingItems: { [string]: boolean } = {}
local doneBefore: { [string]: boolean } = {}
local doneSerial: { [string]: number } = {}
local assignBefore: { [string]: { number } } = {}
local assignSerial: { [string]: number } = {}
local autoBefore: { [string]: { number } } = {}
local autoSerial: { [string]: number } = {}
local deletions = Deletions.new()
local navigation = 0
local observedList = Store.get().listId
local navigationConnection = Store.changed:connect(function(state)
	if state.listId ~= observedList then
		observedList = state.listId
		navigation += 1
	end
end)
local readSequence = 0
local appliedReads: { [string]: number } = {}
local function nextRead(): number
	readSequence += 1
	return readSequence
end
local function acceptRead(key: string, sequence: number): boolean
	if sequence < (appliedReads[key] or 0) then
		return false
	end
	appliedReads[key] = sequence
	return true
end

function Actions.toast(kind: ToastKind, text: string, action: ToastAction?)
	if alive then
		Actions.toasted:fire(kind, text, action)
	end
end

local function errorMessage(result: Result): string
	return if result.ok == false then result.error.message else ""
end

local function errorCode(result: Result): string
	return if result.ok == false then result.error.code else ""
end

local function signOutLocally(patch: { [string]: any }?)
	Offline.pause()
	table.clear(pendingItems)
	table.clear(doneBefore)
	table.clear(doneSerial)
	table.clear(assignBefore)
	table.clear(assignSerial)
	table.clear(autoBefore)
	table.clear(autoSerial)
	Debounce.reset()
	local userId = Store.get().userId
	Auth.saveKey(userId, nil)
	Client.setSession(userId, nil)
	local reset: { [string]: any } = {
		mode = "online",
		localPending = false,
		localConflicts = 0,
		names = {},
		phase = "signedOut",
		home = nil,
		detail = nil,
		listId = nil,
		view = "empty",
		drawerItemId = nil,
		me = nil,
		pendingRequests = 0,
		requestStorageWarning = false,
	}
	for key, value in patch or {} do
		reset[key] = value
	end
	Store.set(reset)
	if Config.localWorkspaces then
		Auth.setSetting("workspaceMode", nil)
	end
	Store.clear(
		"busyMessage",
		"home",
		"detail",
		"listId",
		"drawerItemId",
		"me",
		"comments",
		"myTasks",
		"searchResults",
		"trash",
		"notifications",
		"activity",
		"reports",
		"sessions",
		"gameKeys",
		"newGameKey",
		"todoResults",
		"consolidation"
	)
end

local function handleCommonFailure(result: Result): boolean
	if not resultCurrent(result) then
		return true
	end
	local code = errorCode(result)
	if code == "online_required" then
		return true
	end
	if code == "unauthorized" then
		signOutLocally()
		Actions.toast("error", "Your sign in expired. Log in with Roblox again to continue.")
		return true
	elseif code == "licence_required" then
		signOutLocally({ needsPurchase = true })
		Actions.toast("error", errorMessage(result))
		return true
	elseif code == "banned" then
		signOutLocally({ banned = true })
		Actions.toast("error", errorMessage(result))
		return true
	elseif code == "upgrade_required" then
		Actions.toast("warning", errorMessage(result))
		return true
	end
	return false
end

local function fail(result: Result)
	if handleCommonFailure(result) then
		return
	end
	if errorCode(result) == "local_storage" and Client.isLocal() then
		Actions.toast("warning", errorMessage(result))
		Actions.refreshHome(true)
		local listId = Store.get().listId
		if listId then
			Actions.loadDetail(listId, true)
		end
		return
	end
	if Offline.enabled() and Offline.unreachable(result) then
		Actions.toast(
			"warning",
			"That needs a connection. Tasks you add, edit, tick or move still save on this computer and sync when you're back."
		)
		return
	end
	Actions.toast("error", errorMessage(result))
end

Actions.fail = fail

local function redraw()
	Actions.contentChanged:fire()
end

local function changed()
	Store.set({ lastChangeAt = os.clock() })
	redraw()
end

local function rememberPeople(people: { any }?)
	if not people or #people == 0 then
		return
	end
	local names = table.clone(Store.get().names)
	for _, person in people do
		if type(person) == "table" and type(person.userId) == "number" and person.name then
			names[person.userId] = { userId = person.userId, name = person.name, displayName = person.displayName }
		end
	end
	Store.set({ names = names })
end

function Actions.resolveNames(ids: { number })
	if Client.isLocal() then
		return
	end
	local missing = {}
	local names = Store.get().names
	for _, id in ids do
		if id > 0 and not names[id] and not table.find(missing, id) then
			table.insert(missing, id)
		end
	end
	if #missing == 0 then
		return
	end
	spawnCurrent(function()
		local result = Client.usersByIds(missing)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			rememberPeople(result.data.users)
		end
	end)
end

function Actions.assigneesOf(item: any): { number }
	if type(item.assigneeIds) == "table" then
		return item.assigneeIds
	end
	return if item.assigneeId then { item.assigneeId } else {}
end

function Actions.isAssigned(item: any, userId: number): boolean
	return table.find(Actions.assigneesOf(item), userId) ~= nil
end

local function cloneDetail(detail: Detail): Detail
	local copy = table.clone(detail)
	copy.items = table.clone(detail.items)
	return copy
end

local function counted(detail: Detail): Detail
	local done = 0
	for _, item in detail.items do
		if item.done then
			done += 1
		end
	end
	local copy = table.clone(detail)
	copy.list = table.clone(detail.list)
	copy.list.itemCount = #detail.items
	copy.list.doneCount = done
	return copy
end

local function findItemIndex(detail: Detail, itemId: string): number?
	for index, item in detail.items do
		if item.id == itemId then
			return index
		end
	end
	return nil
end

local function patchItem(listId: string, itemId: string, change: (Item) -> Item?)
	local state = Store.get()
	if state.listId ~= listId or not state.detail then
		return
	end
	local detail = cloneDetail(state.detail)
	local index = findItemIndex(detail, itemId)
	if not index then
		return
	end
	local updated = change(table.clone(detail.items[index]))
	if updated then
		if updated.version < detail.items[index].version then
			return
		end
		detail.items[index] = updated
	else
		table.remove(detail.items, index)
	end
	Store.set({ detail = counted(detail) })
end

local function sortItems(items: { Item })
	table.sort(items, function(a, b)
		return a.position < b.position
	end)
end

local function mergeDetail(incoming: Detail): Detail
	local current = Store.get().detail
	if current and current.list.id ~= incoming.list.id then
		current = nil
	end
	local merged = table.clone(incoming)
	merged.items = {}
	for _, item in incoming.items do
		if not deletions.hidden(item.id, incoming.list.id, Client.generation()) then
			local localIndex = if current and pendingItems[item.id] then findItemIndex(current, item.id) else nil
			table.insert(merged.items, if current and localIndex then current.items[localIndex] else item)
		end
	end
	for _, item in if current then current.items else {} do
		if string.sub(item.id, 1, 5) == "temp:" then
			table.insert(merged.items, item)
		end
	end
	return merged
end

local function syncOpenComments()
	local state = Store.get()
	local comments = state.comments
	local detail = state.detail
	if not comments or comments.loading or not detail or comments.itemId ~= state.drawerItemId then
		return
	end
	for _, item in detail.items do
		if item.id == comments.itemId then
			if item.commentCount ~= nil and item.commentCount ~= #comments.list then
				Actions.loadComments(item.id, true)
			end
			return
		end
	end
end

local function applyDetail(data: any, readStarted: number?): boolean
	if type(data) ~= "table" or type(data.list) ~= "table" or Store.get().listId ~= data.list.id then
		return false
	end
	local current = Store.get().detail
	if
		current
		and current.list.id == data.list.id
		and type(data.revision) == "number"
		and data.revision < (current.revision or 0)
	then
		return false
	end
	if
		type(data.revision) ~= "number"
		or not deletions.observe(data.list.id, data.revision, Client.generation(), readStarted)
	then
		return false
	end
	local detail = Offline.overlay(mergeDetail(data :: Detail)) :: Detail
	sortItems(detail.items)
	Offline.rememberDetail(detail)
	if Config.localWorkspaces and not Client.isLocal() and localWorkspace and detail.role == "owner" then
		local saved = localWorkspace.capture(data, Store.get().userId)
		if not saved then
			Store.set({ localStorageWarning = true })
		end
	end
	rememberPeople(data.people)
	local ids = table.clone(detail.list.autoAssignees or {})
	for _, item in detail.items do
		for _, userId in Actions.assigneesOf(item) do
			table.insert(ids, userId)
		end
	end
	Actions.resolveNames(ids)
	Store.set({ detail = counted(detail), detailLoading = false })
	Store.clear("detailError")
	redraw()
	syncOpenComments()
	return true
end

local function applyDelta(data: any, readStarted: number?)
	local state = Store.get()
	local detail = state.detail
	if not detail then
		return
	end
	if
		type(data.revision) ~= "number"
		or data.revision < (detail.revision or 0)
		or not deletions.observe(detail.list.id, data.revision, Client.generation(), readStarted)
	then
		return
	end
	local copy = cloneDetail(detail)
	copy.revision = data.revision
	copy.role = data.role
	if type(data.presence) == "table" then
		copy.presence = data.presence
	end
	for _, removed in data.removed or {} do
		local index = findItemIndex(copy, removed)
		if index and not pendingItems[removed] then
			table.remove(copy.items, index)
		end
	end
	for _, item in data.items or {} do
		if not pendingItems[item.id] and not deletions.hidden(item.id, detail.list.id, Client.generation()) then
			local index = findItemIndex(copy, item.id)
			if index then
				copy.items[index] = item
			else
				table.insert(copy.items, item)
			end
		end
	end
	copy = Offline.overlay(copy)
	sortItems(copy.items)
	Store.set({ detail = counted(copy) })
	Offline.rememberDetail(copy)
	redraw()
	syncOpenComments()
end

local function presenceKey(people: { any }?): string
	local parts = {}
	for _, person in people or {} do
		table.insert(parts, tostring(person.userId) .. ":" .. tostring(person.itemId))
	end
	table.sort(parts)
	return table.concat(parts, ",")
end

local function applyPresence(listId: string, people: any)
	local detail = Store.get().detail
	if type(people) ~= "table" or not detail or detail.list.id ~= listId then
		return
	end
	if presenceKey(detail.presence) == presenceKey(people) then
		return
	end
	local copy = table.clone(detail)
	copy.presence = people
	Store.set({ detail = copy })
	redraw()
end

local function applyNotifications(data: any, sequence: number)
	if not acceptRead("notifications", sequence) then
		return
	end
	Store.set({ notifications = { list = data.notifications, unread = data.unread } })
	local ids = {}
	for _, n in data.notifications do
		table.insert(ids, n.actorId)
	end
	Actions.resolveNames(ids)
end

local function markSeen(listId: string, revision: number)
	spawnCurrent(function()
		Client.markSeen(listId, revision)
	end)
end

function Actions.loadMe()
	runCurrent("loadMe", function()
		local result = Client.me()
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Store.set({ me = result.data, environment = result.data.environment or "production" })
			Actions.refreshSavedRequests()
			if result.data.uploadWarningAccepted ~= nil then
				local prefs = table.clone(Store.get().prefs)
				prefs.uploadWarningAccepted = result.data.uploadWarningAccepted
				Store.set({ prefs = prefs })
			end
		end
	end, 0)
end

local preferences = Preferences.new({
	changed = changed,
	failed = fail,
	warning = function(message: string)
		Actions.toast("warning", message)
	end,
})

local pendingRequests = PendingRequests.new({
	changed = function(count: number, storageWarning: boolean)
		local state = Store.get()
		if state.pendingRequests ~= count or state.requestStorageWarning ~= storageWarning then
			Store.set({ pendingRequests = count, requestStorageWarning = storageWarning })
		end
	end,
})
local requestRunner = RequestRunner.new(pendingRequests)
local lastRequestScan = 0

function Actions.refreshSavedRequests(force: boolean?)
	if Client.isLocal() then
		return
	end
	if Store.get().phase ~= "ready" or not force and os.clock() - lastRequestScan < 60 then
		return
	end
	lastRequestScan = os.clock()
	pendingRequests.load()
end

function Actions.savedRequests(): { any }
	return pendingRequests.list()
end

function Actions.dismissSavedRequest(entry: any)
	if pendingRequests.dismiss(entry) then
		requestRunner.forget(entry.id)
		Actions.toast("info", "Dismissed on this computer. This does not cancel work already accepted by the server.")
	end
end

function Actions.supplySavedRequestFile(entry: any, file: any): boolean
	if entry.userId ~= Store.get().userId then
		return false
	end
	local ok, problem = requestRunner.supplyFile(entry, file)
	if not ok then
		Actions.toast("warning", problem or "Choose the original file.")
	end
	return ok
end

function Actions.loadPreferences()
	preferences.load()
end

function Actions.setPreference(key: string, value: any)
	if Client.isLocal() then
		local result = Client.savePreferences({ [key] = value })
		if result.ok then
			local prefs = table.clone(Store.get().prefs)
			prefs[key] = value
			Store.set({ prefs = prefs })
			changed()
		else
			fail(result)
		end
		return
	end
	preferences.set(key, value)
end

local displayKey = "display"
local maxFolded = 400
local taskLineChoices = { 0, 1, 2, 3, 5 }

local function saveDisplay(display: Store.Display)
	Auth.setSetting(displayKey, {
		taskLines = display.taskLines,
		folded = display.folded,
		selectLinked = display.selectLinked,
		offlineMode = display.offlineMode,
	})
end

function Actions.loadDisplay()
	local saved = Auth.getSetting(displayKey)
	local display = table.clone(Store.get().display)
	display.folded = {}
	if type(saved) == "table" then
		if table.find(taskLineChoices, saved.taskLines) then
			display.taskLines = saved.taskLines
		end
		if type(saved.selectLinked) == "boolean" then
			display.selectLinked = saved.selectLinked
		end
		if type(saved.offlineMode) == "boolean" then
			display.offlineMode = saved.offlineMode
		end
		if type(saved.folded) == "table" then
			for key, value in saved.folded do
				if type(key) == "string" and type(value) == "boolean" then
					display.folded[key] = value
				end
			end
		end
	end
	Store.set({ display = display })
end

function Actions.setDisplay(key: string, value: any)
	if key == "offlineMode" and not Actions.requireOnline("Online recovery settings") then
		return
	end
	local display = table.clone(Store.get().display) :: any
	display[key] = value
	Store.set({ display = display })
	if key ~= "panelMode" and key ~= "layer" then
		saveDisplay(display)
	end
	if key == "offlineMode" then
		if value then
			local state = Store.get()
			Offline.rememberHome(state.home)
			Offline.rememberDetail(state.detail)
		else
			Offline.clearCache()
		end
	end
	changed()
end

function Actions.isFolded(key: string, default: boolean?): boolean
	local value = Store.get().display.folded[key]
	if value == nil then
		return default == true
	end
	return value
end

function Actions.setFolded(keys: { string }, folded: boolean, default: boolean?)
	local display = table.clone(Store.get().display)
	local nextFolded = table.clone(display.folded)
	for _, key in keys do
		nextFolded[key] = if folded == (default == true) then nil else folded
	end
	local count = 0
	for _ in nextFolded do
		count += 1
	end
	if count > maxFolded then
		local kept = {}
		for _, key in keys do
			kept[key] = nextFolded[key]
		end
		nextFolded = kept
	end
	display.folded = nextFolded
	Store.set({ display = display })
	saveDisplay(display)
	changed()
end

function Actions.refreshHome(silent: boolean?)
	runCurrent("refreshHome", function()
		local sequence = nextRead()
		local result = Client.home()
		if not resultCurrent(result) then
			return
		end
		if not alive then
			return
		end
		if result.ok then
			if not acceptRead("home", sequence) then
				return
			end
			Store.clear("homeError")
			Store.set({ home = result.data })
			Offline.rememberHome(result.data)
			redraw()
		elseif Offline.enabled() and Offline.unreachable(result) and Offline.cachedHome() then
			if Store.get().home == nil then
				Store.clear("homeError")
				Store.set({ home = Offline.cachedHome() })
				redraw()
			end
		elseif not handleCommonFailure(result) then
			if Store.get().home == nil then
				Store.set({ homeError = errorMessage(result) })
			elseif not silent then
				Actions.toast("error", errorMessage(result))
			end
		end
	end, 0)
end

local function loadMeta()
	local result = Client.meta()
	if not resultCurrent(result) then
		return
	end
	if not alive or not result.ok or type(result.data) ~= "table" then
		return
	end
	Store.set({
		paid = result.data.paid == true,
		storeUrl = if type(result.data.storeUrl) == "string" and result.data.storeUrl ~= ""
			then result.data.storeUrl
			else nil,
		environment = result.data.environment or "production",
	})
	local latest = tostring(result.data.latestPluginVersion or "")
	local function parts(version: string): { number }
		local out = {}
		for piece in string.gmatch(version, "%d+") do
			table.insert(out, tonumber(piece) :: number)
		end
		return out
	end
	local a, b = parts(Config.version), parts(latest)
	for index = 1, math.max(#a, #b) do
		local x, y = a[index] or 0, b[index] or 0
		if x ~= y then
			if x < y then
				Store.set({ updateVersion = latest })
			end
			return
		end
	end
end

local panelOpen = false
local lastListWaiting: string? = nil

local stopOffline: (() -> ())? = nil

local function startOffline(userId: number)
	if not stopOffline then
		Offline.start({
			applied = function(listId: string, key: string, item: { [string]: any }?)
				if not item then
					return
				end
				patchItem(listId, key, function()
					return item :: any
				end)
				if key ~= item.id and Store.get().drawerItemId == key then
					Store.set({ drawerItemId = item.id })
				end
				changed()
			end,
			finished = function(lists: { [string]: boolean })
				local listId = Store.get().listId
				if listId and lists[listId] then
					Actions.loadDetail(listId, true)
				end
				Actions.refreshHome(true)
			end,
			toast = function(kind: string, text: string)
				Actions.toast(kind :: ToastKind, text)
			end,
		}, function(stop)
			stopOffline = stop
		end)
	end
	local dropped = Offline.load(userId)
	if dropped > 0 then
		Actions.toast(
			"warning",
			if dropped == 1
				then "1 older draft has been retained for recovery. It will not be sent automatically."
				else string.format(
					"%d older drafts have been retained for recovery. They will not be sent automatically.",
					dropped
				)
		)
	end
end

function Actions.syncNow()
	Client.retryConnection()
	if Offline.isDown() then
		spawnCurrent(Client.meta)
	else
		Offline.flush()
	end
end

function Actions.offlineConflicts(): { Offline.Conflict }
	return Offline.conflictList()
end

function Actions.offlineDrafts(): { Offline.Entry }
	return Offline.attentionList()
end

function Actions.retryOfflineDraft(entry: Offline.Entry)
	Client.retryConnection()
	Offline.retry(entry)
end

function Actions.retryOfflineSave()
	Offline.retryStorage()
end

function Actions.resolveConflict(conflict: Offline.Conflict, keepMine: boolean)
	Offline.resolve(conflict, keepMine)
	if not keepMine then
		local listId = Store.get().listId
		if listId == conflict.entry.listId then
			Actions.loadDetail(listId, true)
		end
	end
end

function Actions.offlineSavedLists(): number
	return Offline.savedCount()
end

local function afterSignIn()
	Store.set({ phase = "ready", needsPurchase = false, mode = "online" })
	if Config.localWorkspaces then
		local userId = Store.get().userId
		localWorkspace = LocalWorkspace.new(tostring(userId))
		Auth.setSetting("workspaceMode", "online")
		spawnCurrent(loadMeta)
		delayCurrent(0.2, Actions.prepareLocalAccount)
	end
	Actions.refreshSavedRequests(true)
	startOffline(Store.get().userId)
	delayCurrent(1, Offline.flush)
	Actions.loadSeenDue()
	Actions.loadPreferences()
	Actions.loadMe()
	Actions.refreshHome()
	Actions.loadNotifications()
	Actions.loadMyTasks()
	local last = Auth.getSetting(Config.settingKeys.lastListPrefix .. tostring(Store.get().userId))
	if type(last) == "string" and last ~= "" and string.sub(last, 1, 11) ~= "local-list:" then
		if panelOpen then
			Actions.openList(last)
		else
			lastListWaiting = last
		end
	end
end

function Actions.setPanelOpen(open: boolean)
	panelOpen = open
	local waiting = lastListWaiting
	if open and waiting then
		lastListWaiting = nil
		local state = Store.get()
		if state.phase == "ready" and state.listId == nil then
			Actions.openList(waiting)
		end
	end
end

function Actions.boot()
	local userId = Auth.currentUserId()
	Store.set({ userId = userId })
	Actions.loadDisplay()
	if not Config.localWorkspaces then
		spawnCurrent(loadMeta)
	elseif Auth.getSetting("workspaceMode") == "local" then
		Actions.useLocally()
		return
	end
	if userId <= 0 then
		Store.set({ phase = "signedOut" })
		return
	end
	local key = Auth.loadKey(userId)
	if not key then
		Store.set({ phase = "signedOut" })
		return
	end
	Client.setSession(userId, key)
	afterSignIn()
end

local loginAttempt = 0

function Actions.useLocally()
	if not Config.localWorkspaces then
		return
	end
	loginAttempt += 1
	Offline.pause()
	Debounce.reset()
	local userId = Auth.currentUserId()
	local scope = if userId > 0 then tostring(userId) else "guest"
	localWorkspace = LocalWorkspace.new(scope)
	Client.setLocal(LocalClient.new(localWorkspace, userId))
	local saved = localWorkspace.read()
	local prefs = table.clone(Store.defaultPrefs)
	for key, value in saved.prefs do
		prefs[key] = value
	end
	Store.clear(
		"login",
		"busyMessage",
		"home",
		"detail",
		"listId",
		"drawerItemId",
		"me",
		"homeError",
		"detailError",
		"consolidation",
		"comments",
		"myTasks",
		"searchResults",
		"trash",
		"notifications",
		"activity",
		"reports",
		"sessions",
		"gameKeys",
		"newGameKey",
		"todoResults",
		"labelFilter"
	)
	Store.set({
		phase = "ready",
		mode = "local",
		userId = userId,
		view = "empty",
		prefs = prefs,
		environment = "local",
		needsPurchase = false,
		pendingRequests = 0,
		requestStorageWarning = false,
		localStorageWarning = localWorkspace.warning(),
		localConflicts = #saved.conflicts,
		localPending = false,
		searchQuery = "",
		freshNotifications = {},
		notificationSelected = {},
		seenDue = {},
		names = {},
		offline = { down = false, waiting = 0, syncing = false, conflicts = 0, attention = 0 },
	})
	if not Auth.setSetting("workspaceMode", "local") then
		Actions.toast("warning", "Studio could not save your startup choice. Your local workspace is still available.")
	end
	Actions.refreshHome()
	Actions.loadMe()
	local last = Auth.getSetting("localLastList:" .. scope)
	if type(last) == "string" then
		local destination = Client.resolveLocalListId(last)
		for _, list in saved.lists do
			if list.id == destination and not list.deleted and not list.purged and not list.localOnly then
				Actions.openList(destination)
				break
			end
		end
	end
end

function Actions.localBackup(): string?
	if not localWorkspace then
		return nil
	end
	local ok, contents = pcall(localWorkspace.export)
	if not ok then
		Actions.toast("warning", "The recovery copy could not be prepared. Keep this window open.")
		return nil
	end
	return contents
end

function Actions.retryLocalSave()
	if not localWorkspace then
		return
	end
	local saved, problem = localWorkspace.commit("save", nil, nil, {})
	Store.set({ localStorageWarning = localWorkspace.warning() })
	if not saved then
		Actions.toast("warning", problem or "Studio could not confirm saving.")
	end
	Actions.refresh(false)
	Store.set({ localConflicts = #localWorkspace.read().conflicts })
end

function Actions.localConflicts(): { any }
	return if localWorkspace then localWorkspace.read().conflicts else {}
end

function Actions.resolveLocalConflict(issue: any, keepOther: boolean)
	if not localWorkspace then
		return
	end
	localWorkspace.refresh()
	local reviewed = nil
	for _, current in localWorkspace.read().conflicts do
		if current.id == issue.id then
			reviewed = current
		end
	end
	if not reviewed or not Reconciliation.equal(reviewed, issue) then
		Actions.toast("info", "The saved changes changed again. Review the current versions before choosing.")
		Store.set({ localConflicts = #localWorkspace.read().conflicts })
		return
	end
	local value = if keepOther then issue.localValue else issue.online
	local saved, problem
	if issue.field then
		saved, problem =
			localWorkspace.commit("resolve", issue.listId, issue.itemId, { [issue.field] = value }, issue.id)
	else
		saved, problem = localWorkspace.commit("resolveSnapshot", issue.listId, nil, { list = value }, issue.id)
	end
	if not saved then
		Actions.toast("warning", problem or "This choice could not be saved.")
		return
	end
	Actions.refresh(false)
	Store.set({ localConflicts = #localWorkspace.read().conflicts })
end

function Actions.prepareLocalAccount(cacheOnly: boolean?)
	if not Config.localWorkspaces or not Client.hasSession() or not localWorkspace then
		return
	end
	local account = Client.me()
	if not resultCurrent(account) or not account.ok or account.data.userId ~= Store.get().userId then
		return
	end
	local userId = account.data.userId
	local guest = LocalWorkspace.new("guest")
	local guestData = guest.read()
	if #guestData.lists > 0 and (not guestData.accountId or guestData.accountId == userId) then
		local claimed = guestData.accountId == userId or guest.commit("claim", nil, nil, { accountId = userId })
		if claimed then
			local adopted = localWorkspace.adopt(guest.read(), userId)
			if not adopted then
				Store.set({ localStorageWarning = true })
				return
			end
		end
	end
	local dirty = false
	for _, list in localWorkspace.read().lists do
		if list.localOnly or list.aliasOf then
			continue
		end
		dirty = dirty or list.dirty or not list.remoteId
		for _, item in list.items do
			dirty = dirty or (not item.localOnly and item.dirty)
		end
	end
	Store.set({ localPending = dirty == true })
	if dirty and not cacheOnly then
		Actions.reviewConsolidation()
		return
	end
	local home = Client.home()
	if not resultCurrent(home) or not home.ok then
		return
	end
	for _, summary in home.data.mine do
		if summary.role ~= "owner" then
			continue
		end
		local result = Client.getList(summary.id)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			local saved = localWorkspace.capture(result.data, userId)
			if not saved then
				Store.set({ localStorageWarning = true })
				return
			end
		end
	end
end

function Actions.reviewConsolidation()
	if not Config.localWorkspaces or not Client.hasSession() or not localWorkspace then
		return
	end
	local recovery = Store.get().offline
	if recovery.waiting > 0 or recovery.syncing or recovery.conflicts > 0 or recovery.attention > 0 then
		Actions.toast("info", "Finish reviewing your saved recovery work before consolidating local lists.")
		return
	end
	consolidation = Consolidation.new(localWorkspace, function(status)
		Store.set({
			consolidation = status,
			localConflicts = #localWorkspace.read().conflicts,
			localStorageWarning = localWorkspace.warning(),
		})
		if status.stage == "complete" then
			Store.set({ localPending = false })
			Actions.refreshHome(true)
			spawnCurrent(function()
				Actions.prepareLocalAccount(true)
			end)
		end
	end)
	Store.set({ view = "consolidation" })
	spawnCurrent(consolidation.prepare)
end

function Actions.chooseConsolidation(choice: string, reviewed: any?)
	if consolidation then
		consolidation.choose(choice, reviewed)
	end
end

function Actions.applyConsolidation()
	if consolidation then
		spawnCurrent(consolidation.apply)
	end
end

function Actions.pauseConsolidation()
	if consolidation then
		consolidation.pause()
	end
end

local loginRequestBusy = false
local function loginRequest(request: () -> Result): Result
	loginRequestBusy = true
	local ok, result = pcall(request)
	loginRequestBusy = false
	if not ok then
		error(result)
	end
	return result
end

function Actions.startLogin()
	Client.retryConnection()
	if loginRequestBusy then
		return
	end
	runCurrent("login", function()
		loginAttempt += 1
		local attempt = loginAttempt
		local userId = Auth.currentUserId()
		Store.set({ userId = userId })
		if userId <= 0 then
			Actions.toast("error", "Sign in to Roblox Studio first.")
			return
		end
		if Config.quickLogin then
			local result = loginRequest(function()
				return Client.testRegister(userId)
			end)
			if attempt ~= loginAttempt or not resultCurrent(result) then
				return
			end
			if result.ok then
				Auth.saveKey(userId, result.data.key)
				Client.setSession(userId, result.data.key)
				afterSignIn()
			else
				fail(result)
			end
			return
		end
		Store.set({ busyMessage = "Starting" })
		local result = loginRequest(function()
			return Client.loginStart(userId)
		end)
		if attempt ~= loginAttempt or not resultCurrent(result) then
			return
		end
		if not alive then
			return
		end
		Store.clear("busyMessage")
		if not result.ok then
			fail(result)
			return
		end
		local data = result.data
		Store.set({ phase = "login", login = { code = data.code, url = data.url } })
		while alive and attempt == loginAttempt do
			task.wait(data.pollSeconds)
			if not alive or attempt ~= loginAttempt then
				return
			end
			local poll = loginRequest(function()
				return Client.loginPoll(data.code, data.pollToken)
			end)
			if not resultCurrent(poll) or attempt ~= loginAttempt then
				return
			end
			if poll.ok and poll.data.status == "done" then
				if poll.data.userId ~= userId then
					Store.clear("login")
					Store.set({ phase = "signedOut" })
					Actions.toast(
						"error",
						"The sign-in response did not match this Roblox account. Start sign-in again."
					)
					return
				end
				Auth.saveKey(userId, poll.data.key)
				Client.setSession(userId, poll.data.key)
				Store.clear("login")
				afterSignIn()
				return
			elseif not poll.ok and poll.error.code ~= "network" and poll.error.code ~= "rate_limited" then
				Store.clear("login")
				Store.set({ phase = "signedOut" })
				fail(poll)
				return
			end
		end
	end)
end

function Actions.cancelLogin()
	loginAttempt += 1
	Store.clear("login", "busyMessage")
	Store.set({ phase = if Client.isLocal() then "ready" else "signedOut" })
end

function Actions.signOut()
	local epoch = Client.generation()
	spawnCurrent(function()
		if epoch ~= Client.generation() then
			return
		end
		local result = Client.signOutHere()
		if not resultCurrent(result) then
			return
		end
		signOutLocally()
		Actions.toast("info", "Signed out on this computer.")
	end)
end

function Actions.showView(view: Store.View)
	if
		(view == "people" or view == "inbox" or view == "activity" or view == "notifications")
		and not Actions.requireOnline(view)
	then
		return
	end
	Store.set({ view = view, sidebarOpen = false })
	Store.clear("drawerItemId")
	if view == "myTasks" then
		Actions.loadMyTasks()
	elseif view == "notifications" then
		local counts = Actions.notificationCounts(Store.get())
		local tab = "mentions"
		for _, id in { "fix", "due", "mentions", "shared", "updates" } do
			if counts[id] > 0 then
				tab = id
				break
			end
		end
		Store.set({ notificationTab = tab, notificationSelected = {} })
		Actions.loadMyTasks()
	elseif view == "trash" then
		Actions.loadTrash()
	elseif view == "settings" then
		Actions.loadMe()
		if not Client.isLocal() then
			Actions.loadSessions()
		end
	elseif view == "inbox" then
		Actions.loadReports()
	elseif view == "activity" then
		Actions.loadActivity()
	end
	changed()
end

function Actions.openSettings(tab: Store.SettingsTab?)
	local target = tab or Store.get().settingsTab
	if
		(target == "ai" or target == "devices" or target == "support" or target == "plan")
		and not Actions.requireOnline(target)
	then
		return
	end
	Store.set({ settingsTab = tab or Store.get().settingsTab })
	Actions.showView("settings")
end

function Actions.toggleSidebar(open: boolean?)
	Store.set({ sidebarOpen = if open == nil then not Store.get().sidebarOpen else open })
end

function Actions.setLabelFilter(label: string?)
	if label then
		Store.set({ labelFilter = label })
	else
		Store.clear("labelFilter")
	end
	changed()
end

function Actions.loadDetail(listId: string, quiet: boolean?)
	local startedNavigation = navigation
	runCurrent("detail:" .. listId, function()
		if startedNavigation ~= navigation then
			return
		end
		if not quiet then
			Store.set({ detailLoading = Store.get().detail == nil or (Store.get().detail :: any).list.id ~= listId })
		end
		local function fromCache(): boolean
			local cached = Offline.cachedDetail(listId)
			if not cached then
				return false
			end
			return applyDetail(table.clone(cached))
		end
		if Offline.enabled() and Offline.isDown() then
			if not fromCache() then
				Store.set({
					detailLoading = false,
					detailError = "You're offline, and this list isn't saved on this computer yet. It opens once you're back online.",
				})
			end
			return
		end
		local readStarted = deletions.readStarted(Client.generation())
		local result = Client.getList(listId)
		if not resultCurrent(result) then
			return
		end
		if startedNavigation ~= navigation then
			-- Switching A -> B -> A can reuse this read key. Release it and fetch
			-- again, even if the old response said we no longer had access.
			if Store.get().listId == listId then
				delayCurrent(0, function()
					Actions.loadDetail(listId, quiet)
				end)
			end
			return
		end
		if not alive or Store.get().listId ~= listId then
			return
		end
		if not result.ok and Offline.enabled() and Offline.unreachable(result) and fromCache() then
			return
		end
		if result.ok then
			applyDetail(result.data, readStarted)
			markSeen(listId, result.data.revision)
		elseif result.error.code == "not_found" then
			Store.set({ detailLoading = false, view = "empty" })
			Store.clear("listId", "detail")
			Auth.setSetting(Config.settingKeys.lastListPrefix .. tostring(Store.get().userId), "")
			Actions.toast("warning", result.error.message)
			Actions.refreshHome(true)
		elseif not handleCommonFailure(result) then
			Store.set({ detailLoading = false, detailError = result.error.message })
		end
	end, 0)
end

function Actions.openList(listId: string)
	if Client.isLocal() then
		listId = Client.resolveLocalListId(listId)
	end
	local state = Store.get()
	if state.listId ~= listId then
		Store.set({ listId = listId, detailLoading = true, view = "list", sidebarOpen = false })
		Store.clear("detail", "drawerItemId", "detailError")
	else
		Store.set({ view = "list", sidebarOpen = false })
	end
	Auth.setSetting(
		if Client.isLocal()
			then "localLastList:" .. (if state.userId > 0 then tostring(state.userId) else "guest")
			else Config.settingKeys.lastListPrefix .. tostring(state.userId),
		listId
	)
	Actions.loadDetail(listId)
	changed()
end

local function applyChanges(listId: string, detail: Detail, data: any, readStarted: number?)
	local current = Store.get().detail
	if
		Store.get().listId ~= listId
		or not current
		or current.list.id ~= listId
		or type(data.revision) ~= "number"
		or data.revision < (current.revision or 0)
		or not deletions.observe(listId, data.revision, Client.generation(), readStarted)
	then
		return
	end
	if data.mode == "none" then
		if
			type(data.revision) ~= "number"
			or not deletions.observe(listId, data.revision, Client.generation(), readStarted)
		then
			return
		end
		applyPresence(listId, data.presence)
		return
	elseif data.mode == "delta" then
		applyDelta(data, readStarted)
	else
		applyDetail(data, readStarted)
	end
	if data.othersChanged == false then
		return
	end
	Store.set({ lastChangeAt = os.clock() })
	local prefs = Store.get().prefs
	if prefs.notifyChanges and Store.get().view ~= "list" and data.othersChanged == true then
		Actions.toast("info", "Someone changed " .. detail.list.title .. ".")
	end
	markSeen(listId, data.revision)
end

function Actions.syncDetail()
	local startedNavigation = navigation
	local state = Store.get()
	local detail = state.detail
	local listId = state.listId
	if not detail or not listId then
		return
	end
	runCurrent("sync:" .. listId, function()
		local readStarted = deletions.readStarted(Client.generation())
		local result = Client.changes(listId, detail.revision)
		if not resultCurrent(result) then
			return
		end
		if startedNavigation ~= navigation or Store.get().listId ~= listId then
			return
		end
		if not result.ok then
			if result.error.code == "not_found" then
				Actions.loadDetail(listId, true)
			end
			return
		end
		applyChanges(listId, detail, result.data, readStarted)
	end, 0)
end

export type RefreshOptions = { presence: { [string]: any }?, background: boolean? }

local pollSupported = true

function Actions.pollSupported(): boolean
	return pollSupported
end

local function legacyRefresh(silent: boolean?, background: boolean?)
	Actions.refreshHome(silent)
	if not background then
		Actions.syncDetail()
	end
	Actions.loadNotifications()
end

local function pollNow(silent: boolean?, options: RefreshOptions)
	runCurrent("poll", function()
		local startedNavigation = navigation
		local sequence = nextRead()
		local state = Store.get()
		local listId = if options.background then nil else state.listId
		local detail = state.detail
		local body: { [string]: any } = {}
		if listId then
			body.listId = listId
			if detail and detail.list.id == listId then
				body.since = detail.revision
			else
				detail = nil
			end
			body.presence = options.presence
		end
		local readStarted = deletions.readStarted(Client.generation())
		local result = Client.poll(body)
		if not resultCurrent(result) then
			return
		end
		if not alive then
			return
		end
		if not result.ok then
			if result.error.status == 404 and result.error.code == "not_found" then
				pollSupported = false
				legacyRefresh(silent, options.background)
			elseif Offline.enabled() and Offline.unreachable(result) then
				if Store.get().home == nil and Offline.cachedHome() then
					Store.clear("homeError")
					Store.set({ home = Offline.cachedHome() })
					redraw()
				end
			elseif not handleCommonFailure(result) then
				if Store.get().home == nil then
					Store.set({ homeError = errorMessage(result) })
				elseif not silent then
					Actions.toast("error", errorMessage(result))
				end
			end
			return
		end
		local data = result.data
		if acceptRead("home", sequence) then
			Store.clear("homeError")
			Store.set({ home = data.home })
			Offline.rememberHome(data.home)
		end
		applyNotifications(data.notifications, sequence)
		redraw()
		local changes = data.changes
		if
			startedNavigation ~= navigation
			or not listId
			or not detail
			or type(changes) ~= "table"
			or Store.get().listId ~= listId
		then
			return
		end
		if type(changes.error) == "table" then
			if changes.error.code == "not_found" then
				Actions.loadDetail(listId, true)
			end
		else
			applyChanges(listId, detail, changes, readStarted)
		end
	end, 0)
end

function Actions.refresh(silent: boolean?, options: RefreshOptions?): boolean
	if not silent then
		Client.retryConnection()
	end
	if Store.get().phase ~= "ready" then
		return false
	end
	local settings = options or {}
	if not settings.background then
		Store.set({ refreshing = not silent })
	end
	local polling = pollSupported
	if polling then
		pollNow(silent, settings)
	else
		legacyRefresh(silent, settings.background)
	end
	if not settings.background then
		local view = Store.get().view
		if view == "myTasks" then
			Actions.loadMyTasks()
		elseif view == "inbox" then
			Actions.loadReports()
		end
		delayCurrent(0.6, function()
			Store.set({ refreshing = false })
		end)
	end
	return polling
end

local function currentDetail(): (string?, Detail?)
	local state = Store.get()
	return state.listId, state.detail
end

function Actions.openDrawer(itemId: string?)
	if itemId then
		Store.set({ drawerItemId = itemId })
		Actions.loadComments(itemId)
	else
		Store.clear("drawerItemId", "comments")
	end
	changed()
end

local function markWaiting(listId: string, itemId: string)
	local queued = Offline.has(itemId)
	patchItem(listId, itemId, function(item)
		item.pending = nil
		item.waiting = if queued then true else nil
		return item
	end)
end

local function queueFullToast()
	Actions.toast(
		"warning",
		string.format(
			"%d changes are already waiting on this computer. Get back online so they can sync before making more.",
			Offline.maxChanges
		)
	)
end

local function currentItem(listId: string, itemId: string): Item?
	local detail = Store.get().detail
	if not detail or detail.list.id ~= listId then
		return nil
	end
	local index = findItemIndex(detail, itemId)
	return if index then detail.items[index] else nil
end

local function queueChange(listId: string, itemId: string, change: Offline.Change): boolean
	local item = currentItem(listId, itemId)
	if not item then
		return false
	end
	if not Offline.record(listId, itemId, item :: any, change) then
		return false
	end
	pendingItems[itemId] = nil
	markWaiting(listId, itemId)
	changed()
	return true
end

local function canQueue(itemId: string): boolean
	return string.sub(itemId, 1, 5) ~= "temp:" or Offline.has(itemId)
end

function Actions.addItem(text: string, fields: { [string]: any }?)
	local listId, detail = currentDetail()
	if not listId or not detail then
		return
	end
	local trimmed = string.gsub(text, "^%s+", "")
	trimmed = string.gsub(trimmed, "%s+$", "")
	if trimmed == "" then
		return
	end
	local maxLength = Store.limit("itemMaxLength", Config.fallbackLimits.itemMaxLength)
	if utf8.len(trimmed) and (utf8.len(trimmed) :: number) > maxLength then
		Actions.toast("error", string.format("Tasks can be up to %d characters.", maxLength))
		return
	end
	local tempId = "temp:" .. string.lower(HttpService:GenerateGUID(false):gsub("-", ""))
	local last = detail.items[#detail.items]
	local assignees = if fields and fields.assigneeIds then fields.assigneeIds else detail.list.autoAssignees or {}
	local optimistic: Item = {
		id = tempId,
		text = trimmed,
		done = false,
		position = if last then last.position + 1 else 1,
		version = 0,
		priority = if fields and fields.priority then fields.priority else 0,
		section = if fields then fields.section else nil,
		label = if fields then fields.label else nil,
		dueAt = if fields then fields.dueAt else nil,
		link = if fields then fields.link else nil,
		assigneeIds = assignees,
		assigneeId = assignees[1],
		pending = true,
	}
	local copy = cloneDetail(detail)
	local payload: { [string]: any } = { text = trimmed }
	for key, value in fields or {} do
		payload[key] = value
	end
	if Offline.enabled() then
		payload.requestKey = Offline.newRequestKey()
	end
	if Offline.enabled() and Offline.isDown() then
		if Offline.full() then
			queueFullToast()
			return
		end
		optimistic.pending = nil
		optimistic.waiting = true
		Offline.recordAdd(listId, tempId, optimistic :: any, payload)
		table.insert(copy.items, optimistic)
		Store.set({ detail = counted(copy) })
		changed()
		return tempId
	end
	table.insert(copy.items, optimistic)
	Store.set({ detail = counted(copy) })
	changed()
	spawnCurrent(function()
		local result = Client.addItem(listId, payload)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			patchItem(listId, tempId, function()
				return result.data.item
			end)
			changed()
		elseif Offline.enabled() and Offline.unreachable(result) and not Offline.full() then
			local item = currentItem(listId, tempId)
			Offline.recordAdd(listId, tempId, (item or optimistic) :: any, payload)
			markWaiting(listId, tempId)
			changed()
		else
			patchItem(listId, tempId, function()
				return nil
			end)
			changed()
			fail(result)
		end
	end)
	return tempId
end

function Actions.toggleDone(itemId: string)
	local listId, detail = currentDetail()
	if not listId or not detail or not canQueue(itemId) then
		return
	end
	local index = findItemIndex(detail, itemId)
	if not index then
		return
	end
	local target = not detail.items[index].done
	if doneBefore[itemId] == nil then
		doneBefore[itemId] = not target
	end
	local serial = (doneSerial[itemId] or 0) + 1
	doneSerial[itemId] = serial
	pendingItems[itemId] = true
	patchItem(listId, itemId, function(item)
		item.done = target
		item.pending = true
		return item
	end)
	changed()
	delayCurrent(Config.interaction.debounceSeconds, function()
		if doneSerial[itemId] ~= serial then
			return
		end
		local before = doneBefore[itemId]
		doneBefore[itemId] = nil
		if Offline.queueFirst(itemId) then
			if not queueChange(listId, itemId, { done = target, doneFrom = before }) then
				pendingItems[itemId] = nil
				patchItem(listId, itemId, function(item)
					item.done = before
					item.pending = nil
					return item
				end)
				changed()
				queueFullToast()
			end
			return
		end
		if before == target then
			pendingItems[itemId] = nil
			patchItem(listId, itemId, function(item)
				item.pending = nil
				return item
			end)
			changed()
			return
		end
		local result = Client.updateItem(itemId, { done = target })
		if not resultCurrent(result) then
			return
		end
		if doneSerial[itemId] ~= serial then
			if not result.ok then
				fail(result)
			end
			return
		end
		if
			not result.ok
			and Offline.enabled()
			and Offline.unreachable(result)
			and queueChange(listId, itemId, { done = target, doneFrom = before })
		then
			return
		end
		pendingItems[itemId] = nil
		if result.ok then
			patchItem(listId, itemId, function()
				return result.data.item
			end)
		else
			patchItem(listId, itemId, function(item)
				item.done = before
				item.pending = nil
				return item
			end)
			fail(result)
		end
		changed()
	end)
end

function Actions.updateItem(itemId: string, fields: { [string]: any }, message: string?, editorBase: Item?)
	local listId, detail = currentDetail()
	if not listId or not detail or not canQueue(itemId) then
		return
	end
	local index = findItemIndex(detail, itemId)
	if not index then
		return
	end
	local before = table.clone(detail.items[index])
	if fields.assigneeIds then
		assignSerial[itemId] = (assignSerial[itemId] or 0) + 1
		assignBefore[itemId] = nil
	end
	local payload = table.clone(fields)
	if editorBase and (fields.text ~= nil or fields.notes ~= nil) then
		for _, field in { "text", "notes" } do
			if fields[field] ~= nil then
				local base = (editorBase :: any)[field]
				local current = (before :: any)[field]
				local requested = if fields[field] == Client.null then nil else fields[field]
				if (base or "") ~= (current or "") and (requested or "") ~= (current or "") then
					Offline.keepConflict(listId, itemId, fields, editorBase :: any, before :: any)
					Actions.toast(
						"warning",
						"Someone changed this text while you were editing. Your draft has been kept; choose which version to use."
					)
					return
				end
			end
		end
	end
	if payload.text ~= nil or payload.notes ~= nil then
		payload.version = before.version
	end
	pendingItems[itemId] = true
	patchItem(listId, itemId, function(item)
		for key, value in fields do
			(item :: any)[key] = if value == Client.null then nil else value
		end
		if fields.assigneeIds then
			item.assigneeId = fields.assigneeIds[1]
		end
		item.pending = true
		return item
	end)
	changed()
	local change: Offline.Change = { fields = table.clone(fields), version = before.version }
	if Offline.queueFirst(itemId) then
		if not queueChange(listId, itemId, change) then
			pendingItems[itemId] = nil
			patchItem(listId, itemId, function()
				return before
			end)
			changed()
			queueFullToast()
		end
		return
	end
	spawnCurrent(function()
		local result = Client.updateItem(itemId, payload)
		if not resultCurrent(result) then
			return
		end
		if
			not result.ok
			and Offline.enabled()
			and Offline.unreachable(result)
			and queueChange(listId, itemId, change)
		then
			return
		end
		pendingItems[itemId] = nil
		if result.ok then
			if editorBase and (result.data.item.version or 0) >= (editorBase.version or 0) then
				for field in fields do
					(editorBase :: any)[field] = result.data.item[field]
				end
				editorBase.version = result.data.item.version
			end
			patchItem(listId, itemId, function()
				return result.data.item
			end)
			if message then
				Actions.toast("success", message)
			end
		elseif result.error.code == "conflict" and type(result.error.body) == "table" and result.error.body.item then
			Offline.keepConflict(listId, itemId, fields, before :: any, result.error.body.item)
			patchItem(listId, itemId, function()
				return result.error.body.item
			end)
			Actions.toast("warning", "Someone else changed this task first. Your draft has been kept for comparison.")
		else
			patchItem(listId, itemId, function()
				return before
			end)
			fail(result)
		end
		changed()
	end)
end

function Actions.toggleAssignee(itemId: string, userId: number)
	local listId, detail = currentDetail()
	if not listId or not detail or not canQueue(itemId) then
		return
	end
	local index = findItemIndex(detail, itemId)
	if not index then
		return
	end
	local current = Actions.assigneesOf(detail.items[index])
	local nextIds = table.clone(current)
	local at = table.find(nextIds, userId)
	if at then
		table.remove(nextIds, at)
	else
		local max = Store.limit("assigneesPerItem", 10)
		if #nextIds >= max then
			Actions.toast("warning", string.format("A task can have up to %d people.", max))
			return
		end
		table.insert(nextIds, userId)
	end
	if not assignBefore[itemId] then
		assignBefore[itemId] = table.clone(current)
	end
	local serial = (assignSerial[itemId] or 0) + 1
	assignSerial[itemId] = serial
	pendingItems[itemId] = true
	patchItem(listId, itemId, function(item)
		item.assigneeIds = nextIds
		item.assigneeId = nextIds[1]
		item.pending = true
		return item
	end)
	changed()
	delayCurrent(Config.interaction.debounceSeconds, function()
		if assignSerial[itemId] ~= serial then
			return
		end
		local before = assignBefore[itemId] or {}
		assignBefore[itemId] = nil
		local change: Offline.Change = { fields = { assigneeIds = nextIds } }
		if Offline.queueFirst(itemId) then
			if not queueChange(listId, itemId, change) then
				pendingItems[itemId] = nil
				patchItem(listId, itemId, function(item)
					item.assigneeIds = before
					item.assigneeId = before[1]
					item.pending = nil
					return item
				end)
				changed()
				queueFullToast()
			end
			return
		end
		local result = Client.updateItem(itemId, { assigneeIds = nextIds })
		if not resultCurrent(result) then
			return
		end
		if assignSerial[itemId] ~= serial then
			if not result.ok then
				fail(result)
			end
			return
		end
		if
			not result.ok
			and Offline.enabled()
			and Offline.unreachable(result)
			and queueChange(listId, itemId, change)
		then
			return
		end
		pendingItems[itemId] = nil
		if result.ok then
			patchItem(listId, itemId, function()
				return result.data.item
			end)
		else
			patchItem(listId, itemId, function(item)
				item.assigneeIds = before
				item.assigneeId = before[1]
				item.pending = nil
				return item
			end)
			fail(result)
		end
		changed()
	end)
end

function Actions.splitItem(itemId: string, parts: { string })
	local startedNavigation = navigation
	local listId, detail = currentDetail()
	if not listId or not detail or string.sub(itemId, 1, 5) == "temp:" then
		return
	end
	local index = findItemIndex(detail, itemId)
	if not index then
		return
	end
	local version = detail.items[index].version
	runCurrent("split:" .. itemId, function()
		local result = Client.splitItem(itemId, parts, version)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			if startedNavigation == navigation then
				applyDetail(result.data)
			elseif Store.get().listId == listId then
				Actions.loadDetail(listId, true)
			end
			Actions.toast("success", string.format("Split into %d tasks.", #parts), {
				label = "Undo",
				run = Actions.undo,
			})
		elseif result.error.code == "conflict" and type(result.error.body) == "table" and result.error.body.item then
			patchItem(listId, itemId, function()
				return result.error.body.item
			end)
			changed()
			Actions.toast(
				"warning",
				"Someone else changed this task first. I loaded their version, try the split again."
			)
		else
			fail(result)
		end
	end)
end

function Actions.deleteItem(itemId: string)
	local listId, detail = currentDetail()
	if not listId or not detail then
		return
	end
	local index = findItemIndex(detail, itemId)
	if not index then
		return
	end
	local removed = detail.items[index]
	if Offline.has(itemId) and string.sub(itemId, 1, 5) == "temp:" then
		Offline.forget(itemId)
		patchItem(listId, itemId, function()
			return nil
		end)
		if Store.get().drawerItemId == itemId then
			Store.clear("drawerItemId")
		end
		changed()
		Actions.toast("info", "Task removed. It never reached the server, so it isn't in the trash.")
		return
	end
	if string.sub(itemId, 1, 5) == "temp:" then
		return
	end
	if Offline.enabled() and Offline.isDown() then
		Actions.toast("warning", "Deleting needs a connection. Try again when you're back online.")
		return
	end
	local deletion = deletions.begin(itemId, listId, Client.generation())
	patchItem(listId, itemId, function()
		return nil
	end)
	if Store.get().drawerItemId == itemId then
		Store.clear("drawerItemId")
	end
	changed()
	spawnCurrent(function()
		if deletion.epoch ~= Client.generation() then
			return
		end
		local result = Client.deleteItem(itemId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			deletions.acknowledge(deletion, result.data.revision, Client.generation())
			Offline.forget(itemId)
			Actions.loadDetail(listId, true)
			Actions.toast("info", "Task moved to the trash.", {
				label = "Undo",
				run = function()
					Actions.restoreItem(itemId)
				end,
			})
		elseif Offline.unreachable(result) or result.error.status >= 500 then
			deletions.acknowledge(deletion, nil, Client.generation())
			Actions.loadDetail(listId, true)
			Actions.toast(
				"warning",
				"The deletion could not be confirmed. I will check the current list when the connection returns."
			)
		else
			if not deletions.reject(deletion, Client.generation()) then
				return
			end
			local current = Store.get().detail
			if current and Store.get().listId == listId then
				local copy = cloneDetail(current)
				if not findItemIndex(copy, itemId) then
					table.insert(copy.items, removed)
				end
				sortItems(copy.items)
				Store.set({ detail = counted(copy) })
				changed()
			end
			fail(result)
		end
	end)
end

function Actions.restoreItem(itemId: string)
	spawnCurrent(function()
		local result = Client.restoreItem(itemId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			deletions.clear(itemId, Client.generation())
			Actions.toast("success", "Task restored.")
			local listId = Store.get().listId
			if listId then
				Actions.loadDetail(listId, true)
			end
			if Store.get().view == "trash" then
				Actions.loadTrash()
			end
		else
			fail(result)
		end
	end)
end

function Actions.moveItem(itemId: string, aboveId: string?, belowId: string?, section: string?)
	local listId, detail = currentDetail()
	if not listId or not detail then
		return
	end
	local copy = cloneDetail(detail)
	local index = findItemIndex(copy, itemId)
	if not index then
		return
	end
	local item = table.clone(copy.items[index])
	local function positionOf(id: string?): number?
		if not id then
			return nil
		end
		local i = findItemIndex(copy, id)
		return if i then copy.items[i].position else nil
	end
	local above, below = positionOf(aboveId), positionOf(belowId)
	if above and below then
		item.position = (above + below) / 2
	elseif above then
		item.position = above + 1
	elseif below then
		item.position = below - 1
	end
	if section ~= nil then
		item.section = if section == "" then nil else section
	end
	item.pending = true
	pendingItems[itemId] = true
	copy.items[index] = item
	sortItems(copy.items)
	Store.set({ detail = counted(copy) })
	changed()
	local change: Offline.Change = { move = { aboveId = aboveId, belowId = belowId, section = section } }
	if Offline.queueFirst(itemId) then
		if not queueChange(listId, itemId, change) then
			pendingItems[itemId] = nil
			queueFullToast()
			Actions.loadDetail(listId, true)
		end
		return
	end
	if string.sub(itemId, 1, 5) == "temp:" then
		pendingItems[itemId] = nil
		return
	end
	spawnCurrent(function()
		local result = Client.moveItem(itemId, aboveId, belowId, section)
		if not resultCurrent(result) then
			return
		end
		if
			not result.ok
			and Offline.enabled()
			and Offline.unreachable(result)
			and queueChange(listId, itemId, change)
		then
			return
		end
		pendingItems[itemId] = nil
		if result.ok then
			patchItem(listId, itemId, function()
				return result.data.item
			end)
			changed()
		else
			fail(result)
			Actions.loadDetail(listId, true)
		end
	end)
end

function Actions.undo()
	local startedNavigation = navigation
	local listId = Store.get().listId
	if not listId then
		Actions.toast("info", "Open a list first.")
		return
	end
	runCurrent("undo", function()
		local result = Client.undo(listId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			if startedNavigation == navigation then
				applyDetail(result.data)
			elseif Store.get().listId == listId then
				Actions.loadDetail(listId, true)
			end
			Actions.toast("success", "Undid your last change.")
		else
			fail(result)
		end
	end)
end

local function afterListResult(result: Result, message: string?, startedNavigation: number?)
	if not resultCurrent(result) then
		return
	end
	if result.ok and result.data.list then
		if startedNavigation ~= nil and startedNavigation ~= navigation then
			Actions.refreshHome(true)
			Actions.loadMe()
			if message then
				Actions.toast("success", message)
			end
			return
		end
		Store.set({ listId = result.data.list.id, view = "list" })
		Store.clear("detail", "drawerItemId")
		applyDetail(result.data)
		local userId = Store.get().userId
		Auth.setSetting(
			if Client.isLocal()
				then "localLastList:" .. (if userId > 0 then tostring(userId) else "guest")
				else Config.settingKeys.lastListPrefix .. tostring(userId),
			result.data.list.id
		)
		Actions.refreshHome(true)
		Actions.loadMe()
		if message then
			Actions.toast("success", message)
		end
	else
		fail(result)
	end
end

local function runListRequest(entry: any, message: string)
	local epoch = Client.generation()
	local startedNavigation = navigation
	local result = requestRunner.run(entry)
	if alive and epoch == Client.generation() then
		afterListResult(result, message, startedNavigation)
	end
end

function Actions.recoverSavedRequest(entry: any, done: ((Result) -> ())?)
	Client.retryConnection()
	local epoch = Client.generation()
	runCurrent("savedRequest:" .. entry.id, function()
		if not alive or epoch ~= Client.generation() then
			return
		end
		local result = requestRunner.run(entry)
		if not alive or epoch ~= Client.generation() then
			return
		end
		if result.ok and result.data.list then
			afterListResult(result, "Recovered the original request.")
		elseif result.ok and result.data.sent == true then
			Actions.toast("success", result.data.message or "The report was sent.")
			Actions.loadMe()
		elseif result.ok then
			Actions.toast("warning", result.data.message or "This request is awaiting confirmation.")
		elseif result.error.code ~= "needs_file" then
			fail(result)
		end
		if done then
			done(result)
		end
	end, 0)
end

function Actions.createList(title: string?, template: string?)
	local epoch = Client.generation()
	runCurrent("createList", function()
		if epoch ~= Client.generation() then
			return
		end
		if Client.isLocal() then
			afterListResult(Client.createList(title, template), "List saved on this computer.")
			return
		end
		local entry, problem = requestRunner.create(title, template)
		if entry then
			runListRequest(entry, "List created.")
		else
			Actions.toast("warning", problem or "Review your saved requests.")
		end
	end)
end

function Actions.joinByCode(code: string)
	local epoch = Client.generation()
	runCurrent("joinByCode", function()
		if epoch ~= Client.generation() then
			return
		end
		afterListResult(Client.openByCode(code), "List opened.")
	end)
end

function Actions.duplicateList(listId: string)
	local epoch = Client.generation()
	runCurrent("duplicate", function()
		if epoch ~= Client.generation() then
			return
		end
		if Client.isLocal() then
			afterListResult(Client.duplicateList(listId), "Copy saved on this computer.")
			return
		end
		local entry, problem = requestRunner.duplicate(listId)
		if entry then
			runListRequest(entry, "Copy made. It is yours now.")
		else
			Actions.toast("warning", problem or "Review your saved requests.")
		end
	end)
end

function Actions.importList(format: string, content: string)
	if Client.isLocal() then
		afterListResult(Client.importList(format, content), "List imported on this computer.")
		return
	end
	local epoch = Client.generation()
	runCurrent("import", function()
		if epoch ~= Client.generation() then
			return
		end
		local entry, problem = requestRunner.import(format, content)
		if entry then
			runListRequest(entry, "List imported.")
		else
			Actions.toast("warning", problem or "Review your saved requests.")
		end
	end)
end

function Actions.updateList(listId: string, patch: { [string]: any }, message: string?)
	local startedNavigation = navigation
	runCurrent("updateList:" .. listId, function()
		local result = Client.updateList(listId, patch)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			if Store.get().listId == listId and startedNavigation == navigation then
				applyDetail(result.data)
			elseif Store.get().listId == listId then
				Actions.loadDetail(listId, true)
			end
			Actions.refreshHome(true)
			if message then
				Actions.toast("success", message)
			end
		else
			fail(result)
		end
	end)
end

local function setLocalAutoAssignees(listId: string, ids: { number })
	local detail = Store.get().detail
	if not detail or detail.list.id ~= listId then
		return
	end
	local copy = cloneDetail(detail)
	copy.list = table.clone(copy.list)
	copy.list.autoAssignees = ids
	Store.set({ detail = copy })
	changed()
end

function Actions.setAutoAssignees(listId: string, ids: { number })
	local startedNavigation = navigation
	local detail = Store.get().detail
	if not autoBefore[listId] then
		autoBefore[listId] = table.clone(detail and detail.list.id == listId and detail.list.autoAssignees or {})
	end
	setLocalAutoAssignees(listId, ids)
	local serial = (autoSerial[listId] or 0) + 1
	autoSerial[listId] = serial
	delayCurrent(Config.interaction.debounceSeconds, function()
		if autoSerial[listId] ~= serial then
			return
		end
		local before = autoBefore[listId]
		autoBefore[listId] = nil
		local result = Client.updateList(listId, { autoAssignees = ids })
		if not resultCurrent(result) then
			return
		end
		if autoSerial[listId] ~= serial then
			if not result.ok then
				fail(result)
			end
			return
		end
		if result.ok then
			if Store.get().listId == listId and startedNavigation == navigation then
				applyDetail(result.data)
			elseif Store.get().listId == listId then
				Actions.loadDetail(listId, true)
			end
			Actions.refreshHome(true)
			Actions.toast(
				"success",
				if #ids == 0 then "New tasks are not auto assigned anymore." else "New tasks get auto assigned."
			)
		else
			setLocalAutoAssignees(listId, before)
			fail(result)
		end
	end)
end

function Actions.renameList(listId: string, title: string)
	Actions.updateList(listId, { title = title }, "List renamed.")
end

function Actions.archiveList(listId: string, archived: boolean)
	Actions.updateList(listId, { archived = archived }, if archived then "List archived." else "List unarchived.")
end

function Actions.pinToGame(listId: string, pinned: boolean)
	Actions.updateList(
		listId,
		{ placeId = if pinned then game.PlaceId else Client.null },
		if pinned then "This list now opens with this game." else "Unpinned from this game."
	)
end

function Actions.deleteList(listId: string)
	runCurrent("deleteList", function()
		local result = Client.deleteList(listId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			if Store.get().listId == listId then
				Store.set({ view = "empty" })
				Store.clear("listId", "detail", "drawerItemId")
			end
			Actions.refreshHome(true)
			Actions.loadMe()
			Actions.toast("info", "List moved to the trash for 30 days.", {
				label = "Undo",
				run = function()
					Actions.restoreList(listId)
				end,
			})
		else
			fail(result)
		end
	end)
end

function Actions.restoreList(listId: string)
	runCurrent("restoreList", function()
		afterListResult(Client.restoreList(listId), "List restored.")
		if Store.get().view == "trash" then
			Actions.loadTrash()
		end
	end)
end

function Actions.forgetList(listId: string)
	runCurrent("forget", function()
		local result = Client.forgetVisit(listId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			if Store.get().listId == listId then
				Store.set({ view = "empty" })
				Store.clear("listId", "detail")
			end
			Actions.refreshHome(true)
		else
			fail(result)
		end
	end)
end

function Actions.rotateCode(listId: string)
	local startedNavigation = navigation
	runCurrent("rotate", function()
		local result = Client.rotateCode(listId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			if startedNavigation == navigation then
				applyDetail(result.data)
			elseif Store.get().listId == listId then
				Actions.loadDetail(listId, true)
			end
			Actions.toast("success", "New code made. Everyone who joined with the old code lost access.")
		else
			fail(result)
		end
	end)
end

function Actions.exportList(listId: string, format: string, done: (string) -> ())
	runCurrent("export", function()
		local stamps = {}
		local detail = Store.get().detail
		if detail and detail.list.id == listId then
			for _, item in detail.items do
				if item.dueAt then
					table.insert(stamps, item.dueAt)
				end
			end
		end
		local ok, tz = pcall(Time.offsetRanges, stamps)
		local result = Client.exportList(listId, format, if ok then tz else nil)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			done(if Client.isLocal() then result.data.content else result.data.url)
		else
			fail(result)
		end
	end)
end

local function reloadPeople(listId: string)
	if Store.get().listId == listId then
		Actions.loadDetail(listId, true)
	end
end

function Actions.addPerson(listId: string, username: string, role: string, assignOnly: boolean)
	runCurrent("addPerson", function()
		local cleaned = string.gsub(username, "^@", "")
		cleaned = string.gsub(cleaned, "%s", "")
		local userId = tonumber(cleaned)
		if not userId then
			local lookup = Client.userByName(cleaned)
			if not resultCurrent(lookup) then
				return
			end
			if not lookup.ok then
				fail(lookup)
				return
			end
			local user = lookup.data.users[1]
			rememberPeople(lookup.data.users)
			userId = user.userId
		end
		local id = userId :: number
		local result = if assignOnly then Client.assign(listId, id) else Client.putMember(listId, id, role)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Actions.toast(
				"success",
				if assignOnly
					then "Assigned " .. Store.personName(id) .. "."
					else "Added " .. Store.personName(id) .. "."
			)
			reloadPeople(listId)
		else
			fail(result)
		end
	end)
end

function Actions.setRole(listId: string, userId: number, role: string)
	runCurrent("role:" .. userId, function()
		local result = Client.putMember(listId, userId, role)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			reloadPeople(listId)
		else
			fail(result)
		end
	end)
end

function Actions.removePerson(listId: string, userId: number, fromAssignments: boolean)
	runCurrent("remove:" .. userId, function()
		local result = if fromAssignments then Client.unassign(listId, userId) else Client.removeMember(listId, userId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Actions.toast("info", "Removed " .. Store.personName(userId) .. ".")
			if userId == Store.get().userId then
				Store.set({ view = "empty" })
				Store.clear("listId", "detail")
				Actions.refreshHome(true)
			else
				reloadPeople(listId)
			end
		else
			fail(result)
		end
	end)
end

function Actions.loadComments(itemId: string, quiet: boolean?)
	if string.sub(itemId, 1, 5) == "temp:" then
		return
	end
	if not quiet then
		Store.set({ comments = { itemId = itemId, list = {}, loading = true } })
	end
	spawnCurrent(function()
		local result = Client.comments(itemId)
		if not resultCurrent(result) then
			return
		end
		if Store.get().drawerItemId ~= itemId then
			return
		end
		if result.ok then
			local ids = {}
			for _, comment in result.data.comments do
				table.insert(ids, comment.authorId)
			end
			Actions.resolveNames(ids)
			Store.set({ comments = { itemId = itemId, list = result.data.comments, loading = false } })
			local listId = Store.get().listId
			if listId then
				patchItem(listId, itemId, function(item)
					item.commentCount = #result.data.comments
					return item
				end)
			end
		elseif not quiet then
			Store.set({ comments = { itemId = itemId, list = {}, loading = false } })
		end
		changed()
	end)
end

function Actions.addComment(itemId: string, body: string)
	runCurrent("comment", function()
		local result = Client.addComment(itemId, body)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			local comments = Store.get().comments
			if comments and comments.itemId == itemId then
				local list = table.clone(comments.list)
				table.insert(list, result.data.comment)
				Store.set({ comments = { itemId = itemId, list = list, loading = false } })
			end
			local listId = Store.get().listId
			if listId then
				patchItem(listId, itemId, function(item)
					item.commentCount = (item.commentCount or 0) + 1
					return item
				end)
			end
			changed()
		else
			fail(result)
		end
	end)
end

function Actions.deleteComment(itemId: string, commentId: string)
	local comments = Store.get().comments
	if comments and comments.itemId == itemId then
		local list = {}
		for _, comment in comments.list do
			if comment.id ~= commentId then
				table.insert(list, comment)
			end
		end
		Store.set({ comments = { itemId = itemId, list = list, loading = false } })
	end
	local listId = Store.get().listId
	if listId then
		patchItem(listId, itemId, function(item)
			item.commentCount = math.max(0, (item.commentCount or 1) - 1)
			return item
		end)
	end
	changed()
	spawnCurrent(function()
		local result = Client.deleteComment(commentId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Actions.toast("success", "Comment deleted.")
		else
			fail(result)
		end
		if Store.get().drawerItemId == itemId then
			Actions.loadComments(itemId, true)
		end
	end)
end

function Actions.loadMyTasks()
	runCurrent("myTasks", function()
		local result = Client.myTasks()
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Store.set({ myTasks = result.data.items })
			redraw()
		else
			fail(result)
		end
	end, 0)
end

local searchSerial = 0
local searchBusy = false
local latestSearch: { query: string, filters: { [string]: string }?, serial: number, epoch: number }? = nil

local function flushSearch()
	if searchBusy then
		return
	end
	searchBusy = true
	task.spawn(function()
		while alive and latestSearch do
			local current = latestSearch
			latestSearch = nil
			if current.epoch ~= Client.generation() then
				continue
			end
			local ok, result = pcall(Client.search, current.query, current.filters)
			if alive and current.serial == searchSerial and current.epoch == Client.generation() then
				if ok and result.ok and type(result.data.items) == "table" then
					Store.set({ searchResults = result.data.items })
					changed()
				elseif ok and not result.ok then
					fail(result)
				else
					Actions.toast("error", "Search could not be loaded. Try again.")
				end
			end
		end
		searchBusy = false
	end)
end

function Actions.search(query: string, filters: { [string]: string }?)
	searchSerial += 1
	Store.set({ searchQuery = query })
	if #query < 2 and not filters then
		latestSearch = nil
		Store.set({ searchResults = {} })
		changed()
		return
	end
	latestSearch = {
		query = query,
		filters = if filters then table.clone(filters) else nil,
		serial = searchSerial,
		epoch = Client.generation(),
	}
	flushSearch()
end

function Actions.loadTrash()
	runCurrent("trash", function()
		local result = Client.trash()
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Store.set({ trash = result.data })
			changed()
		else
			fail(result)
		end
	end, 0)
end

function Actions.trashSelected(items: { string }, lists: { string }, restore: boolean, notifications: { number }?)
	runCurrent("trashBatch", function()
		local result = if restore
			then Client.restoreTrash(items, lists, notifications)
			else Client.deleteTrash(items, lists, notifications)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			local done = if restore then result.data.restored else result.data.deleted
			local skipped = #(result.data.skipped or {})
			Actions.toast(
				"success",
				string.format(
					"%s %d %s.%s",
					if restore then "Restored" else "Deleted forever",
					done,
					if done == 1 then "item" else "items",
					if skipped > 0 then string.format(" %d could not be changed.", skipped) else ""
				)
			)
			Actions.loadTrash()
			Actions.refreshHome(true)
			if notifications and #notifications > 0 then
				Actions.loadNotifications()
			end
			local listId = Store.get().listId
			if listId then
				Actions.loadDetail(listId, true)
			end
		else
			fail(result)
		end
	end)
end

function Actions.emptyTrash()
	runCurrent("trashBatch", function()
		local result = Client.emptyTrash()
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Actions.toast("success", string.format("Trash emptied. %d items deleted forever.", result.data.deleted))
			Actions.loadTrash()
		else
			fail(result)
		end
	end)
end

function Actions.loadNotifications()
	runCurrent("notifications", function()
		local sequence = nextRead()
		local result = Client.notifications()
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			applyNotifications(result.data, sequence)
			redraw()
		end
	end, 0)
end

function Actions.describeNotification(n: any): string
	local who = Store.shortName(n.actorId)
	local text = if n.data and n.data.text then n.data.text else ""
	if n.kind == "task.assigned" then
		return who .. " gave you a task: " .. text
	elseif n.kind == "comment.mention" then
		return who .. " mentioned you on " .. text
	elseif n.kind == "list.shared" then
		return who .. " added you to " .. (n.listTitle or "a list")
	elseif n.kind == "gamekey.revoked" then
		return "One player sent far more reports than your game allows, so someone outside your game may have this key. "
			.. "We turned it off to keep your list safe. Make a new key, update your secret, then delete the old one."
	end
	return who .. " changed " .. (n.listTitle or "a list")
end

function Actions.dueSoon(state: Store.State): { any }
	local now = Time.nowMs()
	local out = {}
	for _, item in state.myTasks or {} do
		if item.dueAt and not item.done and item.dueAt - now < 86400000 then
			table.insert(out, item)
		end
	end
	table.sort(out, function(x, y)
		return x.dueAt < y.dueAt
	end)
	return out
end

function Actions.dueKey(item: any): string
	return "d:" .. item.id .. ":" .. tostring(item.dueAt)
end

function Actions.notificationTabOf(kind: string): string
	if kind == "gamekey.revoked" then
		return "fix"
	elseif kind == "list.shared" then
		return "shared"
	end
	return "mentions"
end

function Actions.notificationCounts(state: Store.State): { [string]: number }
	local counts = { fix = 0, due = 0, mentions = 0, shared = 0, updates = 0 }
	if state.updateVersion and state.seenUpdate ~= state.updateVersion then
		counts.updates = 1
	end
	for _, n in if state.notifications then state.notifications.list else {} do
		if
			not n.read
			and not (n.kind == "task.assigned" and state.prefs.notifyAssigned == false)
			and not (n.kind == "comment.mention" and state.prefs.notifyMentions == false)
		then
			local tab = Actions.notificationTabOf(n.kind)
			counts[tab] += 1
		end
	end
	for _, item in Actions.dueSoon(state) do
		if not state.seenDue[Actions.dueKey(item)] then
			counts.due += 1
		end
	end
	return counts
end

function Actions.notificationCount(state: Store.State): number
	local total = 0
	for _, count in Actions.notificationCounts(state) do
		total += count
	end
	return total
end

function Actions.setNotificationTab(tab: string)
	Store.set({ notificationTab = tab, notificationSelected = {} })
	changed()
end

function Actions.selectNotifications(keys: { string }, selected: boolean)
	local picked = table.clone(Store.get().notificationSelected)
	for _, key in keys do
		picked[key] = if selected then true else nil
	end
	Store.set({ notificationSelected = picked })
	changed()
end

local function saveSeenDue(seen: { [string]: boolean })
	local keep = {}
	for _, item in Actions.dueSoon(Store.get()) do
		local key = Actions.dueKey(item)
		if seen[key] then
			keep[key] = true
		end
	end
	Store.set({ seenDue = keep })
	Auth.setSetting("seenDue:" .. tostring(Store.get().userId), keep)
end

function Actions.markNotificationsRead(keys: { string })
	if Debounce.isBusy("notificationRead") then
		return
	end
	local state = Store.get()
	appliedReads.notifications = nextRead()
	local ids = {}
	local seen = table.clone(state.seenDue)
	for _, key in keys do
		local id = tonumber(string.match(key, "^n:(%d+)$"))
		if id then
			table.insert(ids, id)
		elseif string.sub(key, 1, 2) == "d:" then
			seen[key] = true
		elseif string.sub(key, 1, 2) == "u:" then
			local version = string.sub(key, 3)
			Store.set({ seenUpdate = version })
			Auth.setSetting("seenUpdate:" .. tostring(state.userId), version)
		end
	end
	saveSeenDue(seen)
	local picked = table.clone(state.notificationSelected)
	for _, key in keys do
		picked[key] = nil
	end
	Store.set({ notificationSelected = picked })
	if #ids > 0 and state.notifications then
		local marked = {}
		for _, id in ids do
			marked[id] = true
		end
		local list = {}
		local unread = 0
		for _, n in state.notifications.list do
			local copy = table.clone(n)
			if marked[copy.id] then
				copy.read = true
			end
			if not copy.read then
				unread += 1
			end
			table.insert(list, copy)
		end
		Store.set({ notifications = { list = list, unread = unread } })
		runCurrent("notificationRead", function()
			Client.readNotifications(nil, ids)
		end, 0)
	end
	changed()
end

function Actions.deleteNotifications(keys: { string })
	if Debounce.isBusy("notificationTrash") then
		return
	end
	local state = Store.get()
	appliedReads.notifications = nextRead()
	local gone = {}
	local ids = {}
	for _, key in keys do
		local id = tonumber(string.match(key, "^n:(%d+)$"))
		if id then
			gone[id] = true
			table.insert(ids, id)
		end
	end
	if #ids == 0 or not state.notifications then
		return
	end
	local list = {}
	local unread = 0
	for _, n in state.notifications.list do
		if gone[n.id] and not (n.kind == "gamekey.revoked" and not n.read) then
			continue
		end
		if not n.read then
			unread += 1
		end
		table.insert(list, n)
	end
	local picked = table.clone(state.notificationSelected)
	for _, key in keys do
		picked[key] = nil
	end
	Store.set({ notifications = { list = list, unread = unread }, notificationSelected = picked })
	changed()
	runCurrent("notificationTrash", function()
		local result = Client.deleteNotifications(ids)
		if not resultCurrent(result) then
			return
		end
		if not result.ok then
			fail(result)
			Actions.loadNotifications()
			return
		end
		local count = result.data.deleted or #ids
		Actions.toast(
			"info",
			string.format("Moved %d %s to the trash.", count, if count == 1 then "notification" else "notifications"),
			{
				label = "Undo",
				run = function()
					runCurrent("notificationTrash", function()
						local restored = Client.restoreTrash({}, {}, ids)
						if not resultCurrent(restored) then
							return
						end
						Actions.loadNotifications()
						if Store.get().view == "trash" then
							Actions.loadTrash()
						end
					end)
				end,
			}
		)
	end, 0)
end

function Actions.loadSeenDue()
	local userId = tostring(Store.get().userId)
	local saved = Auth.getSetting("seenDue:" .. userId)
	local update = Auth.getSetting("seenUpdate:" .. userId)
	Store.set({
		seenDue = if type(saved) == "table" then saved else {},
		seenUpdate = if type(update) == "string" then update else nil,
	})
end

function Actions.notificationTitle(n: any): string
	if n.kind == "task.assigned" then
		return "New task for you"
	elseif n.kind == "comment.mention" then
		return "You were mentioned"
	elseif n.kind == "list.shared" then
		return "A list was shared with you"
	elseif n.kind == "gamekey.revoked" then
		return "Game key " .. (if n.data and n.data.label then n.data.label else "") .. " was turned off"
	end
	return "Something changed"
end

function Actions.openNotification(n: any, key: string?)
	if key then
		Actions.markNotificationsRead({ key })
	end
	Actions.openList(n.listId)
	if n.kind == "gamekey.revoked" then
		delayCurrent(0.5, function()
			Actions.showView("inbox")
		end)
	elseif n.itemId then
		delayCurrent(0.5, function()
			Actions.openDrawer(n.itemId)
		end)
	end
end

function Actions.readNotifications()
	local notifications = Store.get().notifications
	if not notifications or notifications.unread == 0 then
		return
	end
	local list = {}
	for _, n in notifications.list do
		local copy = table.clone(n)
		copy.read = true
		table.insert(list, copy)
	end
	Store.set({ notifications = { list = list, unread = 0 } })
	changed()
	spawnCurrent(function()
		Client.readNotifications(nil, nil)
	end)
end

function Actions.loadActivity()
	local listId = Store.get().listId
	if not listId then
		return
	end
	runCurrent("activity", function()
		local result = Client.activity(listId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			local ids = {}
			for _, e in result.data.events do
				table.insert(ids, e.actorId)
			end
			Actions.resolveNames(ids)
			Store.set({ activity = result.data.events })
		else
			Store.set({ activity = {} })
			fail(result)
		end
		changed()
	end, 0)
end

function Actions.loadReports()
	local listId = Store.get().listId
	if not listId then
		return
	end
	runCurrent("reports", function()
		local result = Client.reports(listId)
		if not resultCurrent(result) then
			return
		end
		Store.set({ reports = if result.ok then result.data.reports else {} })
		local detail = Store.get().detail
		if detail and (detail.role == "owner" or detail.role == "admin") then
			local keys = Client.gameKeys(listId)
			Store.set({ gameKeys = if keys.ok then keys.data.keys else {} })
		end
		redraw()
	end, 0)
end

function Actions.approveReport(reportId: string)
	runCurrent("report:" .. reportId, function()
		local result = Client.approveReport(reportId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Actions.toast("success", "Report added as a task in the Inbox section.")
			Actions.loadReports()
			Actions.syncDetail()
		else
			fail(result)
		end
	end)
end

function Actions.dismissReport(reportId: string)
	runCurrent("report:" .. reportId, function()
		local result = Client.dismissReport(reportId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Actions.loadReports()
		else
			fail(result)
		end
	end)
end

function Actions.createGameKey(label: string)
	local listId = Store.get().listId
	if not listId then
		return
	end
	runCurrent("gameKey", function()
		local result = Client.createGameKey(listId, label)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Store.set({ newGameKey = result.data.key })
			Actions.loadReports()
		else
			fail(result)
		end
	end)
end

function Actions.deleteGameKey(keyId: string)
	local listId = Store.get().listId
	if not listId then
		return
	end
	runCurrent("gameKey", function()
		local result = Client.deleteGameKey(listId, keyId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Store.clear("newGameKey")
			Actions.loadReports()
		else
			fail(result)
		end
	end)
end

function Actions.loadSessions()
	runCurrent("sessions", function()
		local result = Client.sessions()
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Store.set({ sessions = result.data.sessions })
			changed()
		end
	end, 0)
end

function Actions.signOutDevice(sessionId: string)
	runCurrent("device:" .. sessionId, function()
		local result = Client.signOutDevice(sessionId)
		if not resultCurrent(result) then
			return
		end
		if result.ok then
			Actions.toast("info", "That device is signed out.")
			Actions.loadSessions()
		else
			fail(result)
		end
	end)
end

function Actions.acceptUploadWarning()
	Actions.setPreference("uploadWarningAccepted", true)
end

export type Attachment = { name: string, size: number, contents: string }

function Actions.submit(
	kind: string,
	fields: { [string]: any },
	attachment: Attachment?,
	progress: (string) -> (),
	done: (boolean) -> ()
)
	local epoch = Client.generation()
	local started = runCurrent("submit:" .. kind, function()
		if epoch ~= Client.generation() then
			pcall(done, false)
			return
		end
		local ok, result = pcall(function()
			local entry, problem = requestRunner.submission(kind, fields, attachment)
			if not entry then
				return {
					ok = false,
					error = { code = "request_pending", status = 0, message = problem or "Review your saved requests." },
				}
			end
			return requestRunner.run(entry, progress)
		end)
		if epoch ~= Client.generation() then
			pcall(done, false)
			return
		end
		if not ok then
			Actions.toast(
				"error",
				"The report could not be prepared safely. Keep its details and review saved requests before retrying."
			)
			pcall(done, false)
			return
		end
		local sent = result.ok and result.data.sent == true
		if sent then
			Actions.toast("success", result.data.message or "Sent. Thanks!")
		elseif result.ok then
			pcall(progress, "Awaiting confirmation")
			Actions.toast(
				"warning",
				result.data.message or "Delivery is awaiting confirmation. Check saved requests before retrying."
			)
		else
			fail(result)
		end
		pcall(done, sent)
		if epoch == Client.generation() and Client.hasSession() then
			Actions.loadMe()
		end
	end, 0)
	if not started then
		pcall(done, false)
	end
end

function Actions.shutdown()
	alive = false
	onlinePrompt.disconnect()
	localStatus.disconnect()
	navigationConnection.disconnect()
	requestRunner.stop()
	pendingRequests.stop()
	preferences.stop()
	if stopOffline then
		stopOffline()
		stopOffline = nil
	end
	loginAttempt += 1
	local listId = Store.get().listId
	if listId and Client.hasSession() then
		task.spawn(Client.clearPresence, listId)
	end
end

return Actions
