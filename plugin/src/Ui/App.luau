--!strict

local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local Actions = require(script.Parent.Parent.State.Actions)
local AiBridge = require(script.Parent.Parent.Studio.AiBridge)
local AiConnections = require(script.Parent.Screens.AiConnections)
local CommandBar = require(script.Parent.Components.CommandBar)
local Config = require(script.Parent.Parent.Config)
local Consolidation = require(script.Parent.Screens.Consolidation)
local Client = require(script.Parent.Parent.Api.Client)
local Files = require(script.Parent.Parent.Studio.Files)
local Drawer = require(script.Parent.Screens.Drawer)
local Dropdown = require(script.Parent.Components.Dropdown)
local Kit = require(script.Parent.Kit)
local ListView = require(script.Parent.Screens.ListView)
local Maid = require(script.Parent.Parent.Core.Maid)
local Overlay = require(script.Parent.Components.Overlay)
local Pages = require(script.Parent.Screens.Pages)
local PixelLock = require(script.Parent.Layout.PixelLock)
local ReportsModule = require(script.Parent.Parent.Studio.ReportsModule)
local Settings = require(script.Parent.Screens.Settings)
local Setup = require(script.Parent.Screens.Setup)
local Shell = require(script.Parent.Screens.Shell)
local Store = require(script.Parent.Parent.State.Store)
local Theme = require(script.Parent.Theme)
local TodoScanner = require(script.Parent.Parent.Studio.TodoScanner)
local Typography = require(script.Parent.Typography)

local App = {}

export type Handle = {
	titleBar: GuiObject,
	lock: PixelLock.PixelLock,
	openCommandBar: () -> (),
	addFromSelection: () -> (),
	focusComposer: () -> (),
	startTour: () -> (),
}

