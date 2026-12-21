--!strict

local Config = require(script.Parent.Parent.Parent.Config)
local Kit = require(script.Parent.Parent.Kit)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Measure = require(script.Parent.Parent.Measure)
local Overlay = require(script.Parent.Overlay)
local Theme = require(script.Parent.Parent.Theme)
local Typography = require(script.Parent.Parent.Typography)

local Controls = {}

export type ButtonKind = "primary" | "secondary" | "danger" | "ghost"

local kindTokens: { [string]: { base: string, hover: string, text: string, transparency: number } } = {
	primary = { base = "accent", hover = "accentHover", text = "accentText", transparency = 0 },
	secondary = { base = "button", hover = "buttonHover", text = "text", transparency = 0 },
	danger = { base = "danger", hover = "dangerHover", text = "dangerText", transparency = 0 },
	ghost = { base = "card", hover = "buttonHover", text = "text", transparency = 0 },
}

export type Button = {
	root: Frame,
	hit: TextButton,
	label: TextLabel,
	hint: TextLabel?,
	setText: (string) -> (),
	setEnabled: (boolean) -> (),
	setKind: (ButtonKind) -> (),
}

export type ButtonOptions = {
	text: string,
	kind: ButtonKind?,
	onClick: () -> (),
	tooltip: string?,
	shortcut: string?,
	hint: string?,
	props: Kit.Props?,
	parent: Instance?,
}

function Controls.button(options: ButtonOptions, maid: Maid.Maid): Button
	local kind = options.kind or "secondary"
	local root = Kit.frame(options.props)
	local body = Kit.surface(
		kindTokens[kind].base,
		{ Size = UDim2.fromScale(1, if options.hint then 0.62 else 1), Parent = root },
		{}
	)
	body.BackgroundTransparency = kindTokens[kind].transparency
	local outline = Kit.create("UIStroke", {
		ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
		Thickness = 1,
		Parent = body,
	})
	Theme.bind(outline, "Color", "lineStrong")
	local label = Kit.label({
		text = options.text,
		role = "label",
		token = kindTokens[kind].text,
		align = Enum.TextXAlignment.Center,
	})
	label.Parent = body
	local hit = Kit.hitbox({ Parent = body })
	local hint: TextLabel? = nil
	if options.hint then
		local hintLabel = Kit.label({
			text = options.hint,
			role = "hint",
			token = "dim",
			wrap = true,
			align = Enum.TextXAlignment.Center,
			props = { Position = UDim2.fromScale(0, 0.62), Size = UDim2.fromScale(1, 0.38), Name = "Hint" },
		})
		hintLabel.Parent = root
		hint = hintLabel
		Overlay.registerHint(hintLabel)
	end
	local enabled = true
	local current = kind
	local function paint(hover: boolean)
		local tokens = kindTokens[current]
		Theme.bind(body, "BackgroundColor3", if hover and enabled then tokens.hover else tokens.base)
		body.BackgroundTransparency = 0
		outline.Enabled = current == "ghost" or current == "secondary"
		Theme.bind(outline, "Color", if current == "ghost" then "lineStrong" else "line")
		Theme.bind(label, "TextColor3", if enabled then tokens.text else "dim")
	end
	maid:give(hit.MouseEnter:Connect(function()
		if not Overlay.isCovered(hit) then
			paint(true)
		end
	end))
	maid:give(hit.MouseLeave:Connect(function()
		paint(false)
	end))
	maid:give(hit.Activated:Connect(function()
		if enabled then
			options.onClick()
		end
	end))
	if options.tooltip then
		Overlay.tooltip(hit, options.tooltip, options.shortcut, maid)
	end
	if options.parent then
		root.Parent = options.parent
	end
	paint(false)
	return {
		root = root,
		hit = hit,
		label = label,
		hint = hint,
		setText = function(text: string)
			label.Text = text
		end,
		setEnabled = function(value: boolean)
			enabled = value
			paint(false)
		end,
		setKind = function(value: ButtonKind)
			current = value
			paint(false)
		end,
	}
end

export type IconButton = {
	root: Frame,
	hit: TextButton,
	setActive: (boolean) -> (),
	setBadge: (number) -> (),
	setVisible: (boolean) -> (),
}

