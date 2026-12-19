--!strict

local Selection = game:GetService("Selection")
local UserInputService = game:GetService("UserInputService")

local Actions = require(script.State.Actions)
local App = require(script.Ui.App)
local Auth = require(script.Api.Auth)
local Client = require(script.Api.Client)
local Config = require(script.Config)
local Dropdown = require(script.Ui.Components.Dropdown)
local LinkFocus = require(script.Studio.LinkFocus)
local Links = require(script.Studio.Links)
local Maid = require(script.Core.Maid)
local Overlay = require(script.Ui.Components.Overlay)
local Store = require(script.State.Store)
local Theme = require(script.Ui.Theme)
local Window = require(script.Ui.Layout.Window)
local Time = require(script.Core.Time)

local maid = Maid.new()
maid:give(plugin.Unloading:Connect(function()
	Actions.shutdown()
	maid:destroy()
end))

Auth.init(plugin)
Links.init(plugin)
maid:give(Theme.start())

local toolbar = plugin:CreateToolbar(Config.toolbarName)
local button =
	toolbar:CreateButton(Config.widgetId, "Shared to do lists for your team", Config.icons.toolbar, Config.buttonText)
button.ClickableWhenViewportHidden = true

local window = Window.new(maid, plugin)
local widget = window.gui
Overlay.setMouseSource(window.mouse)
Actions.setDisplay("panelMode", window.mode())
maid:give(window.modeChanged:connect(function(mode)
	Actions.setDisplay("panelMode", mode)
end).disconnect)
Actions.setDisplay("layer", window.stacking().level)
maid:give(window.layerChanged:connect(function(level)
	Actions.setDisplay("layer", level)
end).disconnect)
maid:give(window.focusLost:connect(Dropdown.close).disconnect)
LinkFocus.start(maid)

local handle = App.mount(widget, plugin, maid, window.host, function()
	widget.Enabled = false
end, window.setMode, { info = window.stacking, move = window.restack })
window.attachDrag(handle.titleBar)

local badgeShown = false
local function setBadge(on: boolean)
	if on ~= badgeShown then
		badgeShown = on
		button.Icon = if on then Config.icons.toolbarBadge else Config.icons.toolbar
	end
end

maid:give(button.Click:Connect(function()
	widget.Enabled = not widget.Enabled
end))
local changesWaiting = false
local function refreshBadge()
	setBadge(changesWaiting or Actions.notificationCount(Store.get()) > 0)
end

local function syncButton()
	button:SetActive(widget.Enabled)
	if widget.Enabled then
		changesWaiting = false
	end
	refreshBadge()
end
maid:give(widget:GetPropertyChangedSignal("Enabled"):Connect(syncButton))
syncButton()

local function action(id: string, text: string, tip: string, run: () -> ())
	local pluginAction = plugin:CreatePluginAction(Config.actionPrefix .. id, text, tip, Config.icons.toolbar, true)
	maid:give(pluginAction.Triggered:Connect(run))
	maid:give(pluginAction)
end

action("TogglePanel", Config.productName .. ": Open or close", "Show or hide the panel", function()
	widget.Enabled = not widget.Enabled
end)
action("CommandBar", Config.productName .. ": Command bar", "Jump to any list, task or action", function()
	widget.Enabled = true
	handle.openCommandBar()
end)
action(
	"AddFromSelection",
	Config.productName .. ": Link selection to a new task",
	"Links what is selected, then you type the task",
	function()
		widget.Enabled = true
		handle.addFromSelection()
	end
)
action("NewTask", Config.productName .. ": New task", "Focus the new task box", function()
	widget.Enabled = true
	handle.focusComposer()
end)
action("Refresh", Config.productName .. ": Refresh", "Check for changes now", function()
	Actions.refresh(false)
end)
action("Undo", Config.productName .. ": Undo my last change", "Undo your last change on the open list", Actions.undo)

local booted = false
local function bootIfNeeded()
	if booted then
		return
	end
	booted = true
	Actions.boot()
end

local lastActivity = os.clock()
local function touched()
	lastActivity = os.clock()
