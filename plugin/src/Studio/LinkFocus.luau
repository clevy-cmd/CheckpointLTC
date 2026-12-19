--!strict

local CoreGui = game:GetService("CoreGui")
local Selection = game:GetService("Selection")

local Links = require(script.Parent.Links)
local Maid = require(script.Parent.Parent.Core.Maid)
local Store = require(script.Parent.Parent.State.Store)
local Theme = require(script.Parent.Parent.Ui.Theme)

local LinkFocus = {}

local maxOutlines = 20

local function shapes(target: Instance): { Instance }
	if target:IsA("PVInstance") then
		return { target }
	end
	local found = {}
	local queue = target:GetChildren()
	local index = 1
	while index <= #queue and #found < maxOutlines do
		local child = queue[index]
		index += 1
		if child:IsA("PVInstance") then
			table.insert(found, child)
		else
			for _, grandchild in child:GetChildren() do
				table.insert(queue, grandchild)
			end
		end
	end
	if #found > 0 then
		return found
	end
	local holder = target:FindFirstAncestorWhichIsA("PVInstance")
	return if holder then { holder } else {}
end

local function findItem(state: Store.State): any?
	local detail = state.detail
	if not state.drawerItemId or not detail then
		return nil
	end
	for _, item in detail.items do
		if item.id == state.drawerItemId then
			return item
		end
	end
	return nil
end

function LinkFocus.start(maid: Maid.Maid)
	local holder = Instance.new("Folder")
	holder.Name = "CheckpointLTCLinkOutline"
	holder.Parent = CoreGui
	maid:give(holder)

	local shownFor: string? = nil
	local target: Instance? = nil

	local function clear()
		target = nil
		holder:ClearAllChildren()
	end

	local function outline(instance: Instance)
		local color = Theme.get("accent")
		for _, shape in shapes(instance) do
			if not shape:IsDescendantOf(workspace) then
				continue
			end
			if shape:IsA("BasePart") and shape.Transparency >= 0.99 then
				local box = Instance.new("SelectionBox")
				box.Adornee = shape
				box.Color3 = color
				box.SurfaceColor3 = color
				box.SurfaceTransparency = 0.8
				box.LineThickness = 0.04
				box.Parent = holder
				continue
			end
			local highlight = Instance.new("Highlight")
			highlight.Adornee = shape
			highlight.FillColor = color
			highlight.OutlineColor = color
			highlight.FillTransparency = 0.8
			highlight.OutlineTransparency = 0
			highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
			highlight.Parent = holder
		end
	end

	local function sync(state: Store.State)
		local item = if state.display.selectLinked then findItem(state) else nil
		local link = item and item.link
		local key = if type(link) == "table" and type(link.path) == "string" then item.id .. "|" .. link.path else nil
		if key == shownFor then
			return
		end
		shownFor = key
		clear()
		if not key then
			return
		end
		if link.placeId and game.PlaceId > 0 and link.placeId ~= game.PlaceId then
			return
		end
		local found = Links.resolve(link)
		if not found then
			return
		end
		target = found
		Selection:Set({ found })
		outline(found)
	end

	maid:give(Store.changed:connect(sync).disconnect)
	maid:give(Selection.SelectionChanged:Connect(function()
		local current = target
		if current and not table.find(Selection:Get(), current) then
			clear()
		end
	end))
	maid:give(Theme.onChanged(function()
		local color = Theme.get("accent")
		for _, highlight in holder:GetChildren() do
			if highlight:IsA("Highlight") then
				highlight.FillColor = color
				highlight.OutlineColor = color
			elseif highlight:IsA("SelectionBox") then
				highlight.Color3 = color
				highlight.SurfaceColor3 = color
			end
		end
	end))
	sync(Store.get())
end

return LinkFocus
