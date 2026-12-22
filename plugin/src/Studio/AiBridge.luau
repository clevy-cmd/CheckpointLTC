--!strict

local Selection = game:GetService("Selection")
local HttpService = game:GetService("HttpService")

local Actions = require(script.Parent.Parent.State.Actions)
local AiPermissions = require(script.Parent.AiPermissions)
local Base64 = require(script.Parent.Parent.Core.Base64)
local Client = require(script.Parent.Parent.Api.Client)
local Config = require(script.Parent.Parent.Config)
local Files = require(script.Parent.Files)
local Links = require(script.Parent.Links)
local ReportsModule = require(script.Parent.ReportsModule)
local Store = require(script.Parent.Parent.State.Store)
local Time = require(script.Parent.Parent.Core.Time)
local TodoScanner = require(script.Parent.TodoScanner)

local AiBridge = {}
local active = false

local runtimeId: string? = nil
local transportState = "stopped"
local wakeRuntime: (() -> ())? = nil
local context: any = nil
local found: { any } = {}
local chosen: { [number]: boolean } = {}
local reminder = 0
local lastRefresh = 0
local refreshBusy = false
local refreshStatus = "idle"
local selectionTokens: { [Instance]: string } = setmetatable({}, { __mode = "k" }) :: any

local function requireResult(result: Client.Result): any
	if not active or not Client.isResultCurrent(result) then
		error("The Studio sign-in or plugin session changed.", 0)
	end
	if not result.ok then
		error(result.error.message, 0)
	end
	return result.data
end

local function liveItem(itemId: string): any
	local detail = Store.get().detail
	if detail then
		for _, item in detail.items do
			if item.id == itemId then
				return item
			end
		end
	end
	error("Open the task's list in this Studio session first.", 0)
end

local function todoResults(): { any }
	local out = {}
	for index, item in found do
		table.insert(
			out,
			{ index = index, path = item.path, line = item.line, text = item.text, selected = chosen[index] ~= false }
		)
	end
	return out
end