end
maid:give(Selection.SelectionChanged:Connect(touched))
maid:give(widget:GetPropertyChangedSignal("Enabled"):Connect(touched))
maid:give(Store.changed:connect(function()
	refreshBadge()
end))
maid:give(Store.changed:connect(function(state)
	if state.lastChangeAt > lastActivity then
		touched()
	end
end).disconnect)

local lastRefresh = os.clock()
maid:give(widget:GetPropertyChangedSignal("Enabled"):Connect(function()
	Actions.setPanelOpen(widget.Enabled)
	bootIfNeeded()
	local state = Store.get()
	if
		widget.Enabled
		and booted
		and state.phase == "ready"
		and os.clock() - lastRefresh > (state.prefs.refreshSeconds or 30)
	then
		lastRefresh = os.clock()
		Actions.refresh(true)
	end
end))
Actions.setPanelOpen(widget.Enabled)
bootIfNeeded()

local function interval(): number
	local state = Store.get()
	local base = state.prefs.refreshSeconds or 30
	if not widget.Enabled then
		return base * Config.refresh.idleMultiplier * 2
	end
	if os.clock() - lastActivity > Config.refresh.idleAfterSeconds then
		return base * Config.refresh.idleMultiplier
	end
	return base
end

local presenceList: string? = nil
local lastPresenceAt = 0

local function presenceSpot(): { [string]: any }?
	local state = Store.get()
	if state.phase ~= "ready" or not widget.Enabled or not state.listId or not Client.hasSession() then
		return nil
	end
	local item = state.drawerItemId
	return {
		itemId = if item and string.sub(item, 1, 5) ~= "temp:" then item else nil,
		placeId = if game.PlaceId > 0 then game.PlaceId else nil,
	}
end

local lastMouse: Vector2? = nil
local function checkMouse()
	local ok, mouse = pcall(UserInputService.GetMouseLocation, UserInputService)
	if ok and mouse ~= lastMouse then
		if lastMouse then
			touched()
		end
		lastMouse = mouse
	end
end

local lastUnseen = 0
maid:give(task.spawn(function()
	while true do
		task.wait(5)
		checkMouse()
		local state = Store.get()
		if booted and state.phase == "ready" and os.clock() - lastRefresh >= interval() then
			lastRefresh = os.clock()
			if widget.Enabled then
				local spot = presenceSpot()
				if Actions.refresh(true, { presence = spot }) and spot then
					presenceList = state.listId
					lastPresenceAt = os.clock()
				end
			else
				Actions.refresh(true, { background = true })
			end
			task.wait(2)
			local after = Store.get()
			refreshBadge()
			local unseen = 0
			if after.home then
				for _, group in { after.home.mine, after.home.assigned, after.home.opened } do
					for _, summary in group do
						unseen += summary.unseen
					end
				end
			end
			if not widget.Enabled and unseen > lastUnseen and after.prefs.notifyChanges then
				changesWaiting = true
				refreshBadge()
			end
			lastUnseen = unseen
		end
	end
end))

maid:give(task.spawn(function()
	while true do
		task.wait(Config.refresh.presenceCheckSeconds)
		local spot = presenceSpot()
		local listId = Store.get().listId
		if spot and listId then
			local gap = if Actions.pollSupported()
				then Config.refresh.presenceAloneSeconds
				else Config.refresh.presenceSeconds
			if os.clock() - lastPresenceAt >= gap then
				presenceList = listId
				lastPresenceAt = os.clock()
				Client.putPresence(listId, spot.itemId, spot.placeId)
			end
		elseif presenceList and Client.hasSession() then
			Client.clearPresence(presenceList)
			presenceList = nil
		end
	end
end))

local reminded: { [string]: boolean } = {}
maid:give(task.spawn(function()
	while true do
		task.wait(Config.refresh.reminderCheckSeconds)
		local state = Store.get()
		if state.phase == "ready" then
			local now = Time.nowMs()
			for _, item in state.myTasks or {} do
				if item.dueAt and not item.done and item.dueAt - now < 3600000 and not reminded[item.id] then
					reminded[item.id] = true
					refreshBadge()
				end
			end
		end
	end
end))

maid:give(task.spawn(function()
	while true do
		task.wait(600)
		if Store.get().phase == "ready" then
			Actions.loadMyTasks()
		end
	end
end))
