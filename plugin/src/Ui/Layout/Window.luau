--!strict

local CoreGui = game:GetService("CoreGui")
local GuiService = game:GetService("GuiService")
local UserInputService = game:GetService("UserInputService")

local Auth = require(script.Parent.Parent.Parent.Api.Auth)
local Config = require(script.Parent.Parent.Parent.Config)
local Kit = require(script.Parent.Parent.Kit)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Signal = require(script.Parent.Parent.Parent.Core.Signal)
local Theme = require(script.Parent.Parent.Theme)

local Window = {}

export type Mode = "float" | "dock"
export type LayerMove = "behind" | "back" | "front" | "inFront"
export type Stacking = { below: number, above: number, level: number }

export type Window = {
	gui: ScreenGui,
	frame: Frame,
	host: Frame,
	attachDrag: (GuiObject) -> (),
	mode: () -> Mode,
	setMode: (Mode) -> (),
	modeChanged: Signal.Signal<Mode>,
	mouse: () -> Vector2,
	focusLost: Signal.Signal<>,
	stacking: () -> Stacking,
	restack: (LayerMove) -> (),
	layerChanged: Signal.Signal<number>,
}

local placementKey = "windowPlacement"
local modeKey = "panelMode"
local layerKey = "windowLayer"
local lowestOrder, highestOrder = -2147483648, 2147483647
local builtIn = {
	RobloxGui = true,
	RobloxPromptGui = true,
	RobloxLoadingGui = true,
	RobloxNetworkPauseNotification = true,
	PurchasePromptApp = true,
	TopBarApp = true,
	ImageLoader = true,
	ViewSelectorScreenGui = true,
	ThemeProvider = true,
	DevConsoleMaster = true,
	TeleportGui = true,
}
local minWidth, minHeight = 360, 440

local function viewport(gui: ScreenGui): Vector2
	local size = gui.AbsoluteSize
	return if size.X > 0 and size.Y > 0 then size else Vector2.new(1280, 720)
end

