--!strict

local Config = require(script.Parent.Parent.Parent.Config)
local Kit = require(script.Parent.Parent.Kit)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Theme = require(script.Parent.Parent.Theme)
local TextChunks = require(script.Parent.Parent.Parent.Core.TextChunks)

local GuiService = game:GetService("GuiService")
local TextService = game:GetService("TextService")
local UserInputService = game:GetService("UserInputService")

local Overlay = {}

local layer: Frame? = nil
local tooltipFrame: Frame? = nil
local tooltipLabel: TextLabel? = nil
local toastStack: Frame? = nil
local showTooltips = true
local showHints = true
local hints: { [TextLabel]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local onHintsChanged: (() -> ())? = nil
local modalMaid: Maid.Maid? = nil
local modalRoot: GuiObject? = nil
local toastCounter = 0
local floating: { [GuiObject]: { Instance } } = setmetatable({}, { __mode = "k" }) :: any
local toastAnchor: (() -> number?)? = nil

function Overlay.mount(root: GuiObject, maid: Maid.Maid)
	local frame = Kit.frame({ Name = "Overlay", ZIndex = 100, Parent = root })
	layer = frame

	local tip = Kit.surface(
		"tooltip",
		{ Visible = false, ZIndex = 140, Size = UDim2.fromScale(0.4, 0.05), Parent = frame },
		{}
	)
	local tipText = Kit.label({
		text = "",
		role = "meta",
		token = "tooltipText",
		align = Enum.TextXAlignment.Center,
		noPeek = true,
		props = { ZIndex = 141 },
	})
	tipText.Parent = tip
	tooltipFrame = tip
	tooltipLabel = tipText

	local stack = Kit.frame({
		AnchorPoint = Vector2.new(0.5, 1),
		Position = UDim2.fromScale(0.5, 0.97),
		Size = UDim2.fromScale(0.92, 0.5),
		ZIndex = 130,
		Parent = frame,
	}, { Kit.list(Enum.FillDirection.Vertical, Enum.HorizontalAlignment.Center, Enum.VerticalAlignment.Bottom, 0.015) })
	toastStack = stack
	maid:give(frame)
	maid:give(frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		Overlay.placeToasts()
	end))
	Overlay.enablePeek(tip, tipText, frame)
end

function Overlay.setPreferences(tooltips: boolean, hintsOn: boolean)
	showTooltips = tooltips
	if hintsOn ~= showHints then
		showHints = hintsOn
		for label in hints do
			label.Visible = showHints
		end
		if onHintsChanged then
			onHintsChanged()
		end
	end
end

function Overlay.onHintsToggled(callback: () -> ())
	onHintsChanged = callback
end

function Overlay.hintsVisible(): boolean
	return showHints
end

function Overlay.registerHint(label: TextLabel)
	hints[label] = true
	label.Visible = showHints
end

local function toLayer(position: Vector2, size: Vector2): (UDim2, UDim2)
	local frame = layer :: Frame
	local origin = frame.AbsolutePosition
	local total = frame.AbsoluteSize
	return UDim2.fromScale((position.X - origin.X) / total.X, (position.Y - origin.Y) / total.Y),
		UDim2.fromScale(size.X / total.X, size.Y / total.Y)
end

function Overlay.enablePeek(tip: Frame, tipText: TextLabel, frame: Frame)
	local peekToken = 0
	Kit.peek = function(label: TextLabel, entering: boolean)
		peekToken += 1
		if not entering then
			tip.Visible = false
			return
		end
		if Overlay.isCovered(label) then
			return
		end
		local mine = peekToken
		task.delay(Config.interaction.tooltipDelay, function()
			if mine ~= peekToken or not label.Parent or label.TextFits or Overlay.isCovered(label) then
				return
			end
			local size = tipText.TextSize
			local maxWidth = math.max(60, frame.AbsoluteSize.X - 16)
			local ok, bounds = pcall(
				TextService.GetTextSize,
				TextService,
				label.Text,
				size,
				Enum.Font.BuilderSans,
				Vector2.new(maxWidth * 0.86, 100000)
			)
			local textSize = if ok then bounds else Vector2.new(maxWidth, size * 4)
			local width = math.min(maxWidth, textSize.X / 0.86 + size)
			local height = (textSize.Y + size) / 0.86
			local x = math.clamp(
				label.AbsolutePosition.X,
				frame.AbsolutePosition.X + 8,
				math.max(frame.AbsolutePosition.X + 8, frame.AbsolutePosition.X + frame.AbsoluteSize.X - width - 8)
			)
			local below = label.AbsolutePosition.Y + label.AbsoluteSize.Y + 4
			local y = if below + height > frame.AbsolutePosition.Y + frame.AbsoluteSize.Y
				then math.max(frame.AbsolutePosition.Y + 4, label.AbsolutePosition.Y - height - 4)
				else below
			local position, area = toLayer(Vector2.new(x, y), Vector2.new(width, height))
			tipText.TextWrapped = true
			tipText.TextXAlignment = Enum.TextXAlignment.Left
			tipText.Text = label.Text
			tip.Position = position
			tip.Size = area
			tip.Visible = true
		end)
	end