export type IconOptions = {
	icon: string,
	tooltip: string,
	shortcut: string?,
	onClick: () -> (),
	danger: boolean?,
	props: Kit.Props?,
	parent: Instance?,
}

function Controls.iconButton(options: IconOptions, maid: Maid.Maid): IconButton
	local root = Kit.frame(options.props, { Kit.square() })
	local body = Kit.surface("canvas", { Parent = root }, {})
	body.BackgroundTransparency = 1
	local glyph = Kit.glyphIcon(
		options.icon,
		if options.danger then "danger" else "subtext",
		{ Size = UDim2.fromScale(0.56, 0.56) }
	)
	glyph.Parent = body
	local badge = Kit.surface("danger", {
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1.05, -0.05),
		Size = UDim2.fromScale(0.45, 0.45),
		Visible = false,
		ZIndex = 4,
		Parent = root,
	}, {})
	local badgeText = Kit.label({
		text = "",
		role = "hint",
		token = "dangerText",
		align = Enum.TextXAlignment.Center,
		props = { ZIndex = 5 },
	})
	badgeText.Parent = badge
	local hit = Kit.hitbox({ Parent = root, ZIndex = 6 })
	local active = false
	local function paint(hover: boolean)
		body.BackgroundTransparency = if hover or active then 0 else 1
		Theme.bind(body, "BackgroundColor3", if active then "selected" else "hover")
	end
	maid:give(hit.MouseEnter:Connect(function()
		if not Overlay.isCovered(hit) then
			paint(true)
		end
	end))
	maid:give(hit.MouseLeave:Connect(function()
		paint(false)
	end))
	maid:give(hit.Activated:Connect(options.onClick))
	Overlay.tooltip(hit, options.tooltip, options.shortcut, maid)
	if options.parent then
		root.Parent = options.parent
	end
	return {
		root = root,
		hit = hit,
		setActive = function(value: boolean)
			active = value
			paint(false)
		end,
		setBadge = function(count: number)
			badge.Visible = count > 0
			badgeText.Text = if count > 9 then "9+" else tostring(count)
		end,
		setVisible = function(value: boolean)
			root.Visible = value
		end,
	}
end

export type Toggle = { root: Frame, set: (boolean) -> (), get: () -> boolean, fit: (number) -> number }

function Controls.toggle(
	text: string,
	hint: string?,
	initial: boolean,
	onChange: (boolean) -> (),
	maid: Maid.Maid,
	props: Kit.Props?
): Toggle
	local root = Kit.frame(props)
	Kit.separator({
		Position = UDim2.new(0.03, 0, 1, -1),
		Size = UDim2.new(0.94, 0, 0, 1),
		ZIndex = root.ZIndex + 1,
		Parent = root,
	})
	local textArea = Kit.frame({ Size = UDim2.fromScale(0.78, 1), Parent = root })
	local title = Kit.label({
		text = text,
		role = "body",
		wrap = true,
		props = { Size = UDim2.fromScale(1, if hint then 0.55 else 1) },
	})
	title.Parent = textArea
	local hintLabel: TextLabel? = nil
	if hint then
		hintLabel = Kit.label({
			text = hint,
			role = "hint",
			token = "dim",
			wrap = true,
			props = { Position = UDim2.fromScale(0, 0.5), Size = UDim2.fromScale(1, 0.5), Parent = textArea },
		})
	end
	local track = Kit.surface("lineStrong", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.fromScale(0.97, 0.5),
		Size = UDim2.fromScale(0.13, 0.42),
		Parent = root,
	}, {})
	local knob = Kit.surface(
		"tooltipText",
		{ Size = UDim2.fromScale(0.42, 0.8), AnchorPoint = Vector2.new(0, 0.5), Parent = track },
		{}
	)
	local value = initial
	local function paint()
		Theme.bind(track, "BackgroundColor3", if value then "accent" else "lineStrong")
		knob.Position = UDim2.fromScale(if value then 0.53 else 0.05, 0.5)
	end
	local hit = Kit.hitbox({ Parent = root })
	maid:give(hit.Activated:Connect(function()
		value = not value
		paint()
		onChange(value)
	end))
	paint()
	return {
		root = root,
		set = function(next: boolean)
			value = next
			paint()
		end,
		get = function()
			return value
		end,
		fit = function(width: number): number
			local inner = width * 0.78
			local titleHeight = Measure.height(text, "body", inner)
			local hintHeight = if hint then Measure.height(hint, "hint", inner) else 0
			local total = titleHeight + hintHeight
			title.Size = UDim2.fromScale(1, titleHeight / total)
			if hintLabel then
				hintLabel.Position = UDim2.fromScale(0, titleHeight / total)
				hintLabel.Size = UDim2.fromScale(1, hintHeight / total)
			end
			return total
		end,
	}
