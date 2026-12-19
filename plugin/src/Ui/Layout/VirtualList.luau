--!strict

local TweenService = game:GetService("TweenService")

local Kit = require(script.Parent.Parent.Kit)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Typography = require(script.Parent.Parent.Typography)

export type Row = { root: GuiObject, bind: (any, any, number, number) -> (), destroy: ((any) -> ())? }

export type Options = {
	parent: Instance,
	rowRatio: number,
	minRowRole: string?,
	build: () -> Row,
	lines: ((any) -> number)?,
	lineGrowth: number?,
	lineHeight: (() -> number)?,
	empty: GuiObject?,
	props: Kit.Props?,
}

local VirtualList = {}
VirtualList.__index = VirtualList

type Drag = { id: any?, gap: number?, size: number }

local slide = TweenInfo.new(0.14, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)

export type VirtualList = typeof(setmetatable(
	{} :: {
		frame: ScrollingFrame,
		options: Options,
		data: { any },
		pool: { Row },
		used: { [number]: Row },
		offsets: { number },
		heights: { number },
		unit: number,
		locked: boolean,
		maid: Maid.Maid,
		drag: Drag?,
		slides: { [GuiObject]: Tween },
	},
	VirtualList
))

function VirtualList.new(options: Options, maid: Maid.Maid): VirtualList
	local frame = Kit.scroll(options.props)
	frame.Parent = options.parent
	local self = setmetatable({
		frame = frame,
		options = options,
		data = {},
		pool = {},
		used = {},
		offsets = {},
		heights = {},
		unit = 0,
		locked = false,
		maid = maid,
		drag = nil,
		slides = {},
	}, VirtualList)
	maid:give(frame)
	maid:give(frame:GetPropertyChangedSignal("CanvasPosition"):Connect(function()
		if self.locked then
			self:render()
		end
	end))
	if options.empty then
		options.empty.Parent = frame
		options.empty.Visible = false
	end
	return self
end

function VirtualList.setData(self: VirtualList, data: { any })
	self.data = data
	if self.options.empty then
		self.options.empty.Visible = #data == 0
	end
	if self.locked then
		self:lock()
	end
end