end

function Overlay.tooltip(target: GuiObject, text: string, shortcut: string?, maid: Maid.Maid)
	local token = 0
	local full = if shortcut then text .. "   " .. shortcut else text
	maid:give(target.MouseEnter:Connect(function()
		token += 1
		if Overlay.isCovered(target) then
			return
		end
		local mine = token
		task.delay(Config.interaction.tooltipDelay, function()
			local tip, label, frame = tooltipFrame, tooltipLabel, layer
			if
				mine ~= token
				or not showTooltips
				or not tip
				or not label
				or not frame
				or not target.Parent
				or Overlay.isCovered(target)
			then
				return
			end
			label.TextWrapped = false
			label.TextXAlignment = Enum.TextXAlignment.Center
			label.Text = full
			local width =
				math.min(math.max(80, #full * label.TextSize * 0.55 + 24), math.max(40, frame.AbsoluteSize.X - 8))
			local height = label.TextSize * 2.1
			local x = math.clamp(
				target.AbsolutePosition.X + target.AbsoluteSize.X / 2 - width / 2,
				frame.AbsolutePosition.X + 4,
				math.max(frame.AbsolutePosition.X + 4, frame.AbsolutePosition.X + frame.AbsoluteSize.X - width - 4)
			)
			local below = target.AbsolutePosition.Y + target.AbsoluteSize.Y + 6
			local y = if below + height > frame.AbsolutePosition.Y + frame.AbsoluteSize.Y
				then target.AbsolutePosition.Y - height - 6
				else below
			local position, size = toLayer(Vector2.new(x, y), Vector2.new(width, height))
			tip.Position = position
			tip.Size = size
			tip.Visible = true
		end)
	end))
	local function hide()
		token += 1
		if tooltipFrame then
			tooltipFrame.Visible = false
		end
	end
	maid:give(target.MouseLeave:Connect(hide))
	maid:give(target.Destroying:Connect(hide))
end

export type ToastAction = { label: string, run: () -> () }

function Overlay.setToastAnchor(getter: () -> number?)
	toastAnchor = getter
	Overlay.placeToasts()
end

function Overlay.placeToasts()
	local stack, frame = toastStack, layer
	if not stack or not frame then
		return
	end
	local total = frame.AbsoluteSize.Y
	local y = if toastAnchor then toastAnchor() else nil
	if y and total > 0 then
		local scale = (y - frame.AbsolutePosition.Y) / total - 0.012
		stack.Position = UDim2.fromScale(0.5, math.clamp(scale, 0.3, 0.97))
	else
		stack.Position = UDim2.fromScale(0.5, 0.97)
	end
end

function Overlay.toast(kind: string, text: string, action: ToastAction?)
	local stack = toastStack
	if not stack then
		return
	end
	Overlay.placeToasts()
	toastCounter += 1
	local token = if kind == "error"
		then "dangerSoft"
		elseif kind == "success" then "successSoft"
		elseif kind == "warning" then "warningSoft"
		else "card"
	local card = Kit.surface(
		token,
		{ Size = UDim2.fromScale(1, 0.16), LayoutOrder = toastCounter, ZIndex = 131, Parent = stack },
		{}
	)
	Kit.hitbox({ ZIndex = 131, Parent = card })
	Overlay.registerFloating(card)
	local message = Kit.label({
		text = text,
		role = "meta",
		wrap = true,
		props = { Size = UDim2.fromScale(if action then 0.72 else 0.9, 1), ZIndex = 132 },
	})
	message.Parent = card
	local close = Kit.hitbox({
		Position = UDim2.fromScale(0.92, 0),
		Size = UDim2.fromScale(0.08, 1),
		ZIndex = 133,
		Parent = card,
	})
	Kit.icon(Config.icons.close, "subtext", { ZIndex = 134, Parent = close })
	local alive = true
	local function dismiss()
		if alive then
			alive = false
			card:Destroy()
		end
	end
	close.Activated:Connect(dismiss)
	if action then
		local button = Kit.hitbox({
			Text = action.label,
			Position = UDim2.fromScale(0.72, 0.15),
			Size = UDim2.fromScale(0.19, 0.7),
			ZIndex = 133,
			Parent = card,
		})
		button.BackgroundTransparency = 0
		Theme.bind(button, "BackgroundColor3", "accent")
		Theme.bind(button, "TextColor3", "accentText")
		button.FontFace = message.FontFace
		button.TextSize = message.TextSize
		button.Activated:Connect(function()
			dismiss()
			action.run()
		end)
	end
	local children = {}
	for _, child in stack:GetChildren() do
		if child:IsA("Frame") then
			table.insert(children, child)
		end
	end
	if #children > 3 then
		(children[1] :: Frame):Destroy()
	end
	task.delay(Config.interaction.toastSeconds + (if action then 7 else 0), dismiss)
end

local function holdScrolling(maid: Maid.Maid, keep: Instance)
	local host = layer and layer.Parent
	if not host then
		return
	end
	local paused: { ScrollingFrame } = {}
	local function pause(item: Instance)
		if item:IsA("ScrollingFrame") and item.ScrollingEnabled and not item:IsDescendantOf(keep) then
			item.ScrollingEnabled = false
			table.insert(paused, item)
		end
	end
	for _, item in host:GetDescendants() do
		pause(item)
	end
	maid:give(host.DescendantAdded:Connect(pause))
	maid:give(function()
		for _, item in paused do
			item.ScrollingEnabled = true
		end
	end)
end

local function closeModal()
	modalRoot = nil
	if modalMaid then
		modalMaid:destroy()
		modalMaid = nil
	end
end

function Overlay.registerFloating(frame: GuiObject, above: { Instance }?)
	floating[frame] = above or {}
end

function Overlay.unregisterFloating(frame: GuiObject)
	floating[frame] = nil
end

local function shown(frame: GuiObject): boolean
	local node: Instance? = frame
	while node and node:IsA("GuiObject") do
		if not node.Visible then
			return false
		end
		node = node.Parent
	end
	return node ~= nil
end

local function under(frame: GuiObject, point: Vector2): boolean
	local position, size = frame.AbsolutePosition, frame.AbsoluteSize
	return point.X >= position.X
		and point.X <= position.X + size.X
		and point.Y >= position.Y
		and point.Y <= position.Y + size.Y
end

local mouseSource: (() -> Vector2)? = nil

function Overlay.setMouseSource(source: () -> Vector2)
	mouseSource = source
end

function Overlay.mouse(): Vector2
	if mouseSource then
		return mouseSource()
	end
	local inset = GuiService:GetGuiInset()
	return UserInputService:GetMouseLocation() - inset
end

function Overlay.hideTooltip()
	if tooltipFrame then
		tooltipFrame.Visible = false
	end
end

function Overlay.isCovered(target: Instance): boolean
	local root = modalRoot
	if root ~= nil and root.Parent ~= nil then
		return not target:IsDescendantOf(root)
	end
	if layer and target:IsDescendantOf(layer) then
		return false
	end
	local point = Overlay.mouse()
	for frame, above in floating do
		if frame.Parent and not target:IsDescendantOf(frame) and shown(frame) and under(frame, point) then
			local onTop = false
			for _, other in above do
				if target:IsDescendantOf(other) then
					onTop = true
				end
			end
			if not onTop then
				return true
			end
		end
	end
	return false
end

Overlay.closeModal = closeModal

function Overlay.modalCard(heightScale: number): (Frame, Maid.Maid)
	closeModal()
	local maid = Maid.new()
	modalMaid = maid
	local dim = Kit.frame({ BackgroundTransparency = 0.45, ZIndex = 110, Parent = layer })
	Theme.bind(dim, "BackgroundColor3", "overlay")
	modalRoot = dim
	local blocker = Kit.hitbox({ ZIndex = 111, Parent = dim })
	maid:give(blocker.Activated:Connect(closeModal))
	maid:give(dim)
	holdScrolling(maid, dim)
	local card = Kit.surface("canvas", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromScale(0.88, heightScale),
		ZIndex = 112,
		Parent = dim,
	}, { Kit.paddingXY(0.05, 0.04) })
	Kit.hitbox({ ZIndex = 112, Parent = card })
	return card, maid
end

function Overlay.notes(options: {
	title: string,
	subtitle: string,
	bullets: { string },
	later: { title: string, items: { string } }?,
})
	local card, maid = Overlay.modalCard(if options.later then 0.88 else 0.62)
	local title = Kit.label({
		text = options.title,
		role = "title",
		props = { Size = UDim2.fromScale(0.84, 0.1), ZIndex = 113 },
	})
	title.Parent = card
	local subtitle = Kit.label({
		text = options.subtitle,
		role = "meta",
		token = "subtext",
		props = { Position = UDim2.fromScale(0, 0.1), Size = UDim2.fromScale(0.84, 0.07), ZIndex = 113 },
	})
	subtitle.Parent = card

	local close = Kit.hitbox({
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0),
		Size = UDim2.fromScale(0.1, 0.1),
		ZIndex = 114,
		Parent = card,
	})
	Kit.square().Parent = close
	local x = Kit.icon(Config.icons.close, "subtext", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromScale(0.6, 0.6),
		ZIndex = 115,
	})
	x.Parent = close
	maid:give(close.Activated:Connect(closeModal))

	local list = Kit.create("ScrollingFrame", {
		Position = UDim2.fromScale(0, 0.2),
		Size = UDim2.fromScale(1, 0.8),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		ScrollBarThickness = 3,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		CanvasSize = UDim2.fromOffset(0, 0),
		ZIndex = 113,
		Parent = card,
	})
	local entries: { { text: string, heading: boolean?, muted: boolean?, divided: boolean } } = {}
	for index, text in options.bullets do
		table.insert(entries, { text = text, divided = index > 1 })
	end
	if options.later then
		table.insert(entries, { text = options.later.title, heading = true, divided = false })
		for index, text in options.later.items do
			table.insert(entries, { text = text, muted = true, divided = index > 1 })
		end
	end

	local rows = {}
	for _, entry in entries do
		local text = entry.text
		local line: Frame? = nil
		if entry.heading then
			local row = Kit.frame({ ZIndex = 113, Parent = list })
			local body = Kit.label({
				text = text,
				role = "label",
				token = "accent",
				yAlign = Enum.TextYAlignment.Center,
				props = { Position = UDim2.fromScale(0.06, 0), Size = UDim2.fromScale(0.94, 1), ZIndex = 113 },
			})
			body.Parent = row
			table.insert(rows, { row = row, body = body, text = text, line = nil, heading = true })
			continue
		end
		if entry.divided then
			line = Kit.separator({ ZIndex = 113, Parent = list })
		end
		local row = Kit.frame({ ZIndex = 113, Parent = list })
		local dot = Kit.label({
			text = if entry.muted then "◇" else "•",
			role = "body",
			token = if entry.muted then "subtext" else "accent",
			align = Enum.TextXAlignment.Right,
			yAlign = Enum.TextYAlignment.Top,
			noPeek = true,
			props = { Size = UDim2.fromScale(0.06, 1), ZIndex = 113 },
		})
		dot.Parent = row
		local body = Kit.label({
			text = text,
			role = "body",
			token = if entry.muted then "subtext" else "text",
			wrap = true,
			yAlign = Enum.TextYAlignment.Top,
			props = { Position = UDim2.fromScale(0.06, 0), Size = UDim2.fromScale(0.94, 1), ZIndex = 113 },
		})
		body.Parent = row
		table.insert(rows, { row = row, body = body, text = text, line = line, heading = false })
	end

	local function layout()
		local width = list.AbsoluteSize.X
		local height = list.AbsoluteSize.Y
		if width <= 0 or height <= 0 then
			return
		end
		local heights = {}
		local gaps = {}
		local gap = (rows[1] and rows[1].body.TextSize or 16) * 0.9
		local total = 0
		for index, entry in rows do
			local size = entry.body.TextSize
			gaps[index] = if index == 1
				then 0
				elseif entry.heading then gap * 1.8
				elseif rows[index - 1].heading then gap * 0.3
				else gap
			total += gaps[index]
			if entry.heading then
				heights[index] = size * 1.6
				total += heights[index]
				continue
			end
			local ok, bounds = pcall(
				TextService.GetTextSize,
				TextService,
				entry.text,
				size,
				Enum.Font.BuilderSans,
				Vector2.new(width * 0.94 * 0.86, 100000)
			)
			local textHeight = if ok then bounds.Y else size * 3
			heights[index] = (textHeight + size * 0.3) / 0.9
			total += heights[index]
		end
		local inner = width - list.ScrollBarThickness
		list.CanvasSize = UDim2.fromOffset(0, total)
		local y = 0
		for index, entry in rows do
			local line = entry.line
			if line then
				line.Position = UDim2.fromOffset(math.floor(inner * 0.1), math.floor(y + gaps[index] / 2))
				line.Size = UDim2.fromOffset(math.floor(inner * 0.8), 1)
			end
			y += gaps[index]
			entry.row.Position = UDim2.fromOffset(0, math.floor(y))
			entry.row.Size = UDim2.fromOffset(inner, math.ceil(heights[index]))
			y += heights[index]
		end
	end
	maid:give(list:GetPropertyChangedSignal("AbsoluteSize"):Connect(layout))
	task.defer(layout)