end

export type Check = { root: Frame, set: (boolean) -> (), get: () -> boolean, fit: (number) -> number }

export type CheckOptions = {
	text: string,
	hint: string?,
	warning: string?,
	checked: boolean,
	enabled: boolean?,
	locked: boolean?,
	onChange: (boolean) -> (),
}

local function choice(options: CheckOptions, maid: Maid.Maid, props: Kit.Props?, switch: boolean): Check
	local enabled = options.enabled ~= false
	local root = Kit.frame(props)
	Kit.separator({
		Position = UDim2.new(0.03, 0, 1, -1),
		Size = UDim2.new(0.94, 0, 0, 1),
		ZIndex = root.ZIndex + 1,
		Parent = root,
	})
	local textX, textWidth = if switch then 0 else 0.12, if switch then 0.8 else 0.86
	local column = Kit.frame({
		Position = UDim2.fromScale(if switch then 0.84 else 0, 0),
		Size = UDim2.fromScale(if switch then 0.16 else 0.1, 1),
		Parent = root,
	})
	local box: Frame, boxInner: Frame?, tick: ImageLabel?, knob: Frame?
	if switch then
		box = Kit.surface("lineStrong", {
			AnchorPoint = Vector2.new(1, 1),
			Position = UDim2.fromScale(1, 0.9),
			Size = UDim2.fromScale(1, 0.62),
			Parent = column,
		}, { Kit.aspect(1.9), Kit.create("UICorner", { CornerRadius = UDim.new(0.5, 0) }) })
		knob = Kit.surface("tooltipText", {
			AnchorPoint = Vector2.new(0, 0.5),
			Size = UDim2.fromScale(0.8, 0.78),
			Parent = box,
		}, { Kit.square(), Kit.create("UICorner", { CornerRadius = UDim.new(0.5, 0) }) })
	else
		box = Kit.surface("canvas", {
			AnchorPoint = Vector2.new(0.5, 1),
			Position = UDim2.fromScale(0.5, 0.94),
			Size = UDim2.fromScale(0.8, 0.62),
			Parent = column,
		}, { Kit.square() })
		boxInner = Kit.surface("canvas", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromScale(0.72, 0.72),
			Parent = box,
		})
		local icon = Kit.icon(Config.icons.check, "accentText", { Size = UDim2.fromScale(0.75, 0.75), Visible = false })
		icon.Parent = box
		tick = icon
	end
	local textArea =
		Kit.frame({ Position = UDim2.fromScale(textX, 0), Size = UDim2.fromScale(textWidth, 1), Parent = root })
	local title = Kit.label({
		text = options.text,
		role = "body",
		token = if enabled then "text" else "dim",
		wrap = true,
		props = { Size = UDim2.fromScale(1, 1), Parent = textArea },
	})
	title.TextYAlignment = Enum.TextYAlignment.Bottom
	local lines: { { label: TextLabel, text: string } } = {}
	for _, entry in { { options.hint, "dim" }, { options.warning, "warning" } } do
		local text = entry[1]
		if text then
			local line = Kit.label({
				text = text,
				role = "hint",
				token = if enabled then entry[2] else "dim",
				wrap = true,
				props = { Parent = textArea },
			})
			line.TextYAlignment = Enum.TextYAlignment.Top
			table.insert(lines, { label = line, text = text })
		end
	end
	local value = options.checked
	local function paint()
		local fade = if not enabled then 0.6 elseif options.locked then 0.35 else 0
		if knob then
			Theme.bind(box, "BackgroundColor3", if value then "accent" else "lineStrong")
			knob.Position = UDim2.fromScale(if value then 0.535 else 0.055, 0.5)
			knob.BackgroundTransparency = fade
		else
			Theme.bind(box, "BackgroundColor3", if value then "accent" else "checkBorder")
		end
		box.BackgroundTransparency = fade
		if boxInner then
			boxInner.Visible = not value
		end
		if tick then
			tick.Visible = value
		end
	end
	if enabled and not options.locked then
		local hit = Kit.hitbox({ Parent = root })
		maid:give(hit.Activated:Connect(function()
			value = not value
			paint()
			options.onChange(value)
		end))
	end
	paint()
	return {
		root = root,
		set = function(next: boolean)
			value = next
			paint()
		end,
		get = function()
			return value
		end,
		fit = function(width: number): number
			local inner = width * textWidth
			local titleHeight = Measure.height(options.text, "body", inner)
			local heights = {}
			local total = titleHeight
			for index, line in lines do
				heights[index] = Measure.height(line.text, "hint", inner)
				total += heights[index]
			end
			title.Size = UDim2.fromScale(1, titleHeight / total)
			local offset = titleHeight
			for index, line in lines do
				line.label.Position = UDim2.fromScale(0, offset / total)
				line.label.Size = UDim2.fromScale(1, heights[index] / total)
				offset += heights[index]
			end
			local lineHeight = Measure.height("A", "body", inner)
			column.Size = UDim2.fromScale(column.Size.X.Scale, math.min(1, lineHeight / total))
			return total
		end,
	}
