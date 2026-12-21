--!strict

local UserInputService = game:GetService("UserInputService")

local Config = require(script.Parent.Parent.Parent.Config)
local Kit = require(script.Parent.Parent.Kit)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Measure = require(script.Parent.Parent.Measure)
local Overlay = require(script.Parent.Overlay)
local Store = require(script.Parent.Parent.Parent.State.Store)
local Theme = require(script.Parent.Parent.Theme)
local Typography = require(script.Parent.Parent.Typography)

export type Item = {
	text: string,
	run: (() -> ())?,
	items: (() -> { Item })?,
	checked: boolean?,
	keepOpen: boolean?,
	danger: boolean?,
	disabled: boolean?,
	divider: boolean?,
}

export type Source = { Item } | () -> { Item }

type Rect = { x: number, y: number, w: number, h: number }

type Level = {
	depth: number,
	source: Source,
	holder: Frame,
	maid: Maid.Maid,
	rowMaid: Maid.Maid,
	place: (number, number) -> (number, number),
	rects: { Rect },
	body: Rect?,
	faces: { Frame },
	openIndex: number?,
	scroll: number,
}

local Dropdown = {}

local baseZ = 170
local hoverDelay = 0.16

local session: Maid.Maid? = nil
local levels: { Level } = {}
local refreshQueued = false
local hoverToken = 0

local function resolve(source: Source): { Item }
	if type(source) == "function" then
		return (source :: () -> { Item })()
	end
	return source :: { Item }
end

local function metrics(): (number, number, number)
	local line = Typography.lineHeight("meta")
	return math.floor(line * 1.8 + 0.5), math.floor(line * 0.7 + 0.5), math.max(3, math.floor(line * 0.25))
end

local function bounds(layer: Frame): Rect
	return {
		x = layer.AbsolutePosition.X,
		y = layer.AbsolutePosition.Y,
		w = layer.AbsoluteSize.X,
		h = layer.AbsoluteSize.Y,
	}
end

local function scaled(area: Rect, x: number, y: number, w: number, h: number): (UDim2, UDim2)
	return UDim2.fromScale((x - area.x) / area.w, (y - area.y) / area.h), UDim2.fromScale(w / area.w, h / area.h)
end

local function closeFrom(depth: number)
	for index = #levels, depth, -1 do
		local level = levels[index]
		if level then
			level.maid:destroy()
			levels[index] = nil
		end
	end
	local parent = levels[depth - 1]
	if parent and parent.openIndex then
		local face = parent.faces[parent.openIndex]
		if face then
			face.BackgroundTransparency = 1
		end
		parent.openIndex = nil
	end
end

function Dropdown.close()
	hoverToken += 1
	closeFrom(1)
	if session then
		local current = session
		session = nil
		current:destroy()
	end
end

function Dropdown.isOpen(): boolean
	return session ~= nil
end

local openLevel: (number, Source, (number, number) -> (number, number)) -> ()

local function underDeeper(depth: number): boolean
	local point = Overlay.mouse()
	for index = depth + 1, #levels do
		local rect = levels[index] and levels[index].body
		if
			rect
			and point.X >= rect.x
			and point.X <= rect.x + rect.w
			and point.Y >= rect.y
			and point.Y <= rect.y + rect.h
		then
			return true
		end
	end
	return false
end