function App.mount(
	widget: any,
	plugin: Plugin,
	maid: Maid.Maid,
	host: GuiObject?,
	onClose: (() -> ())?,
	setPanelMode: ((any) -> ())?,
	stacking: any?
): Handle
	local viewport = Kit.scroll({
		Name = "Viewport",
		ScrollingDirection = Enum.ScrollingDirection.XY,
		VerticalScrollBarInset = Enum.ScrollBarInset.None,
		HorizontalScrollBarInset = Enum.ScrollBarInset.None,
		ScrollBarThickness = 5,
		Parent = host or widget,
	})
	maid:give(viewport)
	local background = Kit.surface("canvas", { Name = "CheckpointLTC", Parent = viewport })
	maid:give(background)
	local function fitViewport()
		local size = viewport.AbsoluteSize
		if size.X <= 0 or size.Y <= 0 then
			return
		end
		local width = Config.widget.minWidth
		local height = if Store.get().phase == "ready" then Config.widget.readyMinHeight else Config.widget.minHeight
		viewport.CanvasSize = UDim2.new(
			if size.X < width then 0 else 1,
			if size.X < width then width else 0,
			if size.Y < height then 0 else 1,
			if size.Y < height then height else 0
		)
	end
	maid:give(viewport:GetPropertyChangedSignal("AbsoluteSize"):Connect(fitViewport))
	fitViewport()
	maid:give(background:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		Typography.setColumnWidth(math.min(background.AbsoluteSize.X, 640))
	end))
	Typography.setColumnWidth(math.min(background.AbsoluteSize.X, 640))

	local lock = PixelLock.new(background, maid)
	local ctx: any = {
		maid = maid,
		plugin = plugin,
		lock = lock,
		onClose = onClose,
		setPanelMode = setPanelMode,
		stacking = stacking,
	}

	local titleBar = Shell.titleBar(ctx)
	titleBar.root.Size = UDim2.fromScale(1, 0.075)
	titleBar.root.ZIndex = 60
	titleBar.root.Parent = background
	local brandRule = Kit.frame({
		Position = UDim2.fromScale(0, 0.075),
		Size = UDim2.fromScale(1, 0.003),
		ZIndex = 61,
		Parent = background,
	})
	Kit.surface("brandBlue", { Size = UDim2.fromScale(0.7, 1), ZIndex = 61, Parent = brandRule })
	Kit.surface(
		"brandRed",
		{ Position = UDim2.fromScale(0.7, 0), Size = UDim2.fromScale(0.3, 1), ZIndex = 61, Parent = brandRule }
	)

	local offlineBar = Kit.surface("card", { Visible = false, ZIndex = 59, Parent = background })
	local offlineText = Kit.label({
		text = "",
		role = "hint",
		token = "warning",
		props = { Position = UDim2.fromScale(0.03, 0), Size = UDim2.fromScale(0.64, 1), ZIndex = 59 },
	})
	offlineText.Parent = offlineBar
	local offlineButton = Kit.hitbox({
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(0.98, 0),
		Size = UDim2.fromScale(0.3, 1),
		ZIndex = 60,
		Parent = offlineBar,
	})
	local offlineButtonText = Kit.label({
		text = "",
		role = "hint",
		token = "accent",
		align = Enum.TextXAlignment.Right,
		noPeek = true,
		props = { ZIndex = 60 },
	})
	offlineButtonText.Parent = offlineButton
	local offlineAction: (() -> ())? = nil
	maid:give(offlineButton.Activated:Connect(function()
		if offlineAction then
			offlineAction()
		end
	end))

	local function plural(count: number, one: string, many: string): string
		return string.format("%d %s", count, if count == 1 then one else many)
	end

	local function offlineLine(state: Store.State): (string?, string?, string, (() -> ())?)
		local status = state.offline
		if state.phase ~= "ready" then
			return nil, nil, "subtext", nil
		end
		if state.mode == "local" then
			if (state.localConflicts or 0) > 0 then
				return "Local changes need a choice", "Review", "warning", App.reviewLocalConflicts
			end
			if state.localStorageWarning then
				return "Local save needs attention. Keep this window open.", "Review", "warning", App.localStorageMenu
			end
			return if state.localStorageWarning
				then "Local save needs attention. Keep this window open."
				else "Local workspace · Saved on this computer",
				"Log in with Roblox",
				"subtext",
				Actions.startLogin
		end
		if status.conflicts > 0 then
			return if status.storageWarning
				then "Studio could not confirm saving. Keep this window open."
				else plural(status.conflicts, "task needs a choice", "tasks need a choice"),
				"Review",
				"warning",
				function()
					App.reviewConflicts()
				end
		end
		if status.attention > 0 then
			return if status.storageWarning
				then "Studio could not confirm saving. Keep this window open."
				else plural(status.attention, "draft needs attention", "drafts need attention"),
				"Review",
				"warning",
				App.reviewDrafts
		end
		if status.storageWarning then
			return "Studio could not confirm saving. Keep this window open.",
				"Retry save",
				"warning",
				Actions.retryOfflineSave
		end
		if (state.pendingRequests or 0) > 0 or state.requestStorageWarning then
			return if state.requestStorageWarning
				then "Studio could not confirm saving a request. Keep this window open."
				else plural(state.pendingRequests or 0, "request needs checking", "requests need checking"),
				"Review",
				"warning",
				App.reviewSavedRequests
		end
		if status.down and not RunService:IsRunning() and (state.display.offlineMode or status.waiting > 0) then
			return if status.waiting > 0
				then "Offline. " .. plural(status.waiting, "change", "changes") .. " waiting"
				else "Offline. Changes save on this computer",
				"Retry",
				"warning",
				Actions.syncNow
		end
		if status.syncing then
			return "Syncing " .. plural(status.waiting, "change", "changes"), nil, "subtext", nil
		end
		if status.waiting > 0 then
			return plural(status.waiting, "change", "changes") .. " waiting to sync",
				"Sync now",
				"subtext",
				Actions.syncNow
		end
		if (state.localConflicts or 0) > 0 then
			return "Saved local changes need a choice", "Review", "warning", App.reviewLocalConflicts
		end
		if state.localPending then
			return "Local work is ready to consolidate", "Review", "subtext", Actions.reviewConsolidation
		end
		return nil, nil, "subtext", nil
	end

	local bodyFrame =
		Kit.frame({ Position = UDim2.fromScale(0, 0.078), Size = UDim2.fromScale(1, 0.922), Parent = background })
	local sidebar = Shell.sidebar(ctx)
	sidebar.root.Parent = bodyFrame
	local main = Kit.frame({ Name = "Main", ClipsDescendants = true, Parent = bodyFrame })
	local scrim = Kit.frame({ BackgroundTransparency = 0.5, ZIndex = 44, Visible = false, Parent = bodyFrame })
	Theme.bind(scrim, "BackgroundColor3", "overlay")
	maid:give(Kit.hitbox({ ZIndex = 44, Parent = scrim }).Activated:Connect(function()
		Actions.toggleSidebar(false)
	end))
	Overlay.registerFloating(scrim, { sidebar.root })

	Overlay.mount(background, maid)
	Overlay.onHintsToggled(function()
		lock:contentChanged()
	end)

	local setup = Setup.new(ctx)
	setup.root.Parent = background
	setup.root.Position = UDim2.fromScale(0, 0.078)
	setup.root.Size = UDim2.fromScale(1, 0.922)

	ctx.openCommandBar = function()
		App.openCommandBar(ctx)
	end
	ctx.reviewSavedRequests = App.reviewSavedRequests
	ctx.copyLocalBackup = App.copyLocalBackup
	ctx.reviewLocalConflicts = App.reviewLocalConflicts
	ctx.scanTodos = function()
		task.spawn(function()
			Actions.toast("info", "Scanning scripts for TODO comments.")
			local found = TodoScanner.scan(200)
			Store.set({ todoResults = found })
			Actions.showView("todo")
		end)
	end
	local listView: any
	ctx.addFromSelection = function()
		local state = Store.get()
		if state.phase ~= "ready" or not state.detail then
			Actions.toast("info", "Open a list first, then select something in the Explorer.")
			return
		end
		if state.view ~= "list" then
			Actions.showView("list")
		end
		task.defer(function()
			listView.attachSelection()
		end)
	end
	ctx.insertReportsModule = function(key: string)
		local ok, message = ReportsModule.insert(key)
		Actions.toast(if ok then "success" else "error", message)
	end

	listView = ListView.new(ctx)
	listView.root.Parent = main
	local drawer = Drawer.new(ctx)
	drawer.root.Parent = main
	ctx.splitTask = function(item: any)
		drawer.openSplit(item)
	end
	ctx.autoAssignMenu = function()
		listView.autoAssignMenu()
	end
	Overlay.setToastAnchor(function()
		local state = Store.get()
		if state.phase == "ready" and state.view == "list" and bodyFrame.Visible then
			return listView.toastAnchor()
		end
		return nil
	end)
	local settingsView = Settings.new(ctx)
	settingsView.root.Parent = main
	local pages = {
		consolidation = Consolidation.new(ctx),
		myTasks = Pages.myTasks(ctx),
		notifications = Pages.notifications(ctx),
		search = Pages.search(ctx),
		trash = Pages.trash(ctx),
		activity = Pages.activity(ctx),
		inbox = Pages.inbox(ctx),
		todo = Pages.todo(ctx),
		people = Pages.people(ctx),
	}
	for _, page in pages do
		page.root.Parent = main
	end
	local emptyView = Kit.frame({ Parent = main })
	local emptyText = Kit.label({
		text = "Pick a list on the left, or press New list.",
		role = "body",
		token = "subtext",
		wrap = true,
		align = Enum.TextXAlignment.Center,
		props = { Size = UDim2.fromScale(0.8, 0.2), Position = UDim2.fromScale(0.1, 0.35) },
	})
	emptyText.Parent = emptyView

	ctx.startTour = function()
		App.tour({
			titleBar = titleBar,
			sidebar = sidebar.root,
			composer = listView.composerSlot,
			menu = listView.menuButton,
		})
	end
	ctx.showWhatsNew = function(force: boolean?)
		App.whatsNew({
			search = titleBar.searchButton,
			settings = titleBar.settingsButton,
			sidebar = sidebar.root,
			composer = listView.composerSlot,
			more = listView.menuButton,
		}, force == true)
	end
	ctx.widget = widget
	ctx.listView = listView
	ctx.drawer = drawer
	ctx.showAiText = AiConnections.showText
	AiBridge.start(ctx, maid)

	local lastAccent = ""
	local lastHints, lastTooltips = true, true
	local tourChecked = false
	local lastReady = false

	local function layout(state: Store.State): boolean
		local total = math.max(1, background.AbsoluteSize.Y)
		local short = total < Config.widget.shortHeight
		local barShare = Typography.lineHeight("label") * (if short then 1.5 else 2.1) / total
		local ruleShare = math.max(2, Typography.lineHeight("hint") * 0.1) / total
		titleBar.root.Size = UDim2.fromScale(1, barShare)
		brandRule.Position = UDim2.fromScale(0, barShare)
		brandRule.Size = UDim2.fromScale(1, ruleShare)
		local line, action, token, run = offlineLine(state)
		local stripShare = if line then Typography.lineHeight("hint") * 1.7 / total else 0
		offlineBar.Visible = line ~= nil
		offlineBar.Position = UDim2.fromScale(0, barShare + ruleShare)
		offlineBar.Size = UDim2.fromScale(1, stripShare)
		offlineText.Text = line or ""
		Theme.bind(offlineText, "TextColor3", token)
		offlineButton.Visible = action ~= nil
		offlineButtonText.Text = action or ""
		offlineAction = run
		bodyFrame.Position = UDim2.fromScale(0, barShare + ruleShare + stripShare)
		bodyFrame.Size = UDim2.fromScale(1, 1 - barShare - ruleShare - stripShare)
		setup.root.Position = bodyFrame.Position
		setup.root.Size = bodyFrame.Size
		local width = math.max(1, background.AbsoluteSize.X)
		local narrow = width < Config.widget.sidebarBreakpoint or short
		if narrow then
			local share = math.min(0.78, Config.widget.sidebarBreakpoint * 0.55 / width)
			sidebar.root.Size = UDim2.fromScale(share, 1)
			sidebar.root.Position = UDim2.fromScale(if state.sidebarOpen then 0 else -share, 0)
			sidebar.root.Visible = state.sidebarOpen
			scrim.Visible = state.sidebarOpen
			main.Position = UDim2.fromScale(0, 0)
			main.Size = UDim2.fromScale(1, 1)
		else
			sidebar.root.Size = UDim2.fromScale(0.3, 1)
			sidebar.root.Position = UDim2.fromScale(0, 0)
			sidebar.root.Visible = true
			scrim.Visible = false
			main.Position = UDim2.fromScale(0.3, 0)
			main.Size = UDim2.fromScale(0.7, 1)
		end
		return narrow
	end

	local function render(state: Store.State)
		local accent = state.prefs.accent or "brand"
		if accent ~= lastAccent then
			lastAccent = accent
			Theme.setAccent(accent)
		end
		Typography.setOptions(
			state.prefs.textSizing == "auto",
			tonumber(state.prefs.titleSize) or 1,
			tonumber(state.prefs.bodySize) or 1,
			tonumber(state.prefs.smallSize) or 1
		)
		if state.prefs.showHints ~= lastHints or state.prefs.showTooltips ~= lastTooltips then
			lastHints, lastTooltips = state.prefs.showHints, state.prefs.showTooltips
			Overlay.setPreferences(lastTooltips ~= false, lastHints ~= false)
		end

		local ready = state.phase == "ready"
		if ready ~= lastReady then
			lastReady = ready
			fitViewport()
		end
		local narrow = layout(state)
		titleBar.render(state, narrow)
		setup.root.Visible = not ready
		bodyFrame.Visible = ready
		if not ready then
			setup.render(state)
			return
		end
		sidebar.render(state)
		local view = state.view
		listView.root.Visible = view == "list"
		settingsView.root.Visible = view == "settings"
		emptyView.Visible = view == "empty"
		for name, page in pages do
			page.root.Visible = view == name
		end
		if view == "list" then
			listView.render(state)
		elseif view == "settings" then
			settingsView.render(state)
		elseif pages[view] then
			pages[view].render(state)
		end
		drawer.render(state)
		lock:contentChanged()
		Overlay.placeToasts()

		if not tourChecked and state.me and widget.Enabled then
			tourChecked = true
			task.delay(1, function()
				if not widget.Enabled then
					tourChecked = false
					return
				end
				local prefs = Store.get().prefs
				if not prefs.tourDone then
					ctx.startTour()
				elseif prefs.showWhatsNew and prefs.seenVersion ~= Config.whatsNew.version then
					ctx.showWhatsNew(false)
				end
			end)
		end
	end

	local scheduled = false
	local function scheduleRender()
		if scheduled then
			return
		end
		scheduled = true
		task.defer(function()
			scheduled = false
			if background.Parent then
				render(Store.get())
			end
		end)
	end

	local connection = Store.changed:connect(scheduleRender)
	maid:give(connection.disconnect)
	maid:give(Theme.onChanged(scheduleRender))
	maid:give(background:GetPropertyChangedSignal("AbsoluteSize"):Connect(scheduleRender))
	local toastConnection = Actions.toasted:connect(function(kind, text, action)
		Overlay.toast(kind, text, action)
	end)
	maid:give(toastConnection.disconnect)
	local loginPromptOpen = false
	maid:give(Actions.onlineRequired:connect(function()
		if loginPromptOpen then
			return
		end
		loginPromptOpen = true
		Overlay.confirm({
			title = "Log in to use this feature",
			body = "This feature needs an online account. Log in with Roblox to continue. Your local work will stay saved.",
			confirm = "Log in with Roblox",
			cancel = "Continue using locally",
			onConfirm = function()
				loginPromptOpen = false
				Actions.startLogin()
			end,
			onCancel = function()
				loginPromptOpen = false
			end,
		})
	end).disconnect)
	local contentConnection = Actions.contentChanged:connect(function()
		lock:contentChanged()
	end)
	maid:give(contentConnection.disconnect)

	local hovering = false
	maid:give(background.MouseEnter:Connect(function()
		hovering = true
	end))
	maid:give(background.MouseLeave:Connect(function()
		hovering = false
	end))
	local lastKeyAt = 0
	local function onKey(input: InputObject, processed: boolean)
		if not widget.Enabled or input.UserInputType ~= Enum.UserInputType.Keyboard then
			return
		end
		if os.clock() - lastKeyAt < 0.05 then
			return
		end
		local slash = input.KeyCode == Enum.KeyCode.Slash
			and not processed
			and hovering
			and UserInputService:GetFocusedTextBox() == nil
		if slash and Store.get().phase == "ready" then
			lastKeyAt = os.clock()
			ctx.openCommandBar()
		elseif input.KeyCode == Enum.KeyCode.Escape and not processed then
			lastKeyAt = os.clock()
			if Dropdown.isOpen() then
				Dropdown.close()
			elseif Store.get().drawerItemId then
				Actions.openDrawer(nil)
			end
		end
	end
	maid:give(UserInputService.InputBegan:Connect(onKey))
	maid:give(background.InputBegan:Connect(function(input)
		onKey(input, UserInputService:GetFocusedTextBox() ~= nil)
	end))

	maid:give(widget:GetPropertyChangedSignal("Enabled"):Connect(function()
		if widget.Enabled then
			lock:open()
			render(Store.get())
		else
			Dropdown.close()
			lock:close()
		end
	end))
	if widget.Enabled then
		lock:open()
	end
	render(Store.get())

	return {
		titleBar = titleBar.root,
		lock = lock,
		openCommandBar = ctx.openCommandBar,
		addFromSelection = ctx.addFromSelection,
		focusComposer = function()
			if Store.get().view ~= "list" then
				Actions.showView("list")
			end
			task.defer(function()
				listView.composer:focus()
			end)
		end,
		startTour = ctx.startTour,
	}