end

function Controls.check(options: CheckOptions, maid: Maid.Maid, props: Kit.Props?): Check
	return choice(options, maid, props, false)
end

function Controls.switch(options: CheckOptions, maid: Maid.Maid, props: Kit.Props?): Check
	return choice(options, maid, props, true)
end

export type Chip = { root: Frame, setSelected: (boolean) -> (), setText: (string) -> () }

function Controls.chip(text: string, color: Color3?, onClick: (() -> ())?, maid: Maid.Maid, props: Kit.Props?): Chip
	local root = Kit.frame(props)
	local body = Kit.surface("card", { Parent = root })
	local label = Kit.label({ text = text, role = "hint", token = "subtext", align = Enum.TextXAlignment.Center })
	label.Parent = body
	local underline = Kit.surface("accent", {
		AnchorPoint = Vector2.new(0, 1),
		Position = UDim2.fromScale(0, 1),
		Size = UDim2.fromScale(1, 0.1),
		Visible = false,
		Parent = body,
	})
	if color then
		Theme.unbind(body, "BackgroundColor3")
		Theme.unbind(label, "TextColor3")
		Theme.unbind(underline, "BackgroundColor3")
		body.BackgroundColor3 = color
		body.BackgroundTransparency = 0.75
		label.TextColor3 = color
		underline.BackgroundColor3 = color
	end
	if onClick then
		local hit = Kit.hitbox({ Parent = body })
		maid:give(hit.Activated:Connect(onClick))
	end
	return {
		root = root,
		setSelected = function(selected: boolean)
			underline.Visible = selected
			if color then
				underline.BackgroundColor3 = color
				body.BackgroundTransparency = if selected then 0.55 else 0.85
			else
				Theme.bind(body, "BackgroundColor3", if selected then "selected" else "card")
				Theme.bind(label, "TextColor3", if selected then "text" else "subtext")
			end
		end,
		setText = function(value: string)
			label.Text = value
		end,
	}
end

export type ChipStrip = {
	frame: ScrollingFrame,
	add: (string, Color3?, number, () -> ()) -> Chip,
	fit: () -> (),
}

function Controls.chipWidth(text: string): number
	local line = Typography.lineHeight("hint")
	return math.max(line * 2, Measure.width(text, "hint") + line * 1.4)
end