local function render(level: Level)
	local layer = Overlay.layer()
	if not layer then
		return
	end
	local scrollFrame = level.holder:FindFirstChild("List", true) :: ScrollingFrame?
	if scrollFrame then
		level.scroll = scrollFrame.CanvasPosition.Y
	end
	level.rowMaid:clean()
	level.holder:ClearAllChildren()
	table.clear(level.rects)
	table.clear(level.faces)

	local items = resolve(level.source)
	local area = bounds(layer)
	local rowHeight, dividerHeight, pad = metrics()
	local hasCheck, hasSub = false, false
	local widest = 0
	local content = pad * 2
	for _, item in items do
		if item.divider then
			content += dividerHeight
		else
			content += rowHeight
			widest = math.max(widest, Measure.width(item.text, "meta"))
			hasCheck = hasCheck or item.checked ~= nil
			hasSub = hasSub or item.items ~= nil
		end
	end
	local lead = if hasCheck then rowHeight * 0.9 else rowHeight * 0.3
	local trail = if hasSub then rowHeight * 0.9 else rowHeight * 0.3
	local width = math.min(math.max(lead + widest + trail, rowHeight * 5.5), math.max(rowHeight * 3, area.w - 12))
	local height = math.min(content, math.max(rowHeight * 2, area.h - 12))
	local x, y = level.place(width, height)
	x = math.clamp(x, area.x + 6, math.max(area.x + 6, area.x + area.w - width - 6))
	y = math.clamp(y, area.y + 6, math.max(area.y + 6, area.y + area.h - height - 6))

	level.body = { x = x, y = y, w = width, h = height }
	local z = baseZ + level.depth * 4
	local shadowPosition, shadowSize = scaled(area, x + 2, y + 3, width, height)
	local shadow = Kit.surface("overlay", {
		Position = shadowPosition,
		Size = shadowSize,
		BackgroundTransparency = 0.78,
		ZIndex = z,
		Parent = level.holder,
	})
	shadow.Name = "Shadow"
	local edgePosition, edgeSize = scaled(area, x - 1, y - 1, width + 2, height + 2)
	local edge =
		Kit.surface("lineStrong", { Position = edgePosition, Size = edgeSize, ZIndex = z + 1, Parent = level.holder })
	edge.Name = "Edge"
	local bodyPosition, bodySize = scaled(area, x, y, width, height)
	local body =
		Kit.surface("raised", { Position = bodyPosition, Size = bodySize, ZIndex = z + 2, Parent = level.holder })
	body.Name = "Menu"
	Kit.hitbox({ ZIndex = z + 2, Parent = body })
	local list = Kit.scroll({
		Name = "List",
		ZIndex = z + 3,
		ScrollBarThickness = if content > height then 4 else 0,
		CanvasSize = UDim2.fromOffset(0, content),
		VerticalScrollBarInset = Enum.ScrollBarInset.None,
		Parent = body,
	})
	list.CanvasPosition = Vector2.new(0, math.min(level.scroll, math.max(0, content - height)))

	local top = pad
	for index, item in items do
		local rowSize = if item.divider then dividerHeight else rowHeight
		local row = Kit.frame({
			Position = UDim2.fromScale(0, top / content),
			Size = UDim2.fromScale(1, rowSize / content),
			ZIndex = z + 3,
			Parent = list,
		})
		local rowTop = top
		top += rowSize
		if item.divider then
			Kit.surface("line", {
				AnchorPoint = Vector2.new(0.5, 0.5),
				Position = UDim2.fromScale(0.5, 0.5),
				Size = UDim2.fromScale(1 - (pad * 4) / width, 1 / rowSize),
				ZIndex = z + 4,
				Parent = row,
			})
			continue
		end
		if index > 1 and not items[index - 1].divider then
			Kit.separator({
				Position = UDim2.fromOffset(pad * 2, 0),
				Size = UDim2.new(1, -pad * 4, 0, 1),
				ZIndex = z + 4,
				Parent = row,
			})
		end
		local face = Kit.surface("hover", {
			Position = UDim2.fromScale(pad / width, 0),
			Size = UDim2.fromScale(1 - pad * 2 / width, 1),
			BackgroundTransparency = 1,
			ZIndex = z + 3,
			Parent = row,
		})
		level.faces[index] = face
		if level.openIndex == index then
			face.BackgroundTransparency = 0
		end
		local token = if item.disabled then "dim" elseif item.danger then "danger" else "text"
		if item.checked then
			Kit.icon(Config.icons.check, "accent", {
				Position = UDim2.fromScale(lead * 0.55 / width, 0.5),
				Size = UDim2.fromScale(1, 0.42),
				ZIndex = z + 4,
				Parent = row,
			})
		end
		Kit.label({
			text = item.text,
			role = "meta",
			token = token,
			noPeek = true,
			props = {
				Position = UDim2.fromScale(lead / width, 0),
				Size = UDim2.fromScale((width - lead - trail * 0.6) / width, 1),
				ZIndex = z + 4,
				Parent = row,
			},
		})
		if item.items then
			Kit.label({
				text = "›",
				role = "label",
				token = "subtext",
				align = Enum.TextXAlignment.Center,
				noPeek = true,
				props = {
					AnchorPoint = Vector2.new(1, 0),
					Position = UDim2.fromScale(1 - pad / width, 0),
					Size = UDim2.fromScale(trail * 0.7 / width, 1),
					ZIndex = z + 4,
					Parent = row,
				},
			})
		end
		local hit = Kit.hitbox({ ZIndex = z + 5, Parent = row })
		level.rects[index] = { x = x, y = y + rowTop, w = width, h = rowSize }

		local function openChild()
			local source = item.items
			if not source then
				return
			end
			local rect = level.rects[index]
			local scrollY = list.CanvasPosition.Y
			local rowY = rect.y - scrollY
			closeFrom(level.depth + 1)
			level.openIndex = index
			face.BackgroundTransparency = 0
			openLevel(level.depth + 1, source, function(childWidth, childHeight)
				local right = rect.x + rect.w - 2
				local childX = right
				if right + childWidth > area.x + area.w - 6 then
					childX = rect.x - childWidth + 2
				end
				if childX < area.x + 6 then
					childX = rect.x + rowHeight * 0.8
					return childX, rowY + rect.h
				end
				local childY = rowY - pad
				if childY + childHeight > area.y + area.h - 6 then
					childY = area.y + area.h - childHeight - 6
				end
				return childX, childY
			end)
		end

		level.rowMaid:give(hit.MouseEnter:Connect(function()
			if underDeeper(level.depth) then
				return
			end
			if not item.disabled then
				face.BackgroundTransparency = 0
			end
			hoverToken += 1
			local mine = hoverToken
			task.delay(hoverDelay, function()
				if mine ~= hoverToken or not hit.Parent or underDeeper(level.depth) then
					return
				end
				if item.items then
					if level.openIndex ~= index then
						openChild()
					end
				elseif levels[level.depth + 1] then
					closeFrom(level.depth + 1)
				end
			end)
		end))
		level.rowMaid:give(hit.MouseLeave:Connect(function()
			if level.openIndex ~= index then
				face.BackgroundTransparency = 1
			end
		end))
		level.rowMaid:give(hit.Activated:Connect(function()
			if item.disabled then
				return
			end
			if item.items then
				hoverToken += 1
				openChild()
				return
			end
			local run = item.run
			if item.keepOpen then
				if run then
					run()
				end
				Dropdown.refresh()
				return
			end
			Dropdown.close()
			if run then
				run()
			end
		end))
	end
