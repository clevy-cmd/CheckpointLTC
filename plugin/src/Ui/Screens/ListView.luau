--!strict

local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local Actions = require(script.Parent.Parent.Parent.State.Actions)
local Client = require(script.Parent.Parent.Parent.Api.Client)
local Config = require(script.Parent.Parent.Parent.Config)
local Controls = require(script.Parent.Parent.Components.Controls)
local Dropdown = require(script.Parent.Parent.Components.Dropdown)
local GrowingTextBox = require(script.Parent.Parent.Components.GrowingTextBox)
local Kit = require(script.Parent.Parent.Kit)
local Links = require(script.Parent.Parent.Parent.Studio.Links)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Measure = require(script.Parent.Parent.Measure)
local Menus = require(script.Parent.Parent.Components.Menus)
local Overlay = require(script.Parent.Parent.Components.Overlay)
local Store = require(script.Parent.Parent.Parent.State.Store)
local TaskRow = require(script.Parent.Parent.Components.TaskRow)
local TeamPresence = require(script.Parent.Parent.Parent.Studio.TeamPresence)
local Theme = require(script.Parent.Parent.Theme)
local Typography = require(script.Parent.Parent.Typography)
local VirtualList = require(script.Parent.Parent.Layout.VirtualList)

local ListView = {}

local roleNames = { owner = "Owner", admin = "Admin", editor = "Editor", viewer = "View only" }
local sectionRowLines = 0.62
local doneRowLines = 0.5

local function canEdit(detail: any): boolean
	return detail ~= nil
		and (detail.role == "owner" or detail.role == "admin" or detail.role == "editor")
		and not detail.list.archived
end

function ListView.visibleItems(state: Store.State): { any }
	local detail = state.detail
	if not detail then
		return {}
	end
	local items = {}
	for _, item in detail.items do
		if
			not (state.prefs.hideCompleted and item.done)
			and (not state.labelFilter or item.label == state.labelFilter)
		then
			table.insert(items, item)
		end
	end
	local order = state.prefs.sortOrder
	if order == "priority" then
		table.sort(items, function(a, b)
			if (a.priority or 0) ~= (b.priority or 0) then
				return (a.priority or 0) > (b.priority or 0)
			end
			return a.position < b.position
		end)
	elseif order == "due" then
		table.sort(items, function(a, b)
			local x, y = a.dueAt or math.huge, b.dueAt or math.huge
			if x ~= y then
				return x < y
			end
			return a.position < b.position
		end)
	elseif order == "recent" then
		table.sort(items, function(a, b)
			return (a.updatedAt or 0) > (b.updatedAt or 0)
		end)
	end
	return items
end

function ListView.foldKey(kind: string, listId: string, section: string): string
	return kind .. ":" .. listId .. ":" .. section
end