function Controls.sizeChips(chips: { { root: Frame, text: string } }, width: number, gap: number): number
	local need = 0
	for _, entry in chips do
		need += Controls.chipWidth(entry.text)
	end
	local room = math.max(0.1, 1 - gap * (#chips - 1))
	local shrink = if need > width * room then width * room / need else 1
	for _, entry in chips do
		entry.root.Size = UDim2.fromScale(Controls.chipWidth(entry.text) * shrink / math.max(1, width), 1)
	end
	return need + width * gap * (#chips - 1)
end

function Controls.chipStrip(props: Kit.Props, inset: number, maid: Maid.Maid): ChipStrip
	local frame = Kit.scroll(props, { Kit.row(0.012) })
	frame.ScrollingDirection = Enum.ScrollingDirection.X
	frame.ScrollBarThickness = 3
	frame.VerticalScrollBarInset = Enum.ScrollBarInset.None
	Kit.paddingXY(inset, 0.08).Parent = frame
	local entries: { { root: Frame, text: string } } = {}
	local function fit()
		local width = frame.AbsoluteSize.X
		if width <= 0 then
			return
		end
		local line = Typography.lineHeight("hint")
		local need, tightest = 0, 0
		for _, entry in entries do
			need += Controls.chipWidth(entry.text)
			tightest += Measure.width(entry.text, "hint") + line * 0.7
		end
		local usable = 1 - inset * 2 - 0.012 * (#entries - 1)
		local room = width * usable
		local shrink = if need > room and tightest <= room then room / need else 1
		local canvas = math.max(width, need * shrink / usable)
		frame.CanvasSize = UDim2.fromOffset(canvas, frame.AbsoluteSize.Y)
		for _, entry in entries do
			entry.root.Size = UDim2.fromScale(Controls.chipWidth(entry.text) * shrink / canvas, 1)
		end
	end
	maid:give(frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(fit))
	maid:give(Typography.onResized(fit))
	return {
		frame = frame,
		fit = fit,
		add = function(text: string, color: Color3?, order: number, onClick: () -> ()): Chip
			local chip = Controls.chip(text, color, onClick, maid, { LayoutOrder = order })
			chip.root.Parent = frame
			table.insert(entries, { root = chip.root, text = text })
			fit()
			return chip
		end,
	}
end

export type Meter = { root: Frame, set: (number, number, string?) -> () }

function Controls.meter(title: string, props: Kit.Props?): Meter
	local root = Kit.frame(props)
	local name = Kit.label({ text = title, role = "label", props = { Size = UDim2.fromScale(0.6, 0.55) } })
	name.Parent = root
	local value = Kit.label({
		text = "",
		role = "meta",
		token = "subtext",
		align = Enum.TextXAlignment.Right,
		props = { Position = UDim2.fromScale(0.6, 0), Size = UDim2.fromScale(0.4, 0.55) },
	})
	value.Parent = root
	local track = Kit.surface(
		"line",
		{ Position = UDim2.fromScale(0.02, 0.62), Size = UDim2.fromScale(0.96, 0.16), Parent = root },
		{}
	)
	local bar = Kit.surface("accent", { Size = UDim2.fromScale(0, 1), Parent = track }, {})
	local warning = Kit.label({
		text = "",
		role = "hint",
		token = "warning",
		props = { Position = UDim2.fromScale(0, 0.8), Size = UDim2.fromScale(1, 0.2) },
	})
	warning.Parent = root
	return {
		root = root,
		set = function(used: number, max: number, suffix: string?)
			local fraction = if max > 0 then math.clamp(used / max, 0, 1) else 0
			bar.Size = UDim2.fromScale(fraction, 1)
			value.Text = string.format("%d / %d%s", used, max, suffix or "")
			Theme.bind(
				bar,
				"BackgroundColor3",
				if fraction >= 1 then "danger" elseif fraction >= 0.8 then "warning" else "accent"
			)
			warning.Text = if fraction >= 1
				then "Limit reached."
				elseif fraction >= 0.8 then "Getting close to the limit."
				else ""
		end,
	}
end

function Controls.sectionTitle(text: string, props: Kit.Props?): TextLabel
	local label = Kit.label({ text = string.upper(text), role = "hint", token = "dim", props = props })
	return label
end

function Controls.divider(props: Kit.Props?): Frame
	local merged: Kit.Props = { Size = UDim2.fromScale(1, 0.004) }
	for key, value in props or {} do
		merged[key] = value
	end
	return Kit.separator(merged)
end

return Controls
