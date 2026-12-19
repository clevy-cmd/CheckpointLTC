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

local runtimeId: string? = nil
local context: any = nil
local found: { any } = {}
local chosen: { [number]: boolean } = {}
local reminder = 0
local lastRefresh = 0
local refreshBusy = false
local refreshStatus = "idle"
local selectionTokens: { [Instance]: string } = setmetatable({}, { __mode = "k" }) :: any

local function requireResult(result: Client.Result): any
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
		ctx.listView.composer:setText("")
		ctx.listView.clearLink()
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
			local result = Client.addItem(state.listId, {
				text = item.text,
				link = Links.forScriptLine(item.script, item.line),
				label = "Scripting",
				section = "TODO",
				dueAt = if args.days > 0 then Time.endOfDayMs(args.days) else nil,
			})
			if not result.ok then
				return { addedItemIds = added, complete = false, message = result.error.message }
			end
			table.insert(added, result.data.item.id)
		end
		Actions.syncDetail()
		return { addedItemIds = added, complete = true }
	elseif name == "insertReportsModule" then
		local secret = requireResult(Client.ai("POST", "/secrets/" .. args.secretRef, {}))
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
		until not Store.get().detailLoading or os.clock() - started > 12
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
		local file, problem = Files.pick(types, if args.kind == "import" then 256 * 1024 else 10 * 1024 * 1024)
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
			local from = part * upload.chunkBytes + 1
			local sent = Client.uploadPart(
				upload.uploadId,
				part,
				Base64.encode(file.contents, from, from + upload.chunkBytes - 1)
			)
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

function AiBridge.status(): string
	return refreshStatus
end

function AiBridge.refresh()
	if refreshBusy then
		return
	end
	refreshBusy = true
	refreshStatus = "loading"
	task.spawn(function()
		local ok, result = pcall(Client.ai, "GET", "/connections")
		refreshBusy = false
		refreshStatus = if not ok
			then "failed"
			else if result.ok then "loaded:" .. typeof(result.data) else result.error.code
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
	task.spawn(function()
		local result = Client.ai(method, path, fields)
		if result.ok then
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
	local alive = true
	maid:give(function()
		alive = false
		runtimeId = nil
	end)
	task.spawn(function()
		local lastUser = 0
		while alive do
			local state = Store.get()
			if state.phase == "ready" then
				if lastUser ~= state.userId then
					runtimeId = nil
					lastUser = state.userId
				end
				if not runtimeId then
					local result = Client.ai(
						"POST",
						"/runtimes",
						{ placeId = game.PlaceId, label = game.Name, version = Config.version }
					)
					if result.ok then
						runtimeId = result.data.studioSessionId
					end
				end
				local current = runtimeId
				if current then
					local polled = Client.ai("POST", "/runtimes/" .. current .. "/poll", { placeId = game.PlaceId })
					if polled.ok then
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
							Client.ai("POST", "/runtimes/" .. current .. "/finish", {
								commandId = command.commandId,
								succeeded = succeeded,
								result = if succeeded then result else { message = tostring(result) },
							})
						end
					elseif polled.error.code == "not_found" or polled.error.code == "conflict" then
						runtimeId = nil
					end
				end
				if state.view == "settings" and state.settingsTab == "ai" and os.clock() - lastRefresh > 10 then
					lastRefresh = os.clock()
					AiBridge.refresh()
				end
			else
				runtimeId = nil
			end
			task.wait(3)
		end
	end)
end

return AiBridge