end

openLevel = function(depth: number, source: Source, place: (number, number) -> (number, number))
	local layer = Overlay.layer()
	local current = session
	if not layer or not current then
		return
	end
	local maid = Maid.new()
	local rowMaid = Maid.new()
	maid:give(rowMaid)
	local holder = Kit.frame({ Name = "Dropdown" .. depth, ZIndex = baseZ + depth * 4, Parent = layer })
	maid:give(holder)
	local level: Level = {
		depth = depth,
		source = source,
		holder = holder,
		maid = maid,
		rowMaid = rowMaid,
		place = place,
		rects = {},
		faces = {},
		openIndex = nil,
		scroll = 0,
	}
	levels[depth] = level
	render(level)
end

function Dropdown.refresh()
	if refreshQueued or not session then
		return
	end
	refreshQueued = true
	task.defer(function()
		refreshQueued = false
		if not session then
			return
		end
		for _, level in levels do
			render(level)
		end
	end)
end

function Dropdown.open(source: Source, anchor: GuiObject?)
	Dropdown.close()
	local layer = Overlay.layer()
	if not layer then
		return
	end
	if #resolve(source) == 0 then
		return
	end
	Overlay.hideTooltip()
	local maid = Maid.new()
	session = maid
	local catcher = Kit.hitbox({ Name = "DropdownCatcher", ZIndex = baseZ, Parent = layer })
	maid:give(catcher)
	Overlay.registerFloating(catcher)
	maid:give(function()
		Overlay.unregisterFloating(catcher)
	end)
	maid:give(catcher.Activated:Connect(Dropdown.close))
	maid:give(catcher.MouseButton2Click:Connect(Dropdown.close))
	maid:give(layer:GetPropertyChangedSignal("AbsoluteSize"):Connect(Dropdown.close))
	maid:give(UserInputService.InputBegan:Connect(function(input)
		local kind = input.UserInputType
		if
			kind ~= Enum.UserInputType.MouseButton1
			and kind ~= Enum.UserInputType.MouseButton2
			and kind ~= Enum.UserInputType.Touch
		then
			return
		end
		local area = bounds(layer)
		local at = Overlay.mouse()
		if at.X < area.x or at.Y < area.y or at.X > area.x + area.w or at.Y > area.y + area.h then
			Dropdown.close()
		end
	end))
	maid:give(Store.changed:connect(Dropdown.refresh).disconnect)
	maid:give(Theme.onChanged(Dropdown.refresh))

	local point = Overlay.mouse()
	local anchorRect: Rect? = if anchor
		then {
			x = anchor.AbsolutePosition.X,
			y = anchor.AbsolutePosition.Y,
			w = anchor.AbsoluteSize.X,
			h = anchor.AbsoluteSize.Y,
		}
		else nil
	openLevel(1, source, function(width, height)
		local area = bounds(layer)
		local x, y, above
		if anchorRect then
			x = anchorRect.x + anchorRect.w - width
			y = anchorRect.y + anchorRect.h + 2
			above = anchorRect.y - height - 2
		else
			x = point.X
			if x + width > area.x + area.w - 6 then
				x = point.X - width
			end
			y = point.Y + 2
			above = point.Y - height - 2
		end
		if y + height > area.y + area.h - 6 and above >= area.y + 6 then
			y = above
		end
		return x, y
	end)
end

return Dropdown