end

local function clip(text: string): string
	local flat = string.gsub(text, "%s+", " ")
	if utf8.len(flat) and (utf8.len(flat) :: number) > 90 then
		local cut = utf8.offset(flat, 88) or 88
		return string.sub(flat, 1, cut - 1) .. "…"
	end
	return flat
end

local function recoverSavedRequest(entry: any)
	Actions.recoverSavedRequest(entry, function(result)
		if result.ok or result.error.code ~= "needs_file" then
			return
		end
		Overlay.confirm({
			title = "Choose the original file",
			body = result.error.message .. " A different file will leave the saved request unchanged.",
			confirm = "Choose file",
			cancel = "Keep saved",
			tall = true,
			onConfirm = function()
				local epoch = Client.generation()
				task.spawn(function()
					local types = if entry.kind == "importList"
						then { "json", "md", "txt" }
						else { "mp4", "mov", "png", "jpg", "jpeg", "txt" }
					local maxBytes = if entry.kind == "importList"
						then 4 * 1024 * 1024
						else Config.fallbackLimits.attachmentMaxBytes
					local file, problem = Files.pick(types, maxBytes)
					if epoch ~= Client.generation() then
						return
					end
					if problem then
						Actions.toast("warning", problem)
					elseif file and Actions.supplySavedRequestFile(entry, file) then
						recoverSavedRequest(entry)
					end
				end)
			end,
		})
	end)