function VirtualList.lock(self: VirtualList)
	local size = self.frame.AbsoluteSize
	if size.X <= 0 or size.Y <= 0 then
		return
	end
	self.locked = true
	local minRow = Typography.lineHeight(self.options.minRowRole or "body") * 2
	local target = math.max(minRow, 480 * Typography.rowScale() / self.options.rowRatio)
	local rowsThatFit = math.max(1, math.floor(size.Y / target))
	local unit = size.Y / rowsThatFit
	self.unit = unit
	local growth = if self.options.lineHeight
		then self.options.lineHeight() / unit
		else self.options.lineGrowth or Kit.rows.lineGrowth
	local total = 0
	table.clear(self.offsets)
	table.clear(self.heights)
	for index, item in self.data do
		local lines = if self.options.lines then self.options.lines(item) else 1
		local height = if lines < 1 then unit * math.max(0.3, lines) else unit * (1 + (lines - 1) * growth)
		self.offsets[index] = total
		self.heights[index] = height
		total += height
	end
	local extraRows = math.max(0, #self.data - rowsThatFit)
	local canvas = if total > size.Y then total else size.Y
	if not self.options.lines then
		canvas = size.Y + extraRows * (size.Y / rowsThatFit)
	end
	self.frame.CanvasSize = UDim2.fromOffset(0, canvas)
	self:render()
end

function VirtualList.reset(self: VirtualList)
	self.locked = false
	for index, row in self.used do
		row.root.Visible = false
		table.insert(self.pool, row)
		self.used[index] = nil
	end
	self.frame.CanvasSize = UDim2.fromScale(0, 0)
end

local function search(offsets: { number }, y: number): number
	local low, high = 1, #offsets
	while low < high do
		local mid = (low + high + 1) // 2
		if offsets[mid] <= y then
			low = mid
		else
			high = mid - 1
		end
	end
	return low
end

local function lifted(self: VirtualList): (number?, number, number?)
	local drag = self.drag
	if not drag then
		return nil, 0, nil
	end
	local from = nil
	if drag.id ~= nil then
		for index, item in self.data do
			if type(item) == "table" and item.id == drag.id then
				from = index
				break
			end
		end
	end
	return from, drag.size, drag.gap
end

local function shown(self: VirtualList, index: number): number
	local from, size, gap = lifted(self)
	local offset = self.offsets[index]
	if from and index > from then
		offset -= size
	end
	if gap and index >= gap then
		offset += size
	end
	return offset
end

local function place(self: VirtualList, row: Row, index: number, animate: boolean)
	local target = UDim2.fromOffset(0, shown(self, index))
	local running = self.slides[row.root]
	if running then
		running:Cancel()
		self.slides[row.root] = nil
	end
	if animate and row.root.Position ~= target then
		local tween = TweenService:Create(row.root, slide, { Position = target })
		self.slides[row.root] = tween
		tween:Play()
	else
		row.root.Position = target
	end
end

function VirtualList.render(self: VirtualList, animate: boolean?)
	local count = #self.data
	local view = self.frame.CanvasPosition.Y
	local height = self.frame.AbsoluteSize.Y
	local first = if count > 0 then search(self.offsets, view) else 1
	local last = first
	while last < count and self.offsets[last + 1] < view + height do
		last += 1
	end
	local pad = if self.drag then 3 else 1
	first = math.max(1, first - pad)
	last = math.min(count, last + pad)
	local from = lifted(self)

	for index, row in self.used do
		if index < first or index > last or count == 0 then
			row.root.Visible = false
			table.insert(self.pool, row)
			self.used[index] = nil
		end
	end
	if count == 0 then
		return
	end
	for index = first, last do
		local row = self.used[index]
		local fresh = row == nil
		if not row then
			row = table.remove(self.pool) or self.options.build()
			row.root.Parent = self.frame
			self.used[index] = row
		end
		row.root.Visible = index ~= from
		place(self, row, index, animate == true and not fresh)
		row.root.Size = UDim2.new(1, 0, 0, self.heights[index])
		row.bind(row, self.data[index], index, self.heights[index] / math.max(1, self.unit))
	end
end

function VirtualList.setDrag(self: VirtualList, id: any?, gap: number?, size: number?)
	local drag = self.drag
	if id == nil and gap == nil then
		if not drag then
			return
		end
		self.drag = nil
		self:render(false)
		return
	end
	if drag and drag.id == id and drag.gap == gap then
		return
	end
	self.drag = { id = id, gap = gap, size = size or (drag and drag.size) or self.unit }
	self:render(true)
end

function VirtualList.gapAt(self: VirtualList, absoluteY: number): number
	local y = absoluteY - self.frame.AbsolutePosition.Y + self.frame.CanvasPosition.Y
	local from, size = lifted(self)
	for index = 1, #self.data do
		if index ~= from then
			local top = self.offsets[index] - (if from and index > from then size else 0)
			if y < top + (self.heights[index] or 0) / 2 then
				return index
			end
		end
	end
	return #self.data + 1
end

function VirtualList.refreshRows(self: VirtualList)
	for index, row in self.used do
		if self.data[index] then
			row.bind(row, self.data[index], index, (self.heights[index] or self.unit) / math.max(1, self.unit))
		end
	end
end

function VirtualList.indexAt(self: VirtualList, absoluteY: number): number
	local y = absoluteY - self.frame.AbsolutePosition.Y + self.frame.CanvasPosition.Y
	if #self.offsets == 0 then
		return 1
	end
	local index = search(self.offsets, y)
	local middle = self.offsets[index] + (self.heights[index] or 0) / 2
	return if y > middle then index + 1 else index
end

function VirtualList.scrollTo(self: VirtualList, index: number)
	local offset = self.offsets[index]
	if offset then
		self.frame.CanvasPosition = Vector2.new(0, math.max(0, offset - self.unit))
	end
end

return VirtualList