local function run(name: string, args: any, allowedListIds: { string }?): any
	local ctx = context
	local state = Store.get()
	local epoch, placeId = Client.generation(), game.PlaceId
	local function ensureCurrent()
		if not active or context ~= ctx or epoch ~= Client.generation() or placeId ~= game.PlaceId then
			error("The Studio sign-in, place or plugin session changed.", 0)
		end
	end
	ensureCurrent()
	local currentAllowed = not allowedListIds or state.listId and table.find(allowedListIds, state.listId)
	if
		allowedListIds
		and not currentAllowed
		and table.find({
			"prepareTaskFromSelection",
			"setTaskDraft",
			"clearTaskDraft",
			"submitTaskDraft",
			"importTodos",
			"focusComposer",
		}, name)
	then
		error("The open list is outside this connection's access.", 0)
	end
	if args.listId and state.listId ~= args.listId and name ~= "openList" and name ~= "openTask" then
		error("The open list changed. Open the intended list and try again.", 0)
	end
	if name == "linkSelection" or name == "prepareTaskFromSelection" then
		local selected = Selection:Get()[1]
		if
			not selected
			or selectionTokens[selected] ~= args.selectionToken
			or selected:GetFullName() ~= args.selectionPath
		then
			error("The selection changed. Read and review the current selection first.", 0)
		end
	end
	if name == "getStudioState" then
		return {
			placeId = game.PlaceId,
			view = state.view,
			listId = if currentAllowed then state.listId else nil,
			display = state.display,
			draft = if currentAllowed then ctx.listView.draft() else nil,
		}
	elseif name == "getSelection" then
		local out = {}
		local selection = Selection:Get()
		for index, instance in selection do
			if index > 200 then
				break
			end
			local token = selectionTokens[instance]
			if not token then
				token = string.lower(string.gsub(HttpService:GenerateGUID(false), "%-", ""))
				selectionTokens[instance] = token
			end
			table.insert(out, { path = instance:GetFullName(), className = instance.ClassName, selectionToken = token })
		end
		return {
			selection = out,
			placeId = game.PlaceId,
			total = #selection,
			limit = 200,
			mayHaveMore = #selection > 200,
		}
	elseif name == "linkSelection" then
		liveItem(args.itemId)
		local link = Links.fromSelection()
		if not link then
			error("Select an instance first.", 0)
		end
		local result = requireResult(Client.updateItem(args.itemId, { link = link }))
		Actions.syncDetail()
		return result
	elseif name == "openTaskLink" then
		local item = liveItem(args.itemId)
		if not item.link then
			error("This task has no Studio link.", 0)
		end
		local ok, message = Links.open(item.link)
		if not ok then
			error(message, 0)
		end
		return { message = message }
	elseif name == "prepareTaskFromSelection" then
		ctx.listView.attachSelection()
		return ctx.listView.draft()
	elseif name == "setTaskDraft" then
		ctx.listView.composer:setText(args.text)
		return ctx.listView.draft()
	elseif name == "clearTaskDraft" then
		ctx.listView.composer:setText("")
		ctx.listView.clearLink()
	elseif name == "submitTaskDraft" then
		local draft = ctx.listView.draft()
		local linkChanged = (draft.link == nil) ~= (args.link == nil)
		if draft.link and args.link then
			for _, key in { "kind", "path", "guid", "line", "placeId" } do
				linkChanged = linkChanged or draft.link[key] ~= args.link[key]
			end
		end
		if not state.listId or draft.text ~= args.text or linkChanged then
			error("The draft changed. Review its current text and link first.", 0)
		end
		local result = requireResult(Client.addItem(state.listId, { text = args.text, link = args.link }))
		ensureCurrent()
		local currentDraft = ctx.listView.draft()
		local sameLink = (currentDraft.link == nil) == (args.link == nil)
		if currentDraft.link and args.link then
			for _, key in { "kind", "path", "guid", "line", "placeId" } do
				sameLink = sameLink and currentDraft.link[key] == args.link[key]
			end
		end
		if Store.get().listId == state.listId and currentDraft.text == args.text and sameLink then
			ctx.listView.composer:setText("")
			ctx.listView.clearLink()
		end
		Actions.syncDetail()
		return result
	elseif name == "scanTodos" then
		found = TodoScanner.scan(500)
		chosen = {}
		Store.set({ todoResults = found })
		Actions.showView("todo")
		return { results = todoResults(), limit = 500, mayHaveMore = #found == 500 }
	elseif name == "getTodoResults" then
		return { results = todoResults() }
	elseif name == "selectTodos" then
		for _, index in args.indices do
			chosen[index] = args.selected
		end
		return { results = todoResults() }
	elseif name == "setTodoReminder" then
		reminder = args.days
		return { days = reminder }
	elseif name == "openTodo" then
		local item = found[args.index]
		if not item then
			error("Scan scripts first and choose a current result.", 0)
		end
		Selection:Set({ item.script })
		local opened = pcall(ctx.plugin.OpenScript, ctx.plugin, item.script, item.line)
		return { selected = true, opened = opened }
	elseif name == "importTodos" then
		if not state.listId then
			error("Open the target list first.", 0)
		end
		local selected = {}
		for _, expected in args.todos do
			local match = nil
			for _, item in found do
				if item.path == expected.path and item.line == expected.line and item.text == expected.text then
					match = item
					break
				end
			end
			if not match then
				error("TODO results changed. Scan and review them again.", 0)
			end
			table.insert(selected, match)
		end
		local added = {}
		for _, item in selected do
			ensureCurrent()
			local result = Client.addItem(state.listId, {
				text = item.text,
				link = Links.forScriptLine(item.script, item.line),
				label = "Scripting",
				section = "TODO",
				dueAt = if args.days > 0 then Time.endOfDayMs(args.days) else nil,
			})
			ensureCurrent()
			if not result.ok then
				return { addedItemIds = added, complete = false, message = result.error.message }
			end
			table.insert(added, result.data.item.id)
		end
		Actions.syncDetail()
		return { addedItemIds = added, complete = true }
	elseif name == "insertReportsModule" then
		local secret = requireResult(Client.ai("POST", "/secrets/" .. args.secretRef, {}))
		ensureCurrent()
		local ok, message = ReportsModule.insert(secret.key)
		if not ok then
			error(message, 0)
		end
		return { message = message }
	elseif name == "getDisplay" then
		return { display = state.display }
	elseif name == "setDisplay" then
		Actions.setDisplay("taskLines", args.taskLines)
	elseif name == "setFolded" then
		Actions.setFolded(args.keys, args.folded)
	elseif name == "setTaskExpanded" then
		ctx.listView.setExpanded(liveItem(args.itemId), args.expanded)
	elseif name == "setDrawerCollapsed" then
		ctx.drawer.setCollapsed(args.collapsed)
	elseif name == "setPanelOpen" then
		ctx.widget.Enabled = args.open
	elseif name == "setPanelMode" then
		ctx.setPanelMode(args.mode)
	elseif name == "showView" then
		Actions.showView(args.view)
	elseif name == "openList" then
		Actions.openList(args.listId)
	elseif name == "openTask" then
		Actions.openList(args.listId)
		local started = os.clock()
		repeat
			task.wait(0.1)
			ensureCurrent()
		until not Store.get().detailLoading or os.clock() - started > 12
		if Store.get().listId ~= args.listId then
			error("The open list changed while this task was loading.", 0)
		end
		liveItem(args.itemId)
		Actions.openDrawer(args.itemId)
	elseif name == "openSettings" then
		Actions.openSettings(args.tab)
	elseif name == "setSidebarOpen" then
		Actions.toggleSidebar(args.open)
	elseif name == "setLabelFilter" then
		Actions.setLabelFilter(if type(args.label) == "string" then args.label else nil)
	elseif name == "setNotificationTab" then
		Actions.setNotificationTab(args.tab)
	elseif name == "selectNotifications" then
		Actions.selectNotifications(args.keys, args.selected)
	elseif name == "markLocalNoticesRead" then
		Actions.markNotificationsRead(args.keys)
	elseif name == "openNotification" then
		local notifications = state.notifications
		if notifications then
			for _, notification in notifications.list do
				if notification.id == args.notificationId then
					Actions.openNotification(notification, "n:" .. tostring(notification.id))
					return { opened = true }
				end
			end
		end
		error("This notification is unavailable.", 0)
	elseif name == "openCommandBar" then
		ctx.openCommandBar()
	elseif name == "focusComposer" then
		ctx.listView.composer:focus()
	elseif name == "refreshStudio" then
		Actions.refresh(false)
	elseif name == "showHelp" then
		if args.page == "tour" then
			ctx.startTour()
		else
			ctx.showWhatsNew(true)
		end
	elseif name == "openPluginLink" then
		local url = if args.page == "store" then state.storeUrl else Config.apiBaseUrl .. "/" .. args.page
		ctx.showAiText("Open link", url or "This link is unavailable.")
	elseif name == "pickFile" then
		if args.kind == "attachment" and not state.prefs.uploadWarningAccepted then
			error("Read and accept the upload warning in Settings, Support first.", 0)
		end
		local types = if args.kind == "import" then { "json", "md" } else { "txt", "png", "jpg", "mp4", "mov" }
		local file, problem = Files.pick(types, if args.kind == "import" then 4 * 1024 * 1024 else 10 * 1024 * 1024)
		ensureCurrent()
		if problem then
			error(problem, 0)
		end
		if not file then
			return { cancelled = true }
		end
		if args.kind == "import" then
			return { name = file.name, size = file.size, contents = file.contents }
		end
		local upload = requireResult(Client.startUpload(file.name, file.size))
		for part = 0, upload.parts - 1 do
			ensureCurrent()
			local from = part * upload.chunkBytes + 1
			local sent = Client.uploadPart(
				upload.uploadId,
				part,
				Base64.encode(file.contents, from, from + upload.chunkBytes - 1)
			)
			ensureCurrent()
			if not sent.ok then
				Client.cancelUpload(upload.uploadId)
				error(sent.error.message, 0)
			end
		end
		return { name = file.name, size = file.size, uploadId = upload.uploadId }
	elseif name == "startStudioLogin" then
		Actions.startLogin()
	elseif name == "cancelStudioLogin" then
		Actions.cancelLogin()
	elseif name == "signOutStudio" then
		Actions.signOut()
	else
		error("This Studio action is unavailable.", 0)
	end
	return { succeeded = true }
end

function AiBridge.runtimeId(): string?
	return runtimeId
end

function AiBridge.runtimeStatus(): { [string]: any }
	return { studioSessionId = runtimeId, transport = transportState }
end

function AiBridge.status(): string
	return refreshStatus
end

function AiBridge.refresh()
	if not active or refreshBusy then
		return
	end
	refreshBusy = true
	refreshStatus = "loading"
	local epoch = Client.generation()
	task.spawn(function()
		if not active or epoch ~= Client.generation() then
			refreshBusy = false
			return
		end
		local ok, result = pcall(Client.ai, "GET", "/connections")
		refreshBusy = false
		if not active or epoch ~= Client.generation() then
			return
		end
		refreshStatus = if not ok
			then "failed"
			else if result.ok then "loaded:" .. typeof(result.data) else result.error.code
		if ok and not Client.isResultCurrent(result) then
			return
		end
		if ok and result.ok and type(result.data) == "table" then
			Store.set({ ai = result.data })
		elseif ok and not result.ok then
			Actions.fail(result)
		else
			Actions.toast("error", "AI usage could not be loaded. Refresh usage to try again.")
		end
	end)
end

function AiBridge.request(method: string, path: string, fields: any?, done: ((any) -> ())?)
	local epoch = Client.generation()
	task.spawn(function()
		if not active or epoch ~= Client.generation() then
			return
		end
		local result = Client.ai(method, path, fields)
		if not active or not Client.isResultCurrent(result) then
			return
		end
		if result.ok then
			if wakeRuntime then
				wakeRuntime()
			end
			if done then
				done(result.data)
			end
			AiBridge.refresh()
		else
			Actions.fail(result)
		end
	end)
end

function AiBridge.start(ctx: any, maid: any)
	context = ctx
	active = true
	transportState = "starting"
	local alive = true
	local stream: any = nil
	local streamSignals: { RBXScriptConnection } = {}
	local opened, lastPong, lastPing, connectedAt = false, 0, 0, 0
	local nextConnect, nextPoll, failures = 0, 0, 0
	local wantPoll = true
	local currentEpoch = Client.generation()
	local currentPlace = game.PlaceId
	local pendingFinish: any = nil
	local function closeStream()
		local previous = stream
		stream, opened = nil, false
		transportState = if active then "fallback" else "stopped"
		for _, connection in streamSignals do
			connection:Disconnect()
		end
		table.clear(streamSignals)
		if previous then
			pcall(function()
				previous:Close()
			end)
		end
	end
	local function wake()
		wantPoll, nextConnect, nextPoll = true, 0, 0
	end
	wakeRuntime = wake
	maid:give(function()
		alive = false
		active = false
		context = nil
		runtimeId, wakeRuntime = nil, nil
		closeStream()
	end)
	local function connect(current: string)
		transportState = "connecting"
		nextConnect = os.clock() + math.min(120, 5 * 2 ^ math.min(failures, 5))
		local ok, client = pcall(Client.runtimeStream, current)
		if not ok then
			failures += 1
			transportState = "fallback"
			return
		end
		stream = client
		local function currentStream(): boolean
			return alive and stream == client and runtimeId == current and Client.generation() == currentEpoch
		end
		local function disconnected()
			if not currentStream() then
				return
			end
			closeStream()
			failures += 1
			wantPoll = true
		end
		table.insert(
			streamSignals,
			client.Opened:Connect(function()
				if not currentStream() then
					return
				end
				opened, failures = true, 0
				transportState = "connected"
				connectedAt, lastPong, lastPing = os.clock(), os.clock(), 0
				wantPoll = true
			end)
		)
		table.insert(
			streamSignals,
			client.MessageReceived:Connect(function(message: string)
				if not currentStream() then
					return
				end
				if message == "checkpoint:pong" then
					lastPong = os.clock()
				elseif message == "checkpoint:work" then
					wantPoll = true
				end
			end)
		)
		table.insert(streamSignals, client.Closed:Connect(disconnected))
		table.insert(streamSignals, client.Error:Connect(disconnected))
	end
	task.spawn(function()
		while alive do
			local ok, problem = pcall(function()
				local state = Store.get()
				local epoch = Client.generation()
				if epoch ~= currentEpoch or currentPlace ~= game.PlaceId then
					closeStream()
					-- Do not run this command again after switching accounts or places.
					-- The server may not know whether the first run finished.
					runtimeId, pendingFinish = nil, nil
					currentEpoch, currentPlace = epoch, game.PlaceId
					nextConnect, nextPoll, wantPoll = 0, 0, true
				end
				if state.phase ~= "ready" or not Client.hasSession() then
					closeStream()
					transportState = "signedOut"
					runtimeId = nil
					return
				end
				if not runtimeId then
					if os.clock() < nextPoll then
						return
					end
					nextPoll = os.clock() + 20
					local result = Client.ai(
						"POST",
						"/runtimes",
						{ placeId = game.PlaceId, label = game.Name, version = Config.version }
					)
					if not alive or epoch ~= Client.generation() then
						return
					end
					if result.ok then
						runtimeId = result.data.studioSessionId
						wake()
					end
				end
				local current = runtimeId
				if not current then
					return
				end
				if pendingFinish then
					if os.clock() < nextPoll then
						return
					end
					nextPoll = os.clock() + 10
					local finished = Client.ai("POST", "/runtimes/" .. current .. "/finish", pendingFinish)
					if not alive or epoch ~= Client.generation() then
						return
					end
					if finished.ok then
						pendingFinish = nil
						wantPoll = true
					elseif finished.error.code == "unauthorized" then
						Actions.fail(finished)
					end
					return
				end
				if
					Config.isTestBuild
					and script.Parent.Parent:GetAttribute("SimulateStreamUnavailable") == true
					and stream
				then
					closeStream()
					wake()
				end
				if not stream and os.clock() >= nextConnect then
					connect(current)
				end
				if stream and opened then
					if os.clock() - lastPong > 45 or os.clock() - connectedAt > 15 * 60 then
						closeStream()
						wake()
					elseif os.clock() - lastPing >= 15 then
						lastPing = os.clock()
						local sent = pcall(function()
							stream:Send("checkpoint:ping")
						end)
						if not sent then
							closeStream()
							wake()
						end
					end
				end
				if wantPoll or not opened and os.clock() >= nextPoll then
					wantPoll = false
					nextPoll = os.clock() + 8 + math.random() * 2
					local polled = Client.ai("POST", "/runtimes/" .. current .. "/poll", { placeId = game.PlaceId })
					if not alive or epoch ~= Client.generation() or current ~= runtimeId then
						return
					end
					if polled.ok then
						if polled.data.paused then
							closeStream()
							transportState = "paused"
							-- Wait for Pair or Resume before checking again.
							-- Paused or unpaired sessions should not keep polling.
							nextPoll, nextConnect = math.huge, math.huge
						end
						local command = polled.data.command
						if command then
							local succeeded, result = pcall(function()
								if command.placeId ~= game.PlaceId then
									error("The target place changed.", 0)
								end
								if not AiPermissions.allows(command.tool, command.scopes or {}, command.arguments) then
									error("This connection is not allowed to do that in Studio.", 0)
								end
								return run(command.tool, command.arguments, command.allowedListIds)
							end)
							pendingFinish = {
								commandId = command.commandId,
								succeeded = succeeded,
								result = if succeeded then result else { message = tostring(result) },
							}
							nextPoll = 0
						end
					elseif polled.error.code == "not_found" or polled.error.code == "conflict" then
						closeStream()
						runtimeId = nil
					elseif polled.error.code == "unauthorized" then
						Actions.fail(polled)
					elseif polled.error.status == 429 or polled.error.status >= 500 then
						nextPoll = os.clock() + 20
					end
				end
				if state.view == "settings" and state.settingsTab == "ai" and os.clock() - lastRefresh > 10 then
					lastRefresh = os.clock()
					AiBridge.refresh()
				end
			end)
			if not ok then
				warn("CheckpointLTC AI bridge recovered from an error: " .. tostring(problem))
				nextPoll = os.clock() + 20
			end
			task.wait(0.5)
		end
	end)
end

return AiBridge