end

function App.reviewSavedRequests()
	Actions.refreshSavedRequests(true)
	local items: { Dropdown.Item } = {}
	for _, entry in Actions.savedRequests() do
		local label = if entry.kind == "createList"
			then "Create list: " .. (entry.input.title or "Untitled")
			elseif entry.kind == "duplicateList" then "Copy list"
			elseif entry.kind == "importList" then "Import list"
			else "Report: " .. ((entry.input.fields and entry.input.fields.title) or "Saved report")
		table.insert(items, {
			text = clip(label),
			items = function()
				return {
					{
						text = "Check or retry",
						run = function()
							Overlay.confirm({
								title = "Recover this request?",
								body = "Your current sign-in and access will be checked. Close the original Studio window before recovering a request saved in another session. The original request identity will be used.",
								confirm = "Check request",
								cancel = "Keep saved",
								tall = true,
								onConfirm = function()
									recoverSavedRequest(entry)
								end,
							})
						end,
					},
					{
						text = "Copy saved details",
						run = function()
							local ok, contents =
								pcall(game:GetService("HttpService").JSONEncode, game:GetService("HttpService"), entry)
							if not ok then
								Actions.toast("warning", "These saved details could not be displayed safely.")
								return
							end
							Overlay.prompt({
								title = "Saved request details",
								body = entry.message or "Keep a copy before dismissing an unresolved request.",
								placeholder = "Saved details",
								initial = contents,
								readOnly = true,
								multiline = true,
								maxLength = #contents,
								confirm = "Done",
							})
						end,
					},
					{ divider = true, text = "" },
					{
						text = "Dismiss saved request",
						danger = true,
						run = function()
							Overlay.confirm({
								title = "Dismiss this reminder?",
								body = "This removes the saved reminder on this computer. It does not cancel work already accepted by the server or delete its result. Check your lists or report status first to avoid starting another copy.",
								confirm = "Dismiss reminder",
								cancel = "Keep saved",
								danger = true,
								tall = true,
								onConfirm = function()
									Actions.dismissSavedRequest(entry)
								end,
							})
						end,
					},
				}
			end,
		})
	end
	if #items == 0 then
		Actions.toast("info", "There are no saved requests to recover.")
		return
	end
	Dropdown.open(items)