function ListView.arrange(items: { any }, manual: boolean, listId: string): ({ any }, boolean)
	local grouped = false
	if manual then
		for _, item in items do
			if item.section then
				grouped = true
				break
			end
		end
	end
	local order: { string } = {}
	local groups: { [string]: { any } } = {}
	for _, item in items do
		local key = if grouped then item.section or "" else ""
		if not groups[key] then
			groups[key] = {}
			table.insert(order, key)
		end
		table.insert(groups[key], item)
	end
	local out = {}
	for _, key in order do
		local open, done = {}, {}
		for _, item in groups[key] do
			table.insert(if item.done then done else open, item)
		end
		if grouped then
			local folded = Actions.isFolded(ListView.foldKey("section", listId, key))
			table.insert(out, {
				isHeader = true,
				kind = "section",
				section = key,
				title = if key == "" then "No section" else key,
				count = #groups[key],
				done = #done,
				folded = folded,
			})
			if folded then
				continue
			end
		end
		for _, item in open do
			table.insert(out, item)
		end
		if #done > 0 then
			local folded = Actions.isFolded(ListView.foldKey("done", listId, key))
			table.insert(out, { isHeader = true, kind = "done", section = key, count = #done, folded = folded })
			if not folded then
				for _, item in done do
					table.insert(out, item)
				end
			end
		end
	end
	return out, grouped
end

function ListView.sections(items: { any }): { string }
	local order = {}
	for _, item in items do
		local key = item.section or ""
		if not table.find(order, key) then
			table.insert(order, key)
		end
	end
	return order
end

function ListView.new(ctx: any): any
	local maid: Maid.Maid = ctx.maid
	local root = Kit.frame({ Name = "ListView", ClipsDescendants = false })
	local expanded: { [string]: boolean } = {}
	local expandAll = false

	local header = Kit.frame({ Size = UDim2.fromScale(1, 0.11), Parent = root })
	Kit.paddingXY(0.03, 0.08).Parent = header
	local title = Kit.label({ text = "", role = "title", props = { Size = UDim2.fromScale(0.62, 0.5) } })
	title.Parent = header
	local subtitle = Kit.label({
		text = "",
		role = "meta",
		token = "subtext",
		props = { Position = UDim2.fromScale(0, 0.5), Size = UDim2.fromScale(0.62, 0.34) },
	})
	subtitle.Parent = header
	for _, label in { title, subtitle } do
		local padding = label:FindFirstChildOfClass("UIPadding")
		if padding then
			padding.PaddingLeft = UDim.new(0, 0)
		end
	end
	local progress = Kit.surface("line", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.fromScale(0, 0.9),
		Size = UDim2.fromScale(0.56, 0.2),
		Parent = header,
	}, { Kit.create("UICorner", { CornerRadius = UDim.new(0.5, 0) }) })
	progress.Name = "Progress"
	local progressBar = Kit.frame({
		Size = UDim2.fromScale(0, 1),
		BackgroundTransparency = 0,
		BackgroundColor3 = Color3.new(1, 1, 1),
		ClipsDescendants = true,
		Parent = progress,
	}, { Kit.create("UICorner", { CornerRadius = UDim.new(0.5, 0) }) })
	local progressTint = Kit.create("UIGradient", { Parent = progressBar })
	local progressShine = Kit.frame({
		AnchorPoint = Vector2.new(1, 0),
		Size = UDim2.fromScale(0.4, 1),
		BackgroundTransparency = 0,
		BackgroundColor3 = Color3.new(1, 1, 1),
		Parent = progressBar,
	}, {
		Kit.create("UIGradient", {
			Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 1),
				NumberSequenceKeypoint.new(0.5, 0.55),
				NumberSequenceKeypoint.new(1, 1),
			}),
		}),
	})
	local progressText = Kit.label({
		text = "",
		role = "label",
		token = "text",
		noPeek = true,
		props = {
			AnchorPoint = Vector2.new(0, 0.5),
			Position = UDim2.fromScale(0.58, 0.9),
			Size = UDim2.fromScale(0.1, 0.4),
			Parent = header,
		},
	})
	local shownFraction = -1
	local headerButtons = Kit.frame({
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0.05),
		Size = UDim2.fromScale(0.38, 0.62),
		Parent = header,
	}, {
		Kit.list(Enum.FillDirection.Horizontal, Enum.HorizontalAlignment.Right, Enum.VerticalAlignment.Center, 0.02),
	})
	local presenceRow = Kit.frame({
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0.68),
		Size = UDim2.fromScale(0.38, 0.32),
		Parent = header,
	}, {
		Kit.list(Enum.FillDirection.Horizontal, Enum.HorizontalAlignment.Right, Enum.VerticalAlignment.Center, 0.01),
	})

	local filterStrip = Controls.chipStrip({
		Position = UDim2.fromScale(0, 0.11),
		Size = UDim2.fromScale(1, 0.055),
		Parent = root,
	}, 0.03, maid)
	local filters = filterStrip.frame
	local allChip = filterStrip.add("All", nil, 0, function()
		Actions.setLabelFilter(nil)
	end)
	local labelChips = {}
	for index, name in { "Scripting", "UI", "VFX", "Bug" } do
		labelChips[name] = filterStrip.add(name, (Config.labelColors :: any)[name], index, function()
			Actions.setLabelFilter(if Store.get().labelFilter == name then nil else name)
		end)
	end
	local hideDone = filterStrip.add("Hide done", nil, 9, function()
		Actions.setPreference("hideCompleted", not Store.get().prefs.hideCompleted)
	end)

	local content =
		Kit.frame({ Position = UDim2.fromScale(0, 0.17), Size = UDim2.fromScale(1, 0.72), ZIndex = 1, Parent = root })
	local listArea = Kit.frame({ Parent = content })
	local boardArea = Kit.scroll({ Visible = false, ScrollingDirection = Enum.ScrollingDirection.X, Parent = content })

	local empty = Kit.frame({ Size = UDim2.fromScale(1, 1) })
	local emptyLabel = Kit.label({
		text = "",
		role = "body",
		token = "subtext",
		wrap = true,
		align = Enum.TextXAlignment.Center,
		props = { Size = UDim2.fromScale(1, 0.4), Position = UDim2.fromScale(0, 0.2) },
	})
	emptyLabel.Parent = empty

	local view: any = { root = root }
	local current: { any } = {}
	local grouped = false
	local rowWidth = 300
	local shownListId: string? = nil

	local function isExpanded(item: any): boolean
		local value = expanded[item.id]
		if value == nil then
			return expandAll
		end
		return value
	end

	local handlers: TaskRow.Handlers = {
		open = function(item)
			Actions.openDrawer(item.id)
		end,
		toggle = function(item)
			Actions.toggleDone(item.id)
		end,
		menu = function(item)
			view.itemMenu(item)
		end,
		startDrag = function(item, rowRoot)
			view.startDrag(item, rowRoot)
		end,
		editInline = function(item, area)
			view.editInline(item, area)
		end,
		canEdit = function()
			return canEdit(Store.get().detail)
		end,
		canToggle = function(item)
			local state = Store.get()
			return canEdit(state.detail)
				or (Actions.isAssigned(item, state.userId) and state.detail ~= nil and not state.detail.list.archived)
		end,
		isSelected = function(item)
			return Store.get().drawerItemId == item.id
		end,
		presenceOn = function(itemId)
			local detail = Store.get().detail
			if not detail then
				return nil
			end
			for _, person in detail.presence do
				if person.itemId == itemId then
					return person.displayName or person.name or tostring(person.userId)
				end
			end
			return nil
		end,
		isExpanded = isExpanded,
		toggleExpanded = function(item)
			view.setExpanded(item, not isExpanded(item))
		end,
	}

	local function toggleFold(row: any)
		local listId = Store.get().listId
		if not listId or not row.isHeader then
			return
		end
		Actions.setFolded({ ListView.foldKey(row.kind, listId, row.section) }, not row.folded)
	end

	local function buildRow(owner: Maid.Maid?): any
		local rowOwner = owner or maid
		local task = TaskRow.new(handlers, rowOwner)
		local headerFrame = Kit.frame({ Name = "SectionHeader", Visible = false, Parent = task.root })
		local headerFace = Kit.surface("hover", {
			Position = UDim2.fromScale(0.015, 0.08),
			Size = UDim2.fromScale(0.97, 0.84),
			BackgroundTransparency = 1,
			Parent = headerFrame,
		})
		local chevron = Kit.label({
			text = "›",
			role = "label",
			token = "subtext",
			align = Enum.TextXAlignment.Center,
			noPeek = true,
			props = {
				AnchorPoint = Vector2.new(0.5, 0.5),
				Position = UDim2.fromScale(0.045, 0.5),
				Size = UDim2.fromScale(0.05, 0.9),
				Parent = headerFrame,
			},
		})
		local headerTitle = Kit.label({
			text = "",
			role = "label",
			token = "subtext",
			props = { Position = UDim2.fromScale(0.08, 0), Size = UDim2.fromScale(0.62, 1), Parent = headerFrame },
		})
		local headerCount = Kit.label({
			text = "",
			role = "hint",
			token = "dim",
			align = Enum.TextXAlignment.Right,
			noPeek = true,
			props = { Position = UDim2.fromScale(0.7, 0), Size = UDim2.fromScale(0.27, 1), Parent = headerFrame },
		})
		local headerHit = Kit.hitbox({ ZIndex = 4, Parent = headerFrame })
		rowOwner:give(headerHit.MouseEnter:Connect(function()
			if not Overlay.isCovered(headerHit) then
				headerFace.BackgroundTransparency = 0
			end
		end))
		rowOwner:give(headerHit.MouseLeave:Connect(function()
			headerFace.BackgroundTransparency = 1
		end))
		rowOwner:give(headerHit.Activated:Connect(function()
			if task.item and task.item.isHeader and not Overlay.isCovered(headerHit) then
				toggleFold(task.item)
			end
		end))
		Overlay.tooltip(headerHit, "Fold or unfold", nil, rowOwner)

		local baseBind = task.bind
		function task.bind(self: any, item: any, index: number?, units: number?)
			local isHeader = item.isHeader == true
			headerFrame.Visible = isHeader
			for _, child in self.root:GetChildren() do
				if child ~= headerFrame and child:IsA("GuiObject") then
					child.Visible = not isHeader
				end
			end
			if not isHeader then
				baseBind(self, item, index, units)
				return
			end
			self.item = item
			local k = TaskRow.gutter(self.root.AbsoluteSize.X)
			chevron.Position = UDim2.fromScale(0.045 * k, 0.5)
			chevron.Size = UDim2.fromScale(0.05 * k, 0.9)
			headerTitle.Position = UDim2.fromScale(0.08 * k, 0)
			chevron.Rotation = if item.folded then 0 else 90
			if item.kind == "section" then
				Typography.apply(headerTitle, "label")
				Theme.bind(headerTitle, "TextColor3", "subtext")
				headerTitle.Text = string.upper(item.title)
				headerCount.Text = if item.done == 0
					then tostring(item.count)
					elseif self.root.AbsoluteSize.X < 340 then string.format("%d/%d", item.done, item.count)
					else string.format("%d of %d done", item.done, item.count)
			else
				Typography.apply(headerTitle, "hint")
				Theme.bind(headerTitle, "TextColor3", "dim")
				headerTitle.Text = "Done"
				headerCount.Text = tostring(item.count)
			end
		end
		return task
	end

	local function rowLines(item: any, width: number): number
		if item.isHeader then
			return if item.kind == "section" then sectionRowLines else doneRowLines
		end
		return TaskRow.lines(item, width, isExpanded(item))
	end

	local list = VirtualList.new({
		parent = listArea,
		rowRatio = Kit.rows.taskRow,
		build = buildRow,
		empty = empty,
		lineHeight = TaskRow.lineHeight,
		lines = function(item)
			return rowLines(item, rowWidth)
		end,
	}, maid)
	ctx.lock:register(list)

	local boardMaid = Maid.new()
	maid:give(boardMaid)
	local boardLists: { any } = {}
	local boardSections: { string } = {}

	local composerRow = Kit.frame({
		Position = UDim2.fromScale(0, 0.89),
		Size = UDim2.fromScale(1, 0.075),
		ZIndex = 10,
		ClipsDescendants = false,
		Parent = root,
	})
	Kit.paddingXY(0.03, 0.08).Parent = composerRow
	local composerSlot =
		Kit.frame({ Size = UDim2.fromScale(0.86, 1), ZIndex = 10, ClipsDescendants = false, Parent = composerRow })

	local pendingLink: { link: any, name: string, label: string? }? = nil
	local composer
	composer = GrowingTextBox.new({
		parent = composerSlot,
		placeholder = "Add a task",
		action = { icon = "forward", tooltip = "Add the task", shortcut = "Enter" },
		maxLength = function()
			return Store.limit("itemMaxLength", Config.fallbackLimits.itemMaxLength)
		end,
		zIndex = 30,
		onLinesChanged = function()
			Overlay.placeToasts()
		end,
		onSubmit = function(text)
			local state = Store.get()
			local fields: { [string]: any } = {}
			if state.labelFilter then
				fields.label = state.labelFilter
			end
			local attached = pendingLink
			if attached then
				fields.link = attached.link
				fields.label = fields.label or attached.label
				view.clearLink()
			end
			Actions.addItem(text, fields)
			task.defer(function()
				composer:focus()
			end)
		end,
	}, maid)
	view.composer = composer
	view.composerSlot = composerSlot
	local linkButton = Controls.iconButton({
		icon = "link",
		tooltip = "Link my selection, then type the task",
		shortcut = "Bind it in File > Customize Shortcuts",
		onClick = function()
			ctx.addFromSelection()
		end,
		props = { AnchorPoint = Vector2.new(1, 0), Position = UDim2.fromScale(1, 0), Size = UDim2.fromScale(0.12, 1) },
		parent = composerRow,
	}, maid)

	local footer = Kit.frame({ Position = UDim2.fromScale(0, 0.965), Size = UDim2.fromScale(1, 0.035), Parent = root })
	local composerHint = Kit.label({
		text = "Enter or the arrow adds the task. Double click a task to edit it here.",
		role = "hint",
		token = "dim",
		props = { Parent = footer },
	})
	Overlay.registerHint(composerHint)

	local linkStrip = Kit.frame({ Visible = false, Parent = footer })
	Kit.paddingXY(0.03, 0).Parent = linkStrip
	local linkIcon = Kit.icon(Config.icons.link, "accent", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.fromScale(0, 0.5),
		Size = UDim2.fromScale(1, 0.7),
		Parent = linkStrip,
	})
	linkIcon.Name = "LinkIcon"
	local linkText = Kit.label({
		text = "",
		role = "hint",
		token = "subtext",
		props = { Position = UDim2.fromScale(0.05, 0), Size = UDim2.fromScale(0.75, 1), Parent = linkStrip },
	})
	local unlinkText = Kit.label({
		text = "Remove",
		role = "hint",
		token = "dim",
		align = Enum.TextXAlignment.Right,
		noPeek = true,
		props = { Position = UDim2.fromScale(0.8, 0), Size = UDim2.fromScale(0.2, 1), Parent = linkStrip },
	})
	local unlinkHit = Kit.hitbox({ ZIndex = 4, Parent = unlinkText })
	maid:give(unlinkHit.MouseEnter:Connect(function()
		Theme.bind(unlinkText, "TextColor3", "text")
	end))
	maid:give(unlinkHit.MouseLeave:Connect(function()
		Theme.bind(unlinkText, "TextColor3", "dim")
	end))
	maid:give(unlinkHit.Activated:Connect(function()
		view.clearLink()
	end))

	local archivedBar = Kit.surface(
		"warningSoft",
		{ Position = UDim2.fromScale(0.03, 0.895), Size = UDim2.fromScale(0.94, 0.065), Visible = false, Parent = root },
		{}
	)
	local archivedText = Kit.label({
		text = "This list is archived. Unarchive it to make changes.",
		role = "meta",
		props = { Size = UDim2.fromScale(0.7, 1) },
	})
	archivedText.Parent = archivedBar
	local unarchive = Controls.button({
		text = "Unarchive",
		kind = "primary",
		onClick = function()
			local listId = Store.get().listId
			if listId then
				Actions.archiveList(listId, false)
			end
		end,
		props = { Position = UDim2.fromScale(0.72, 0.15), Size = UDim2.fromScale(0.26, 0.7) },
		parent = archivedBar,
	}, maid)

	local viewerBar = Kit.label({
		text = "You can view this list. Ask the owner for edit rights.",
		role = "meta",
		token = "subtext",
		align = Enum.TextXAlignment.Center,
		props = { Position = UDim2.fromScale(0, 0.9), Size = UDim2.fromScale(1, 0.06), Visible = false, Parent = root },
	})

	local undoButton = Controls.iconButton({
		icon = "undo",
		tooltip = "Undo my last change",
		shortcut = "Ctrl+Shift+Z if bound",
		onClick = Actions.undo,
		props = { Size = UDim2.fromScale(0.2, 1), LayoutOrder = 1 },
		parent = headerButtons,
	}, maid)
	local viewToggle = Controls.iconButton({
		icon = "board",
		tooltip = "Switch between list and board view",
		onClick = function()
			Actions.setPreference("view", if Store.get().prefs.view == "board" then "list" else "board")
		end,
		props = { Size = UDim2.fromScale(0.2, 1), LayoutOrder = 2 },
		parent = headerButtons,
	}, maid)
	local peopleButton = Controls.iconButton({
		icon = "people",
		tooltip = "People on this list",
		onClick = function()
			Actions.showView("people")
		end,
		props = { Size = UDim2.fromScale(0.2, 1), LayoutOrder = 3 },
		parent = headerButtons,
	}, maid)
	local menuButton = Controls.iconButton({
		icon = "more",
		tooltip = "List actions",
		onClick = function()
			view.listMenu()
		end,
		props = { Size = UDim2.fromScale(0.2, 1), LayoutOrder = 4, Name = "ListMenu" },
		parent = headerButtons,
	}, maid)
	view.menuButton = menuButton.root

	local function placeHeader(landscape: boolean, headerPx: number, composerPx: number, total: number, width: number)
		subtitle.Visible = not landscape
		presenceRow.Visible = not landscape
		if not landscape then
			title.Size = UDim2.fromScale(0.62, 0.4)
			subtitle.Position = UDim2.fromScale(0, 0.44)
			subtitle.Size = UDim2.fromScale(0.62, 0.24)
			progress.Position = UDim2.fromScale(0, 0.88)
			progress.Size = UDim2.fromScale(0.56, 0.12)
			progressText.Position = UDim2.fromScale(0.58, 0.88)
			progressText.Size = UDim2.fromScale(0.1, 0.26)
			headerButtons.AnchorPoint = Vector2.new(1, 0)
			headerButtons.Position = UDim2.fromScale(1, 0.02)
			headerButtons.Size = UDim2.fromScale(0.38, 0.44)
			presenceRow.Position = UDim2.fromScale(1, 0.48)
			presenceRow.Size = UDim2.fromScale(0.38, 0.24)
			return
		end
		local inner = headerPx * 0.84
		local buttonsShare = math.min(0.3, inner * 0.7 * 4.4 / (width * 0.94))
		title.Size = UDim2.fromScale(0.24, 0.56)
		progress.Position = UDim2.fromScale(0, 0.82)
		progress.Size = UDim2.fromScale(0.17, 0.2)
		progressText.Position = UDim2.fromScale(0.185, 0.82)
		progressText.Size = UDim2.fromScale(0.1, 0.4)
		headerButtons.AnchorPoint = Vector2.new(1, 0.5)
		headerButtons.Position = UDim2.fromScale(1, 0.5)
		headerButtons.Size = UDim2.fromScale(buttonsShare, 0.7)
		local left = 0.27
		local right = 1 - 0.03 - buttonsShare * 0.94 - 0.015
		composerRow.Position = UDim2.fromScale(left, (headerPx - composerPx) / 2 / total)
		composerRow.Size = UDim2.fromScale(math.max(0.1, right - left), composerPx / total)
	end

	local function layout()
		local size = root.AbsoluteSize
		if size.Y <= 0 then
			return
		end
		local total = size.Y
		local landscape = size.X >= 520 and total < Config.widget.shortHeight
		local composerPx = Typography.lineHeight("body") * 1.85
		local headerPx = if landscape
			then math.max(Typography.lineHeight("title") * 1.5, composerPx * 1.12)
			else (Typography.lineHeight("title") + Typography.lineHeight("meta") + Typography.lineHeight("hint")) * 1.4
		local filtersPx = Typography.lineHeight("hint") * 1.7
		local filtersGapPx = if landscape then 0 else Typography.lineHeight("hint") * 0.35
		local footerPx = if pendingLink ~= nil or (not landscape and Overlay.hintsVisible())
			then Typography.lineHeight("hint") * 1.1
			else 0
		local gapPx = Typography.lineHeight("hint") * 0.25
		local barPx = if landscape then 0 else composerPx + gapPx
		local spare = total - headerPx - filtersPx - filtersGapPx - barPx - footerPx - gapPx * 2
		if spare < TaskRow.lineHeight() * 4 then
			filtersPx = 0
			filtersGapPx = 0
		end
		filters.Visible = filtersPx > 0
		local headerShare = headerPx / total
		local filtersShare = filtersPx / total
		local composerShare = composerPx / total
		local footerShare = footerPx / total
		local gapShare = gapPx / total
		header.Size = UDim2.fromScale(1, headerShare)
		local filtersGapShare = filtersGapPx / total
		filters.Position = UDim2.fromScale(0, headerShare + filtersGapShare)
		filters.Size = UDim2.fromScale(1, filtersShare)
		local contentTop = headerShare
			+ filtersGapShare
			+ filtersShare
			+ (if filtersPx > 0 then gapShare * 2 else gapShare)
		local composerTop = 1 - footerShare - composerShare - gapShare
		local contentBottom = if landscape then 1 - footerShare - gapShare else composerTop - gapShare
		content.Position = UDim2.fromScale(0, contentTop)
		content.Size = UDim2.fromScale(1, math.max(0.05, contentBottom - contentTop))
		composerRow.Position = UDim2.fromScale(0, composerTop)
		composerRow.Size = UDim2.fromScale(1, composerShare)
		placeHeader(landscape, headerPx, composerPx, total, size.X)
		local rowWidth = math.max(1, size.X * composerRow.Size.X.Scale * 0.94)
		local linkShare = math.clamp(composerPx * 0.84 * 1.15 / rowWidth, 0.04, 0.12)
		linkButton.root.Size = UDim2.fromScale(linkShare, 1)
		composerSlot.Size = UDim2.fromScale(1 - linkShare - 0.01, 1)
		local barTop = composerRow.Position.Y.Scale
		local barLeft = composerRow.Position.X.Scale
		local barWidth = composerRow.Size.X.Scale
		archivedBar.Position = UDim2.fromScale(barLeft + barWidth * 0.03, barTop + composerShare * 0.08)
		archivedBar.Size = UDim2.fromScale(barWidth * 0.94, composerShare * 0.84)
		viewerBar.Position = UDim2.fromScale(barLeft, barTop)
		viewerBar.Size = UDim2.fromScale(barWidth, composerShare)
		footer.Position = UDim2.fromScale(0, 1 - footerShare)
		footer.Size = UDim2.fromScale(1, footerShare)
		footer.Visible = footerPx > 0
		composerHint.Visible = pendingLink == nil and Overlay.hintsVisible()
		linkStrip.Visible = pendingLink ~= nil
	end
	maid:give(root:GetPropertyChangedSignal("AbsoluteSize"):Connect(layout))
	maid:give(Typography.onResized(layout))

	function view.attachSelection()
		local link, instance = Links.fromSelection()
		if not link or not instance then
			Actions.toast("warning", "Select a part, model or script in the Explorer first.")
			return
		end
		pendingLink = {
			link = link,
			name = Links.describe(link),
			label = if instance:IsA("LuaSourceContainer") then "Scripting" else nil,
		}
		linkText.Text = "Linked to " .. link.path
		composer:setPlaceholder("What needs doing with " .. instance.Name .. "?")
		layout()
		ctx.lock:contentChanged()
		task.defer(function()
			composer:focus()
		end)
	end

	function view.clearLink()
		if not pendingLink then
			return
		end
		pendingLink = nil
		composer:setPlaceholder("Add a task")
		layout()
		ctx.lock:contentChanged()
	end

	function view.draft(): any
		return { text = composer:getText(), link = if pendingLink then pendingLink.link else nil }
	end

	function view.toastAnchor(): number?
		if not root.Visible then
			return nil
		end
		if composerRow.Visible then
			return composer.box.AbsolutePosition.Y
		elseif archivedBar.Visible then
			return archivedBar.AbsolutePosition.Y
		elseif viewerBar.Visible then
			return viewerBar.AbsolutePosition.Y
		end
		return nil
	end

	function view.setExpanded(item: any, value: boolean)
		expanded[item.id] = if value == expandAll then nil else value
		ctx.lock:contentChanged()
	end

	local function setExpandAll(value: boolean)
		expandAll = value
		table.clear(expanded)
		ctx.lock:contentChanged()
	end

	local function sectionKeys(listId: string): { string }
		local detail = Store.get().detail
		local keys = {}
		if not detail then
			return keys
		end
		for _, name in ListView.sections(detail.items) do
			table.insert(keys, ListView.foldKey("section", listId, name))
		end
		return keys
	end

	function view.autoAssignMenu()
		local listId = Store.get().listId
		if listId and Actions.requireOnline("Automatic task assignments") then
			Dropdown.open(Menus.autoAssign(listId))
		end
	end

	function view.listMenu()
		local state = Store.get()
		local detail = state.detail
		local listId = state.listId
		if not detail or not listId then
			return
		end
		local role = detail.role
		local items: { Dropdown.Item } = {}
		local function add(text: string, run: () -> (), extra: { [string]: any }?)
			local entry: any = { text = text, run = run }
			for key, value in extra or {} do
				entry[key] = value
			end
			table.insert(items, entry)
		end
		local function divider()
			if #items > 0 and not items[#items].divider then
				table.insert(items, { text = "", divider = true })
			end
		end
		if role == "owner" or role == "admin" then
			add("Rename list", function()
				Overlay.prompt({
					title = "Rename list",
					placeholder = "List name",
					initial = detail.list.title,
					confirm = "Rename",
					maxLength = Store.limit("titleMaxLength", Config.fallbackLimits.titleMaxLength),
					onConfirm = function(text)
						Actions.renameList(listId, text)
					end,
				})
			end)
			if detail.list.placeId == game.PlaceId and game.PlaceId > 0 then
				add("Unpin from this game", function()
					Actions.pinToGame(listId, false)
				end)
			elseif game.PlaceId > 0 then
				add("Pin to this game", function()
					Actions.pinToGame(listId, true)
				end)
			end
			table.insert(items, {
				text = if #(detail.list.autoAssignees or {}) > 0
					then "Auto assign new tasks (on)"
					else "Auto assign new tasks",
				items = if state.mode == "local" then nil else Menus.autoAssign(listId),
				run = if state.mode == "local"
					then function()
						Actions.requireOnline("Automatic task assignments")
					end
					else nil,
			})
		end
		add("Duplicate list", function()
			Actions.duplicateList(listId)
		end)
		table.insert(items, {
			text = "Export",
			items = function()
				return {
					{
						text = "Markdown",
						run = function()
							view.export("md")
						end,
					},
					{
						text = "JSON",
						run = function()
							view.export("json")
						end,
					},
				}
			end,
		})
		divider()
		local keys = sectionKeys(listId)
		local anyFolded = false
		for _, key in keys do
			if Actions.isFolded(key) then
				anyFolded = true
			end
		end
		if #keys > 1 then
			add(if anyFolded then "Unfold all sections" else "Fold all sections", function()
				Actions.setFolded(keys, not anyFolded)
			end)
		end
		add(if expandAll then "Shorten long tasks" else "Show long tasks in full", function()
			setExpandAll(not expandAll)
		end)
		if role ~= "viewer" then
			divider()
			add("Activity log", function()
				Actions.showView("activity")
			end)
			add("In game reports inbox", function()
				Actions.showView("inbox")
			end)
			add("Scan scripts for TODO comments", function()
				ctx.scanTodos()
			end)
		end
		divider()
		if role == "owner" then
			add(if detail.list.archived then "Unarchive list" else "Archive list", function()
				Actions.archiveList(listId, not detail.list.archived)
			end)
			add("Delete list", function()
				Overlay.confirm({
					title = "Delete " .. detail.list.title .. "?",
					body = string.format(
						"This moves the list and its %d tasks to the trash. Everyone you shared it with loses access right away. You can restore it from the trash for 30 days, then it is gone for good.",
						#detail.items
					),
					confirm = "Delete list",
					danger = true,
					onConfirm = function()
						Actions.deleteList(listId)
					end,
				})
			end, { danger = true })
		else
			local openedByCode = false
			for _, summary in if state.home then state.home.opened else {} do
				if summary.id == listId then
					openedByCode = true
				end
			end
			if openedByCode then
				add("Remove from my sidebar", function()
					Actions.forgetList(listId)
				end)
			end
			add("Leave this list", function()
				Overlay.confirm({
					title = "Leave " .. detail.list.title .. "?",
					body = "You lose access to this list. The owner can add you back later.",
					confirm = "Leave list",
					danger = true,
					onConfirm = function()
						Actions.removePerson(listId, state.userId, detail.assigned)
						Actions.forgetList(listId)
					end,
				})
			end, { danger = true })
		end
		Dropdown.open(items, menuButton.root)
	end

	function view.export(format: string)
		local listId = Store.get().listId
		if not listId then
			return
		end
		Actions.exportList(listId, format, function(url)
			Overlay.prompt({
				title = "Export ready",
				body = if Store.get().mode == "local"
					then "Copy these contents into a file on your computer. No upload is needed."
					else "Copy this link and open it in your browser to download the file. It works for 10 minutes.",
				placeholder = "",
				initial = url,
				confirm = "Done",
				maxLength = if Store.get().mode == "local" then #url else 500,
				multiline = Store.get().mode == "local",
				readOnly = true,
			})
		end)
	end

	function view.itemMenu(item: any)
		if item.isHeader then
			return
		end
		local itemId = item.id
		Dropdown.open(function()
			local state = Store.get()
			local live: any = nil
			for _, entry in if state.detail then state.detail.items else {} do
				if entry.id == itemId then
					live = entry
				end
			end
			if not live then
				return {}
			end
			local editable = canEdit(state.detail)
			local items: { Dropdown.Item } = {}
			local function add(text: string, run: () -> (), extra: { [string]: any }?)
				local entry: any = { text = text, run = run }
				for key, value in extra or {} do
					entry[key] = value
				end
				table.insert(items, entry)
			end
			local function divider()
				if #items > 0 and not items[#items].divider then
					table.insert(items, { text = "", divider = true })
				end
			end
			add("Open details", function()
				Actions.openDrawer(itemId)
			end)
			if handlers.canToggle(live) then
				add(if live.done then "Mark not done" else "Mark done", function()
					Actions.toggleDone(itemId)
				end)
			end
			if live.link then
				add("Go to " .. Links.describe(live.link), function()
					local _, message = Links.open(live.link)
					Actions.toast("info", message)
				end)
			end
			if TaskRow.isLong(live, rowWidth) then
				add(if isExpanded(live) then "Show less" else "Show full text", function()
					view.setExpanded(live, not isExpanded(live))
				end)
			end
			if editable then
				divider()
				table.insert(items, {
					text = "Assign",
					items = if state.mode == "local" then nil else Menus.assign(itemId),
					run = if state.mode == "local"
						then function()
							Actions.requireOnline("Task assignments")
						end
						else nil,
				})
				table.insert(items, { text = "Priority", items = Menus.priority(itemId) })
				table.insert(items, { text = "Label", items = Menus.label(itemId) })
				table.insert(items, { text = "Move to section", items = Menus.section(itemId) })
				divider()
				add("Edit text", function()
					Actions.openDrawer(itemId)
				end)
				add("Split task", function()
					ctx.splitTask(live)
				end)
				add(if live.link then "Link to my selection instead" else "Link to my selection", function()
					local link = Links.fromSelection()
					if link then
						Actions.updateItem(itemId, { link = link })
						Actions.toast("success", "Linked to " .. Links.describe(link) .. ".")
					else
						Actions.toast("warning", "Select something in the Explorer first.")
					end
				end)
				if live.link then
					add("Remove the link", function()
						Actions.updateItem(itemId, { link = Client.null })
					end)
				end
				divider()
				add("Delete task", function()
					local run = function()
						Actions.deleteItem(itemId)
					end
					if state.prefs.confirmDelete then
						Overlay.confirm({
							title = "Delete this task?",
							body = '"'
								.. live.text
								.. '" moves to the trash. You or another editor can restore it for 30 days.',
							confirm = "Delete task",
							danger = true,
							onConfirm = run,
						})
					else
						run()
					end
				end, { danger = true })
			end
			return items
		end)
	end

	local inlineMaid = Maid.new()
	maid:give(inlineMaid)

	function view.editInline(item: any, area: GuiObject)
		inlineMaid:clean()
		local origin = root.AbsolutePosition
		local size = root.AbsoluteSize
		local baseHeight = math.max(area.AbsoluteSize.Y, size.Y * 0.075)
		local width = area.AbsoluteSize.X + size.X * 0.08
		local top = area.AbsolutePosition.Y
		local slot = Kit.frame({
			Position = UDim2.fromScale((area.AbsolutePosition.X - origin.X) / size.X, (top - origin.Y) / size.Y),
			Size = UDim2.fromScale(width / size.X, baseHeight / size.Y),
			ZIndex = 40,
			ClipsDescendants = false,
			Parent = root,
		})
		inlineMaid:give(slot)
		Overlay.registerFloating(slot)
		inlineMaid:give(function()
			Overlay.unregisterFloating(slot)
		end)
		local editorMaid = Maid.new()
		inlineMaid:give(editorMaid)
		local editor
		local function grow()
			if not editor then
				return
			end
			local room = origin.Y + size.Y - top - Typography.lineHeight("hint")
			local height = math.clamp(editor:fitHeight(width), baseHeight, math.max(baseHeight, room))
			slot.Size = UDim2.fromScale(width / size.X, height / size.Y)
		end
		editor = GrowingTextBox.new({
			parent = slot,
			placeholder = "Task text",
			fill = true,
			action = { icon = "check", tooltip = "Save", shortcut = "Enter" },
			maxLength = function()
				return Store.limit("itemMaxLength", Config.fallbackLimits.itemMaxLength)
			end,
			zIndex = 41,
			keepOnSubmit = true,
			onLinesChanged = grow,
			onSubmit = function(text)
				if text ~= item.text then
					Actions.updateItem(item.id, { text = text }, "Task updated.", table.clone(item))
				end
			end,
			onFocusLost = function()
				task.defer(function()
					inlineMaid:clean()
				end)
			end,
		}, editorMaid)
		editor:setText(item.text)
		grow()
		task.defer(function()
			editor:focus()
			editor.input.CursorPosition = #editor.input.Text + 1
		end)
	end

	local dragMaid = Maid.new()
	maid:give(dragMaid)

	local function neighbor(data: { any }, from: number, step: number, skip: string): any?
		local index = from
		while data[index] and data[index].id == skip do
			index += step
		end
		return data[index]
	end

	local function hovered(x: number): (any?, number?)
		if Store.get().prefs.view ~= "board" then
			return list, nil
		end
		for index, columnList in boardLists do
			local frame = columnList.frame
			if x >= frame.AbsolutePosition.X and x <= frame.AbsolutePosition.X + frame.AbsoluteSize.X then
				return columnList, index
			end
		end
		return nil, nil
	end

	local function dropTarget(
		target: any,
		column: number?,
		gap: number,
		itemId: string
	): (string?, string?, string?, boolean)
		local data = target.data
		local above = neighbor(data, gap - 1, -1, itemId)
		local below = neighbor(data, gap, 1, itemId)
		local still = data[gap - 1] ~= nil and data[gap - 1].id == itemId or data[gap] ~= nil and data[gap].id == itemId
		if column then
			return if above then above.id else nil, if below then below.id else nil, boardSections[column], still
		end
		local section: string? = nil
		for index = gap - 1, 1, -1 do
			local row = data[index]
			if row and row.isHeader then
				section = row.section
				break
			end
		end
		if above and above.isHeader then
			above = nil
		end
		if below and below.isHeader then
			below = nil
		end
		return if above then above.id else nil,
			if below then below.id else nil,
			if grouped then (section or "") else nil,
			still
	end

	function view.startDrag(item: any, rowRoot: GuiObject)
		dragMaid:clean()
		local layer = Overlay.layer()
		if not layer then
			return
		end
		local size = rowRoot.AbsoluteSize.Y
		local lists = if Store.get().prefs.view == "board" then table.clone(boardLists) else { list }
		local capture = Kit.hitbox({ ZIndex = 150, Parent = layer })
		dragMaid:give(capture)
		local ghost = Kit.surface("selected", {
			ZIndex = 151,
			Size = UDim2.fromScale(rowRoot.AbsoluteSize.X / layer.AbsoluteSize.X, size / layer.AbsoluteSize.Y),
			Parent = layer,
		}, {})
		dragMaid:give(ghost)
		local ghostText = Kit.label({ text = item.text, role = "body", props = { ZIndex = 152 } })
		ghostText.Parent = ghost
		local target: any, column: number?, gap: number? = nil, nil, nil
		local pointer = Vector2.zero
		for _, each in lists do
			each:setDrag(item.id, nil, size)
		end
		dragMaid:give(function()
			for _, each in lists do
				each:setDrag(nil, nil)
			end
		end)
		local function aim(x: number, y: number)
			pointer = Vector2.new(x, y)
			local origin = layer.AbsolutePosition
			local total = layer.AbsoluteSize
			ghost.Position =
				UDim2.fromScale((x - origin.X) / total.X - 0.05, (y - origin.Y) / total.Y - ghost.Size.Y.Scale / 2)
			target, column = hovered(x)
			gap = if target then target:gapAt(y) else nil
			for _, each in lists do
				each:setDrag(item.id, if each == target then gap else nil, size)
			end
		end
		dragMaid:give(capture.MouseMoved:Connect(aim))
		dragMaid:give(RunService.Heartbeat:Connect(function(dt)
			local frame = target and target.frame
			if not frame then
				return
			end
			local top, bottom = frame.AbsolutePosition.Y, frame.AbsolutePosition.Y + frame.AbsoluteSize.Y
			local edge = math.max(size, frame.AbsoluteSize.Y * 0.08)
			local push = 0
			if pointer.Y < top + edge then
				push = -1
			elseif pointer.Y > bottom - edge then
				push = 1
			end
			if push ~= 0 then
				local limit = math.max(0, frame.AbsoluteCanvasSize.Y - frame.AbsoluteSize.Y)
				local y = math.clamp(frame.CanvasPosition.Y + push * size * 6 * dt, 0, limit)
				if y ~= frame.CanvasPosition.Y then
					frame.CanvasPosition = Vector2.new(0, y)
					aim(pointer.X, pointer.Y)
				end
			end
		end))
		dragMaid:give(capture.MouseButton1Up:Connect(function(x, y)
			aim(x, y)
			local landing, landingColumn, landingGap = target, column, gap
			if not landing or not landingGap then
				dragMaid:clean()
				return
			end
			local aboveId, belowId, section, still = dropTarget(landing, landingColumn, landingGap, item.id)
			if still then
				dragMaid:clean()
				return
			end
			if section == "status:todo" or section == "status:done" then
				local done = section == "status:done"
				if done ~= item.done then
					Actions.toggleDone(item.id)
				end
				if aboveId or belowId then
					Actions.moveItem(item.id, aboveId, belowId, nil)
				end
			elseif aboveId or belowId then
				Actions.moveItem(item.id, aboveId, belowId, section)
			elseif section ~= nil and section ~= (item.section or "") then
				Actions.updateItem(item.id, { section = if section == "" then Client.null else section })
			end
			dragMaid:clean()
		end))
		dragMaid:give(capture.MouseLeave:Connect(function()
			dragMaid:clean()
		end))
	end

	local function renderBoard(items: { any })
		local sections = ListView.sections(items)
		if #sections <= 1 and (sections[1] == nil or sections[1] == "") then
			sections = { "status:todo", "status:done" }
		end
		local same = #sections == #boardSections
		if same then
			for index, name in sections do
				if boardSections[index] ~= name then
					same = false
				end
			end
		end
		if not same then
			for _, columnList in boardLists do
				ctx.lock:unregister(columnList)
			end
			boardMaid:clean()
			table.clear(boardLists)
			boardSections = sections
			local columns = #sections
			for index, name in sections do
				local column = Kit.frame({
					Position = UDim2.fromScale((index - 1) / columns, 0),
					Size = UDim2.fromScale(1 / columns, 1),
					Parent = boardArea,
				})
				boardMaid:give(column)
				local card = Kit.surface(
					"sidebar",
					{ Position = UDim2.fromScale(0.02, 0), Size = UDim2.fromScale(0.96, 1), Parent = column },
					{}
				)
				local columnTitle = Kit.label({
					text = if name == "status:todo"
						then "To do"
						elseif name == "status:done" then "Done"
						elseif name == "" then "No section"
						else name,
					role = "label",
					token = "subtext",
					props = { Size = UDim2.fromScale(1, 0.07) },
				})
				columnTitle.Parent = card
				local holder =
					Kit.frame({ Position = UDim2.fromScale(0, 0.07), Size = UDim2.fromScale(1, 0.93), Parent = card })
				local columnList
				columnList = VirtualList.new({
					parent = holder,
					rowRatio = Kit.rows.taskRow,
					build = function()
						return buildRow(boardMaid)
					end,
					lineHeight = TaskRow.lineHeight,
					lines = function(item)
						return rowLines(item, TaskRow.widthIn(columnList.frame))
					end,
				}, boardMaid)
				ctx.lock:register(columnList)
				table.insert(boardLists, columnList)
			end
		end
		local perView = math.clamp(math.floor(content.AbsoluteSize.X / 260), 1, #boardSections)
		boardArea.CanvasSize = UDim2.fromScale(#boardSections / perView, 0)
		for index, name in boardSections do
			local open, done = {}, {}
			for _, item in items do
				local matches = if name == "status:todo"
					then not item.done
					elseif name == "status:done" then item.done
					else (item.section or "") == name
				if matches then
					table.insert(if item.done then done else open, item)
				end
			end
			for _, item in done do
				table.insert(open, item)
			end
			boardLists[index]:setData(open)
		end
	end

	local function renderProgress(detail: any)
		local done = 0
		for _, item in detail.items do
			if item.done then
				done += 1
			end
		end
		local total = #detail.items
		local fraction = if total > 0 then done / total else 0
		progress.Visible = total > 0
		progressText.Visible = total > 0
		progressText.Text = string.format("%d%%", math.floor(fraction * 100 + 0.5))
		local finished = total > 0 and done == total
		local accent, success = Theme.get("accent"), Theme.get("success")
		local tail = accent:Lerp(Config.accents.purple, 0.45)
		progressTint.Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, if finished then success:Lerp(accent, 0.3) else tail),
			ColorSequenceKeypoint.new(1, if finished then success else accent:Lerp(success, 0.3 + 0.7 * fraction)),
		})
		Theme.bind(progressText, "TextColor3", if finished then "success" else "text")
		progressText.Size = UDim2.fromScale(
			math.min(0.14, Measure.width(progressText.Text, "label") / math.max(1, header.AbsoluteSize.X) * 1.15),
			0.4
		)
		TweenService:Create(
			progressBar,
			TweenInfo.new(0.35, Enum.EasingStyle.Quint, Enum.EasingDirection.Out),
			{ Size = UDim2.fromScale(fraction, 1) }
		):Play()
		if shownFraction >= 0 and fraction ~= shownFraction and fraction > 0 then
			progressShine.Position = UDim2.fromScale(0, 0)
			TweenService:Create(
				progressShine,
				TweenInfo.new(0.6, Enum.EasingStyle.Sine, Enum.EasingDirection.Out),
				{ Position = UDim2.fromScale(1.4, 0) }
			):Play()
		else
			progressShine.Position = UDim2.fromScale(1.4, 0)
		end
		shownFraction = fraction
		return done, total
	end
	maid:give(Theme.onChanged(function()
		local detail = Store.get().detail
		if detail then
			renderProgress(detail)
		end
	end))

	function view.render(state: Store.State)
		local detail = state.detail
		if state.listId ~= shownListId then
			shownListId = state.listId
			shownFraction = -1
			table.clear(expanded)
			expandAll = false
			view.clearLink()
			Dropdown.close()
		end
		if not detail then
			local knownTitle = nil
			if state.home and state.listId then
				for _, group in { state.home.mine, state.home.assigned, state.home.opened } do
					for _, summary in group or {} do
						if summary.id == state.listId then
							knownTitle = summary.title
						end
					end
				end
			end
			title.Text = if state.detailLoading then "Loading" else (knownTitle or state.detailError or "")
			subtitle.Text = ""
			if state.detailError and not state.detailLoading then
				composerRow.Visible = false
				composerHint.Visible = false
				archivedBar.Visible = false
				viewerBar.Visible = false
			end
			progress.Visible = false
			progressText.Visible = false
			list:setData({})
			emptyLabel.Text = if state.detailLoading then "Loading your list" else (state.detailError or "")
			return
		end
		title.Text = detail.list.title
		local done, total = renderProgress(detail)
		local roleText = roleNames[detail.role] or detail.role
		subtitle.Text = string.format(
			"%s  ·  %d of %d done%s%s",
			roleText,
			done,
			total,
			if detail.assigned then "  ·  assigned to you" else "",
			if detail.list.archived then "  ·  archived" else ""
		)
		peopleButton.setVisible(detail.role ~= "viewer")
		undoButton.setVisible(canEdit(detail))
		viewToggle.setActive(state.prefs.view == "board")

		for _, child in presenceRow:GetChildren() do
			if child:IsA("ImageLabel") then
				child:Destroy()
			end
		end
		local shown: { [number]: boolean } = {}
		local inSession = TeamPresence.inSession()
		for _, person in detail.presence do
			if not shown[person.userId] and person.userId ~= state.userId then
				shown[person.userId] = true
				TaskRow.avatar(person.userId, { Size = UDim2.fromScale(0.12, 1), Parent = presenceRow })
			end
		end
		for _, userId in inSession do
			if not shown[userId] and userId ~= state.userId then
				shown[userId] = true
				local avatar = TaskRow.avatar(userId, { Size = UDim2.fromScale(0.12, 1), Parent = presenceRow })
				avatar.ImageTransparency = 0.35
			end
		end

		allChip.setSelected(state.labelFilter == nil)
		for name, chip in labelChips do
			chip.setSelected(state.labelFilter == name)
		end
		hideDone.setSelected(state.prefs.hideCompleted == true)

		local editable = canEdit(detail)
		composerRow.Visible = editable
		composerHint.Visible = pendingLink == nil and Overlay.hintsVisible()
		archivedBar.Visible = detail.list.archived
		unarchive.root.Visible = detail.role == "owner"
		viewerBar.Visible = not editable and not detail.list.archived
		linkButton.setVisible(editable)
		if not editable then
			view.clearLink()
		end
		layout()

		local items = ListView.visibleItems(state)
		rowWidth = TaskRow.widthIn(list.frame)
		emptyLabel.Text = if #detail.items == 0
			then (if editable
				then "No tasks yet. Type one below and press Enter or the arrow."
				else "This list has no tasks yet.")
			else "Nothing matches these filters."

		local board = state.prefs.view == "board"
		listArea.Visible = not board
		boardArea.Visible = board
		if board then
			renderBoard(items)
		else
			current, grouped = ListView.arrange(items, state.prefs.sortOrder == "manual", detail.list.id)
			list:setData(current)
		end
	end

	return view
end

return ListView