end

export type ConfirmOptions = {
	title: string,
	body: string,
	confirm: string,
	danger: boolean?,
	onConfirm: () -> (),
	cancel: string?,
	onCancel: (() -> ())?,
	tall: boolean?,
}

function Overlay.confirm(options: ConfirmOptions)
	local card, maid = Overlay.modalCard(if options.tall then 0.5 else 0.34)
	local title = Kit.label({
		text = options.title,
		role = "title",
		token = if options.danger then "danger" else "text",
		props = { Size = UDim2.fromScale(1, 0.22), ZIndex = 113 },
	})
	title.Parent = card
	local body = Kit.label({
		text = options.body,
		role = "body",
		token = "subtext",
		wrap = true,
		yAlign = Enum.TextYAlignment.Top,
		props = { Position = UDim2.fromScale(0, 0.24), Size = UDim2.fromScale(1, 0.46), ZIndex = 113 },
	})
	body.Parent = card
	local function makeButton(text: string, danger: boolean, primary: boolean, x: number, onClick: () -> ())
		local button = Kit.hitbox({
			Text = text,
			Position = UDim2.fromScale(x, 0.74),
			Size = UDim2.fromScale(0.48, 0.24),
			ZIndex = 114,
			Parent = card,
		})
		button.BackgroundTransparency = 0
		Theme.bind(button, "BackgroundColor3", if danger then "danger" elseif primary then "accent" else "card")
		Theme.bind(button, "TextColor3", if danger then "dangerText" elseif primary then "accentText" else "text")
		button.FontFace = title.FontFace
		button.TextSize = body.TextSize
		maid:give(button.Activated:Connect(onClick))
	end
	makeButton(options.cancel or "Cancel", false, false, 0, function()
		closeModal()
		if options.onCancel then
			options.onCancel()
		end
	end)
	makeButton(options.confirm, options.danger == true, true, 0.52, function()
		closeModal()
		options.onConfirm()
	end)