end

function App.copyLocalBackup()
	local contents = Actions.localBackup()
	if not contents then
		Actions.toast("info", "There is no local workspace to copy yet.")
		return
	end
	Overlay.prompt({
		title = "Local recovery copy",
		body = "Select and copy these contents into a JSON file on your computer. Keep this window open if a save has not been confirmed.",
		placeholder = "",
		initial = contents,
		readOnly = true,
		multiline = true,
		maxLength = #contents,
		confirm = "Done",
	})
end

function App.localStorageMenu()
	Dropdown.open({
		{ text = "Retry the local save", run = Actions.retryLocalSave },
		{ text = "", divider = true },
		{ text = "Copy a recovery backup", run = App.copyLocalBackup },
	})
end

function App.reviewLocalConflicts()
	local issue = Actions.localConflicts()[1]
	if not issue then
		return
	end
	local function show(value: any): string
		if value == nil then
			return "Not set"
		end
		if type(value) == "table" then
			return tostring(value.title or value.text or "A saved copy of this list")
		end
		return tostring(value)
	end
	Overlay.confirm({
		title = "Two local changes need a choice",
		body = "First saved: " .. show(issue.online) .. "\n\nOther saved: " .. show(issue.localValue),
		confirm = "Keep other saved",
		cancel = "Keep first saved",
		tall = true,
		onConfirm = function()
			Actions.resolveLocalConflict(issue, true)
		end,
		onCancel = function()
			Actions.resolveLocalConflict(issue, false)
		end,
	})