function Window.new(maid: Maid.Maid, plugin: Plugin): Window
	local gui = Instance.new("ScreenGui")
	gui.Name = Config.widgetId
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 50
	local savedLayer = Auth.getSetting(layerKey)
	if type(savedLayer) == "number" then
		gui.DisplayOrder = math.clamp(math.floor(savedLayer), lowestOrder, highestOrder)
	end
	gui.Enabled = false
	gui.Parent = CoreGui
	maid:give(gui)

	local saved = Auth.getSetting(placementKey)
	local frame = Kit.surface("canvas", {
		Name = "Window",
		Position = UDim2.fromScale(0.66, 0.1),
		Size = UDim2.fromScale(0.36, 0.8),
		Active = true,
		Parent = gui,
	})
	if type(saved) == "table" and #saved == 4 then
		frame.Position = UDim2.fromScale(saved[1], saved[2])
		frame.Size = UDim2.fromScale(saved[3], saved[4])
	end
	local edge = Kit.surface(
		"lineStrong",
		{ Position = UDim2.fromScale(-0.004, -0.003), Size = UDim2.fromScale(1.008, 1.006), ZIndex = 0, Parent = frame }
	)
	edge.Name = "Edge"
	local host = Kit.frame({ Name = "Host", ClipsDescendants = true, Parent = frame })

	local function clamp()
		local view = viewport(gui)
		local size = frame.AbsoluteSize
		local width = math.clamp(size.X, math.min(minWidth, view.X), view.X)
		local height = math.clamp(size.Y, math.min(minHeight, view.Y), view.Y)
		local x = math.clamp(frame.AbsolutePosition.X, 0, math.max(0, view.X - width))
		local y = math.clamp(frame.AbsolutePosition.Y, 0, math.max(0, view.Y - height))
		frame.Position = UDim2.fromScale(x / view.X, y / view.Y)
		frame.Size = UDim2.fromScale(width / view.X, height / view.Y)
	end

	local function save()
		Auth.setSetting(
			placementKey,
			{ frame.Position.X.Scale, frame.Position.Y.Scale, frame.Size.X.Scale, frame.Size.Y.Scale }
		)
	end

	local mode: Mode = if Auth.getSetting(modeKey) == "dock" then "dock" else "float"
	local modeChanged = Signal.new() :: Signal.Signal<Mode>
	local focusLost = Signal.new() :: Signal.Signal<>
	local layerChanged = Signal.new() :: Signal.Signal<number>
	maid:give(function()
		focusLost:destroy()
		layerChanged:destroy()
	end)
	maid:give(UserInputService.WindowFocusReleased:Connect(function()
		if mode == "float" then
			focusLost:fire()
		end
	end))

	local function otherLayers(): { number }
		local out = {}
		for _, child in CoreGui:GetChildren() do
			if child == gui or not child:IsA("ScreenGui") or not child.Enabled or builtIn[child.Name] then
				continue
			end
			if string.sub(child.Name, 1, 13) == "CheckpointLTC" then
				continue
			end
			for _, part in child:GetChildren() do
				if part:IsA("GuiObject") and part.Visible then
					table.insert(out, child.DisplayOrder)
					break
				end
			end
		end
		return out
	end

	local function stacking(): Stacking
		local mine = gui.DisplayOrder
		local below, above = 0, 0
		for _, order in otherLayers() do
			if order < mine then
				below += 1
			elseif order > mine then
				above += 1
			end
		end
		return { below = below, above = above, level = mine }
	end

	local function restack(move: LayerMove)
		local mine = gui.DisplayOrder
		local layers = otherLayers()
		if #layers == 0 then
			return
		end
		local lowest, highest = math.huge, -math.huge
		local nearBelow: number? = nil
		local nearAbove: number? = nil
		local tied = false
		for _, order in layers do
			lowest = math.min(lowest, order)
			highest = math.max(highest, order)
			if order == mine then
				tied = true
			elseif order < mine then
				nearBelow = math.max(nearBelow or order, order)
			else
				nearAbove = math.min(nearAbove or order, order)
			end
		end
		local target = mine
		if move == "behind" then
			if mine >= lowest then
				target = lowest - 1
			end
		elseif move == "inFront" then
			if mine <= highest then
				target = highest + 1
			end
		elseif move == "back" then
			if tied then
				target = mine - 1
			elseif nearBelow then
				target = nearBelow - 1
			end
		elseif move == "front" then
			if tied then
				target = mine + 1
			elseif nearAbove then
				target = nearAbove + 1
			end
		end
		target = math.clamp(target, lowestOrder, highestOrder)
		if target == mine then
			return
		end
		gui.DisplayOrder = target
		Auth.setSetting(layerKey, target)
		layerChanged:fire(target)
	end
	local dock: DockWidgetPluginGui? = nil
	local syncing = false

	local function ensureDock(): DockWidgetPluginGui
		local existing = dock
		if existing then
			return existing
		end
		local info = DockWidgetPluginGuiInfo.new(
			Enum.InitialDockState.Right,
			false,
			false,
			Config.widget.defaultWidth,
			Config.widget.defaultHeight,
			Config.widget.dockMinWidth,
			Config.widget.dockMinHeight
		)
		local created = plugin:CreateDockWidgetPluginGui(Config.widgetId .. "Dock", info)
		created.Name = Config.widgetId .. "Dock"
		created.Title = Config.productName
		created.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
		maid:give(created.WindowFocusReleased:Connect(function()
			if mode == "dock" then
				focusLost:fire()
			end
		end))
		maid:give(created:GetPropertyChangedSignal("Enabled"):Connect(function()
			if mode == "dock" and not syncing and gui.Enabled ~= created.Enabled then
				gui.Enabled = created.Enabled
			end
		end))
		dock = created
		return created
	end

	local function applyMode()
		if mode == "dock" then
			local widget = ensureDock()
			frame.Visible = false
			host.Parent = widget
			syncing = true
			widget.Enabled = gui.Enabled
			syncing = false
		else
			frame.Visible = true
			host.Parent = frame
			local widget = dock
			if widget then
				syncing = true
				widget.Enabled = false
				syncing = false
			end
		end
	end

	maid:give(gui:GetPropertyChangedSignal("Enabled"):Connect(function()
		local widget = dock
		if mode == "dock" and widget and widget.Enabled ~= gui.Enabled then
			syncing = true
			widget.Enabled = gui.Enabled
			syncing = false
		end
	end))

	if mode == "dock" then
		local widget = ensureDock()
		gui.Enabled = widget.Enabled
		applyMode()
	end

	local active: { mode: string, start: Vector2, position: Vector2, size: Vector2 }? = nil
	maid:give(UserInputService.InputChanged:Connect(function(input)
		local drag = active
		if not drag or input.UserInputType ~= Enum.UserInputType.MouseMovement then
			return
		end
		local view = viewport(gui)
		local mouse = UserInputService:GetMouseLocation()
		local delta = mouse - drag.start
		if drag.mode == "move" then
			local x = math.clamp(drag.position.X + delta.X, 0, math.max(0, view.X - frame.AbsoluteSize.X))
			local y = math.clamp(drag.position.Y + delta.Y, 0, math.max(0, view.Y - frame.AbsoluteSize.Y))
			frame.Position = UDim2.fromScale(x / view.X, y / view.Y)
		else
			local width = math.clamp(
				drag.size.X + delta.X,
				math.min(minWidth, view.X),
				math.max(math.min(minWidth, view.X), view.X - frame.AbsolutePosition.X)
			)
			local height = math.clamp(
				drag.size.Y + delta.Y,
				math.min(minHeight, view.Y),
				math.max(math.min(minHeight, view.Y), view.Y - frame.AbsolutePosition.Y)
			)
			frame.Size = UDim2.fromScale(width / view.X, height / view.Y)
		end
	end))
	maid:give(UserInputService.InputEnded:Connect(function(input)
		if active and input.UserInputType == Enum.UserInputType.MouseButton1 then
			active = nil
			save()
		end
	end))

	local function begin(kind: string)
		if mode ~= "float" then
			return
		end
		active = {
			mode = kind,
			start = UserInputService:GetMouseLocation(),
			position = frame.AbsolutePosition,
			size = frame.AbsoluteSize,
		}
	end

	local grip = Kit.frame({
		Name = "ResizeGrip",
		AnchorPoint = Vector2.new(1, 1),
		Position = UDim2.fromScale(1, 1),
		Size = UDim2.fromScale(0.05, 0.05),
		ZIndex = 200,
		Parent = frame,
	}, { Kit.square() })
	for index = 1, 3 do
		local bar = Kit.surface("dim", {
			AnchorPoint = Vector2.new(1, 1),
			Position = UDim2.fromScale(1 - (index - 1) * 0.3, 1),
			Size = UDim2.fromScale(0.16, 0.16 + (3 - index) * 0.3),
			ZIndex = 200,
			Parent = grip,
		})
		bar.Name = "Bar"
	end
	local gripHit = Kit.hitbox({ ZIndex = 201, Parent = grip })
	maid:give(gripHit.MouseButton1Down:Connect(function()
		begin("resize")
	end))

	maid:give(gui:GetPropertyChangedSignal("AbsoluteSize"):Connect(clamp))
	maid:give(gui:GetPropertyChangedSignal("Enabled"):Connect(function()
		if gui.Enabled then
			task.defer(clamp)
		end
	end))
	Theme.bind(frame, "BackgroundColor3", "canvas")

	return {
		gui = gui,
		frame = frame,
		host = host,
		attachDrag = function(target: GuiObject)
			maid:give(target.InputBegan:Connect(function(input)
				if input.UserInputType == Enum.UserInputType.MouseButton1 then
					begin("move")
				end
			end))
		end,
		mode = function()
			return mode
		end,
		setMode = function(nextMode: Mode)
			if nextMode == mode then
				return
			end
			mode = nextMode
			Auth.setSetting(modeKey, mode)
			active = nil
			applyMode()
			if mode == "float" and gui.Enabled then
				task.defer(clamp)
			end
			modeChanged:fire(mode)
		end,
		modeChanged = modeChanged,
		mouse = function(): Vector2
			local widget = dock
			if mode == "dock" and widget then
				return widget:GetRelativeMousePosition()
			end
			return UserInputService:GetMouseLocation() - GuiService:GetGuiInset()
		end,
		focusLost = focusLost,
		stacking = stacking,
		restack = restack,
		layerChanged = layerChanged,
	}
end

return Window