end

export type PromptOptions = {
	title: string,
	body: string?,
	placeholder: string,
	confirm: string,
	initial: string?,
	maxLength: number,
	readOnly: boolean?,
	review: boolean?,
	multiline: boolean?,
	onConfirm: ((string) -> ())?,
}

function Overlay.prompt(options: PromptOptions)
	local chunks = if options.readOnly then TextChunks.split(options.initial or "") else { options.initial or "" }
	local page = 1
	local paged = #chunks > 1
	local multiline = options.multiline == true or paged
	local bodyText = if paged
		then (if options.review
			then "Review every numbered part. "
			else "Copy every part in order into one file. Add no spaces or line breaks between parts. ") .. (options.body or "")
		else options.body
	local compact = options.readOnly == true and options.review ~= true
	local card, maid = Overlay.modalCard(if multiline then 0.66 else 0.4)
	local titleHeight = if multiline then 0.11 else 0.18
	local bodyHeight = if multiline then 0.14 else 0.22
	local fieldTop = if multiline then 0.27 else 0.42
	local fieldHeight = if multiline then 0.55 else 0.26
	local buttonTop = if multiline then 0.85 else 0.76
	local buttonHeight = if multiline then 0.14 else 0.22
	local title = Kit.label({
		text = options.title,
		role = "title",
		wrap = compact,
		props = { Size = UDim2.fromScale(1, titleHeight), ZIndex = 113 },
	})
	title.Parent = card
	local bodyLabel: TextLabel? = nil
	if bodyText then
		local body = Kit.label({
			text = bodyText,
			role = "meta",
			token = "subtext",
			wrap = true,
			props = { Position = UDim2.fromScale(0, titleHeight), Size = UDim2.fromScale(1, bodyHeight), ZIndex = 113 },
		})
		body.Parent = card
		bodyLabel = body
	end
	local field = Kit.surface("input", {
		Position = UDim2.fromScale(0, fieldTop),
		Size = UDim2.fromScale(1, fieldHeight),
		ZIndex = 113,
		Parent = card,
	}, {})
	local fieldScroll = Kit.scroll({ ZIndex = 114, ScrollBarThickness = 4, Parent = field })
	local inputPaddingScale = if multiline then 0.03 else 0.05
	local inputPadding = Kit.padding(inputPaddingScale)
	local input = Kit.create("TextBox", {
		BackgroundTransparency = 1,
		Size = UDim2.fromScale(1, 1),
		Text = chunks[page],
		PlaceholderText = options.placeholder,
		ClearTextOnFocus = false,
		TextEditable = not options.readOnly,
		MultiLine = multiline,
		TextWrapped = true,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = if multiline then Enum.TextYAlignment.Top else Enum.TextYAlignment.Center,
		ZIndex = 114,
		Parent = fieldScroll,
	}, { inputPadding })
	input.FontFace = title.FontFace
	input.TextSize = math.max(12, title.TextSize - 3)
	Theme.bind(input, "TextColor3", "text")
	Theme.bind(input, "PlaceholderColor3", "dim")
	local function textHeight(text: string): number
		local width = math.max(1, fieldScroll.AbsoluteSize.X * 0.9 - fieldScroll.ScrollBarThickness)
		local ok, bounds = pcall(
			TextService.GetTextSize,
			TextService,
			if text == "" then " " else text,
			input.TextSize,
			Enum.Font.BuilderSans,
			Vector2.new(width, 100000)
		)
		return if ok then bounds.Y else input.TextSize
	end
	local function fitInput()
		local view = fieldScroll.AbsoluteSize.Y
		local needed = textHeight(input.Text) + input.TextSize * 1.2
		local verticalPadding = if view > 0 then inputPaddingScale * math.min(1, view / needed) else inputPaddingScale
		inputPadding.PaddingTop = UDim.new(verticalPadding, 0)
		inputPadding.PaddingBottom = UDim.new(verticalPadding, 0)
		if view > 0 and needed > view then
			fieldScroll.CanvasSize = UDim2.fromOffset(0, needed)
			input.Size = UDim2.new(1, 0, 0, needed)
			input.TextYAlignment = Enum.TextYAlignment.Top
		else
			fieldScroll.CanvasSize = UDim2.fromScale(0, 0)
			input.Size = UDim2.fromScale(1, 1)
			input.TextYAlignment = if multiline then Enum.TextYAlignment.Top else Enum.TextYAlignment.Center
		end
	end
	local function followCursor()
		if fieldScroll.CanvasSize.Y.Offset <= 0 or input.CursorPosition < 1 then
			return
		end
		local y = textHeight(string.sub(input.Text, 1, input.CursorPosition - 1))
		local view = fieldScroll.AbsoluteSize.Y
		local top = fieldScroll.CanvasPosition.Y
		if y > top + view - input.TextSize then
			fieldScroll.CanvasPosition = Vector2.new(0, y - view + input.TextSize * 1.6)
		elseif y - input.TextSize < top then
			fieldScroll.CanvasPosition = Vector2.new(0, math.max(0, y - input.TextSize * 1.6))
		end
	end
	maid:give(input:GetPropertyChangedSignal("Text"):Connect(function()
		if not options.readOnly and #input.Text > options.maxLength then
			input.Text = string.sub(input.Text, 1, options.maxLength)
			return
		end
		fitInput()
		followCursor()
	end))
	maid:give(input:GetPropertyChangedSignal("CursorPosition"):Connect(followCursor))
	maid:give(fieldScroll:GetPropertyChangedSignal("AbsoluteSize"):Connect(fitInput))
	task.defer(fitInput)
	local function submit()
		local text = string.match(input.Text, "^%s*(.-)%s*$") or ""
		if options.readOnly then
			closeModal()
			return
		end
		if text == "" then
			return
		end
		closeModal()
		if options.onConfirm then
			options.onConfirm(text)
		end
	end
	maid:give(input.FocusLost:Connect(function(enter)
		if enter and not multiline then
			submit()
		end
	end))
	local promptButtons: { TextButton } = {}
	local function makeButton(text: string, primary: boolean, x: number, width: number, onClick: () -> ())
		local button = Kit.hitbox({
			Text = text,
			Position = UDim2.fromScale(x, buttonTop),
			Size = UDim2.fromScale(width, buttonHeight),
			ZIndex = 114,
			Parent = card,
		})
		button.BackgroundTransparency = 0
		Theme.bind(button, "BackgroundColor3", if primary then "accent" else "card")
		Theme.bind(button, "TextColor3", if primary then "accentText" else "text")
		button.FontFace = title.FontFace
		button.TextSize = input.TextSize
		maid:give(button.Activated:Connect(onClick))
		table.insert(promptButtons, button)
	end
	local function showPage(nextPage: number)
		page = math.clamp(nextPage, 1, #chunks)
		input:ReleaseFocus()
		input.Text = chunks[page]
		input.CursorPosition = -1
		input.SelectionStart = -1
		fieldScroll.CanvasPosition = Vector2.zero
		title.Text = options.title .. " (part " .. page .. " of " .. #chunks .. ")"
	end
	if paged then
		makeButton("Previous", false, 0, if options.review then 0.23 else 0.30, function()
			showPage(page - 1)
		end)
		makeButton(
			"Next",
			false,
			if options.review then 0.25 else 0.32,
			if options.review then 0.23 else 0.30,
			function()
				showPage(page + 1)
			end
		)
		if options.review then
			makeButton("Cancel", false, 0.5, 0.23, closeModal)
			makeButton(options.confirm, true, 0.75, 0.25, function()
				closeModal()
				if options.onConfirm then
					options.onConfirm(options.initial or "")
				end
			end)
		else
			makeButton(options.confirm, true, 0.64, 0.36, closeModal)
		end
		showPage(1)
	elseif options.readOnly and options.review then
		makeButton("Cancel", false, 0, 0.48, closeModal)
		makeButton(options.confirm, true, 0.52, 0.48, function()
			closeModal()
			if options.onConfirm then
				options.onConfirm(options.initial or "")
			end
		end)
	elseif options.readOnly then
		makeButton(options.confirm, true, 0, 1, closeModal)
		if not multiline then
			task.defer(function()
				input:CaptureFocus()
				input.SelectionStart = 1
				input.CursorPosition = #input.Text + 1
			end)
		end
	else
		makeButton("Cancel", false, 0, 0.48, closeModal)
		makeButton(options.confirm, true, 0.52, 0.48, submit)
		task.defer(function()
			input:CaptureFocus()
		end)
	end
	if compact then
		title.TextTruncate = Enum.TextTruncate.None
		local host = card.Parent :: GuiObject
		local copyScroll = Kit.scroll({ ZIndex = 113, ScrollBarThickness = 4, Parent = card })
		local copyContent = Kit.frame({ ZIndex = 113, Parent = copyScroll })
		title.Parent = copyContent
		field.Parent = copyContent
		if bodyLabel then
			bodyLabel.Parent = copyContent
		end
		for _, button in promptButtons do
			button.Parent = copyContent
		end
		local measuredWidth = 0
		local function layoutCopy()
			local hostHeight = host.AbsoluteSize.Y
			local width = card.AbsoluteSize.X * 0.9
			if hostHeight <= 0 or width <= 0 then
				return
			end
			measuredWidth = card.AbsoluteSize.X
			local function measured(text: string, size: number, available: number, font: Font): number
				local params = Instance.new("GetTextBoundsParams")
				params.Text = text
				params.Size = size
				params.Width = math.max(1, available)
				params.Font = font
				local ok, bounds = pcall(TextService.GetTextBoundsAsync, TextService, params)
				params:Destroy()
				return if ok then bounds.Y / 0.9 + size * 0.5 else size * 1.8
			end
			local titleSize = measured(
				if paged then options.title .. " (part " .. #chunks .. " of " .. #chunks .. ")" else options.title,
				title.TextSize,
				width * 0.9,
				title.FontFace
			)
			local bodySize = if bodyLabel
				then measured(bodyText or "", bodyLabel.TextSize, width * 0.9, bodyLabel.FontFace)
				else 0
			if not card.Parent then
				return
			end
			local gap = input.TextSize * 0.65
			local buttonSize = input.TextSize * 2.4
			local fieldSize = math.max(input.TextSize * 2.8, textHeight(input.Text) + input.TextSize * 1.2)
			local fixed = titleSize + bodySize + buttonSize + gap * (if bodyLabel then 3 else 2)
			local innerHeight = math.min(fixed + fieldSize, hostHeight * 0.78)
			fieldSize = math.max(input.TextSize * 2, innerHeight - fixed)
			innerHeight = fixed + fieldSize
			local cardHeight = math.min(innerHeight / 0.92, hostHeight * 0.86)
			local contentScale = innerHeight / (cardHeight * 0.92)
			card.Size = UDim2.fromScale(0.88, cardHeight / hostHeight)
			copyContent.Size = UDim2.fromScale(1, innerHeight / cardHeight)
			copyScroll.CanvasSize = UDim2.fromScale(0, if contentScale > 1 then contentScale else 0)
			title.Size = UDim2.fromScale(1, titleSize / innerHeight)
			local y = titleSize + gap
			if bodyLabel then
				bodyLabel.Position = UDim2.fromScale(0, y / innerHeight)
				bodyLabel.Size = UDim2.fromScale(1, bodySize / innerHeight)
				y += bodySize + gap
			end
			field.Position = UDim2.fromScale(0, y / innerHeight)
			field.Size = UDim2.fromScale(1, fieldSize / innerHeight)
			for _, button in promptButtons do
				button.Position = UDim2.fromScale(button.Position.X.Scale, (y + fieldSize + gap) / innerHeight)
				button.Size = UDim2.fromScale(button.Size.X.Scale, buttonSize / innerHeight)
			end
			fitInput()
		end
		maid:give(host:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
			task.defer(layoutCopy)
		end))
		maid:give(card:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
			if math.abs(card.AbsoluteSize.X - measuredWidth) > 0.5 then
				task.defer(layoutCopy)
			end
		end))
		task.defer(layoutCopy)
	end