end

function App.reviewDrafts()
	local entry = Actions.offlineDrafts()[1]
	if not entry then
		return
	end
	local contents = game:GetService("HttpService"):JSONEncode(entry)
	Overlay.prompt({
		title = "Your saved draft",
		body = (entry.message or "This draft needs review.") .. " You can select and copy the saved details below.",
		placeholder = "Saved draft",
		initial = contents,
		readOnly = true,
		multiline = true,
		maxLength = #contents,
		confirm = "Continue",
		onConfirm = function()
			Overlay.confirm({
				title = "Retry this draft?",
				body = "Your current sign-in and list access will be checked again. Older drafts may need manual reconciliation if the original task no longer exists. Keep a copy if you are unsure.",
				confirm = "Retry draft",
				cancel = "Keep saved",
				tall = true,
				onConfirm = function()
					Actions.retryOfflineDraft(entry)
				end,
			})
		end,
	})
end

function App.reviewConflicts()
	local conflict = Actions.offlineConflicts()[1]
	if not conflict then
		return
	end
	local theirs = conflict.theirs
	local textChanged = conflict.mine.text ~= nil
	local mine = if textChanged then conflict.mine.text or "" else conflict.mine.notes or ""
	local other = if textChanged then tostring(theirs.text or "") else tostring(theirs.notes or "")
	local function next()
		task.delay(0.25, App.reviewConflicts)
	end
	Overlay.confirm({
		title = "Which version do you keep?",
		body = string.format(
			'Your saved draft changed %s to "%s". %s changed it to "%s".',
			if textChanged then "a task" else "a task's notes",
			clip(mine),
			Store.shortName(theirs.updatedBy),
			clip(if other == "" then "nothing" else other)
		),
		confirm = "Keep mine",
		cancel = "Keep theirs",
		tall = true,
		onConfirm = function()
			Actions.resolveConflict(conflict, true)
			next()
		end,
		onCancel = function()
			Actions.resolveConflict(conflict, false)
			next()
		end,
	})
end

function App.openCommandBar(ctx: any)
	CommandBar.open(function()
		local state = Store.get()
		local commands: { CommandBar.Command } = {}
		local function add(title: string, subtitle: string?, run: () -> ())
			table.insert(commands, { title = title, subtitle = subtitle, run = run })
		end
		if state.home then
			for _, group in { state.home.mine, state.home.assigned, state.home.opened } do
				for _, summary in group do
					add(summary.title, "List", function()
						Actions.openList(summary.id)
					end)
				end
			end
		end
		if state.detail then
			for _, item in state.detail.items do
				add(item.text, "Task in " .. state.detail.list.title, function()
					Actions.openDrawer(item.id)
				end)
			end
		end
		add("New list", "Action", function()
			Overlay.prompt({
				title = "New list",
				placeholder = "List name",
				confirm = "Create",
				maxLength = Store.limit("titleMaxLength", Config.fallbackLimits.titleMaxLength),
				onConfirm = function(text)
					Actions.createList(text, nil)
				end,
			})
		end)
		add("My tasks", "Action", function()
			Actions.showView("myTasks")
		end)
		add("Search all lists", "Action", function()
			Actions.showView("search")
		end)
		add("Link my selection to a new task", "Action", ctx.addFromSelection)
		add("Scan scripts for TODO comments", "Action", ctx.scanTodos)
		add("Undo my last change", "Action", Actions.undo)
		add("Trash", "Action", function()
			Actions.showView("trash")
		end)
		add("Settings", "Action", function()
			Actions.openSettings("preferences")
		end)
		add("Report a bug", "Support", function()
			Actions.openSettings("support")
		end)
		add("Plan and limits", "Settings", function()
			Actions.openSettings("plan")
		end)
		add("Replay the tour", "Help", ctx.startTour)
		add(if state.prefs.view == "board" then "Switch to list view" else "Switch to board view", "View", function()
			Actions.setPreference("view", if state.prefs.view == "board" then "list" else "board")
		end)
		add(if state.prefs.compact then "Turn off compact mode" else "Turn on compact mode", "View", function()
			Actions.setPreference("compact", not state.prefs.compact)
		end)
		local setMode = ctx.setPanelMode
		if setMode then
			local docked = state.display.panelMode == "dock"
			add(if docked then "Float the window" else "Dock it in Studio", "View", function()
				setMode(if docked then "float" else "dock")
			end)
		end
		add("Refresh", "Action", function()
			Actions.refresh(false)
		end)
		return commands
	end)