end

function Overlay.layer(): Frame?
	return layer
end

function Overlay.highlight(
	target: GuiObject?,
	title: string,
	body: string,
	step: string,
	onNext: () -> (),
	onSkip: () -> (),
	nextText: string?
): Maid.Maid
	closeModal()
	local maid = Maid.new()
	modalMaid = maid
	local frame = layer :: Frame
	local dim = Kit.frame({ BackgroundTransparency = 0.55, ZIndex = 115, Parent = frame })
	Theme.bind(dim, "BackgroundColor3", "overlay")
	Kit.hitbox({ ZIndex = 116, Parent = dim })
	maid:give(dim)
	holdScrolling(maid, dim)
	if target and target.Parent then
		local position, size = toLayer(target.AbsolutePosition, target.AbsoluteSize)
		local ring = Kit.frame({ Position = position, Size = size, ZIndex = 117, Parent = frame })
		ring.BackgroundTransparency = 0.9
		ring.BackgroundColor3 = Config.brand.blue
		local outline = Kit.create("UIStroke", {
			StrokeSizingMode = Enum.StrokeSizingMode.ScaledSize,
			Thickness = 0.012,
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
			Color = Color3.new(1, 1, 1),
			Parent = ring,
		})
		local sweep = Kit.create("UIGradient", {
			Color = ColorSequence.new({
				ColorSequenceKeypoint.new(0, Config.brand.blue),
				ColorSequenceKeypoint.new(0.5, Config.brand.redBright),
				ColorSequenceKeypoint.new(1, Config.brand.blue),
			}),
			Parent = outline,
		})
		maid:give(game:GetService("RunService").Heartbeat:Connect(function(dt)
			sweep.Rotation = (sweep.Rotation + dt * 120) % 360
		end))
		maid:give(ring)
	end
	local below = if target
		then (target.AbsolutePosition.Y - frame.AbsolutePosition.Y) / frame.AbsoluteSize.Y < 0.5
		else true
	local card = Kit.surface("canvas", {
		AnchorPoint = Vector2.new(0.5, if below then 1 else 0),
		Position = UDim2.fromScale(0.5, if below then 0.95 else 0.05),
		Size = UDim2.fromScale(0.9, 0.3),
		ZIndex = 118,
		Parent = frame,
	}, { Kit.paddingXY(0.05, 0.05) })
	maid:give(card)
	local stepLabel = Kit.label({
		text = step,
		role = "hint",
		token = "accent",
		props = { Size = UDim2.fromScale(1, 0.14), ZIndex = 119 },
	})
	stepLabel.Parent = card
	local titleLabel = Kit.label({
		text = title,
		role = "title",
		props = { Position = UDim2.fromScale(0, 0.14), Size = UDim2.fromScale(1, 0.2), ZIndex = 119 },
	})
	titleLabel.Parent = card
	local bodyLabel = Kit.label({
		text = body,
		role = "meta",
		token = "subtext",
		wrap = true,
		yAlign = Enum.TextYAlignment.Top,
		props = { Position = UDim2.fromScale(0, 0.36), Size = UDim2.fromScale(1, 0.38), ZIndex = 119 },
	})
	bodyLabel.Parent = card
	local function makeButton(text: string, primary: boolean, x: number, onClick: () -> ())
		local button = Kit.hitbox({
			Text = text,
			Position = UDim2.fromScale(x, 0.78),
			Size = UDim2.fromScale(0.48, 0.22),
			ZIndex = 120,
			Parent = card,
		})
		button.BackgroundTransparency = 0
		Theme.bind(button, "BackgroundColor3", if primary then "accent" else "card")
		Theme.bind(button, "TextColor3", if primary then "accentText" else "text")
		button.FontFace = titleLabel.FontFace
		button.TextSize = bodyLabel.TextSize
		maid:give(button.Activated:Connect(onClick))
	end
	makeButton("Skip", false, 0, onSkip)
	makeButton(nextText or "Next", true, 0.52, onNext)
	return maid
end

return Overlay