end

local tourSteps = {
	{
		key = "sidebar",
		title = "Your lists",
		body = "Lists you own, lists given to you and lists you opened by code live here. Lists pinned to this game sit at the top.",
	},
	{
		key = "titleBar",
		title = "Title bar",
		body = "Press / with the mouse over this window to search, see notifications, refresh, and open Settings. Hover any button to see what it does.",
	},
	{
		key = "composer",
		title = "Add tasks",
		body = "Type a task and press Enter or the arrow. Long tasks grow upward as you type. Double click a task to edit it right there.",
	},
	{
		key = "menu",
		title = "List actions",
		body = "Rename, pin to this game, export, scan TODO comments, see the activity log and more. Every task has its own ••• menu too.",
	},
}

function App.tour(targets: { [string]: any })
	local index = 0
	local function finish()
		Overlay.closeModal()
		Actions.setPreference("tourDone", true)
		App.whatsNew({}, false)
	end
	local function step()
		index += 1
		local entry = tourSteps[index]
		if not entry then
			finish()
			return
		end
		local target = targets[entry.key]
		local gui = if type(target) == "table" then target.root else target
		if entry.key == "sidebar" and gui and not gui.Visible then
			Actions.toggleSidebar(true)
			task.wait(0.1)
		end
		if entry.key ~= "sidebar" and Store.get().sidebarOpen then
			Actions.toggleSidebar(false)
			task.wait(0.1)
		end
		Overlay.highlight(
			gui,
			entry.title,
			entry.body,
			string.format("Step %d of %d", index, #tourSteps),
			step,
			finish,
			if index == #tourSteps then "Done" else "Next"
		)
	end
	step()
end

function App.whatsNew(_targets: { [string]: GuiObject }, force: boolean)
	local prefs = Store.get().prefs
	if not force and (not prefs.showWhatsNew or prefs.seenVersion == Config.whatsNew.version) then
		return
	end
	Overlay.notes({
		title = "What's new in " .. Config.whatsNew.version,
		subtitle = "Here's what's new.",
		bullets = Config.whatsNew.items,
		later = Config.whatsNew.later,
	})
	Actions.setPreference("seenVersion", Config.whatsNew.version)
end

return App
