--!strict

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
local Menus = require(script.Parent.Parent.Components.Menus)
local Overlay = require(script.Parent.Parent.Components.Overlay)
local Stack = require(script.Parent.Parent.Layout.Stack)
local Store = require(script.Parent.Parent.Parent.State.Store)
local Time = require(script.Parent.Parent.Parent.Core.Time)

local Drawer = {}

local function findItem(state: Store.State): any
	local detail = state.detail
	if not detail or not state.drawerItemId then
		return nil
	end
	for _, item in detail.items do
		if item.id == state.drawerItemId then
			return item
		end
	end
	return nil
end

function Drawer.new(ctx: any): any
	local maid: Maid.Maid = ctx.maid
	local root = Kit.surface("canvas", {
		Name = "Drawer",
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(2, 0),
		Size = UDim2.fromScale(0.9, 1),
		ZIndex = 50,
		Visible = false,
		ClipsDescendants = true,
	})
	Kit.hitbox({ ZIndex = 50, Parent = root })
	local view: any = { root = root, applyCollapse = function() end }
	Overlay.registerFloating(root)

	local top = Kit.frame({ Size = UDim2.fromScale(1, 0.08), ZIndex = 51, Parent = root })
	Kit.paddingXY(0.03, 0.12).Parent = top
	local topTitle = Kit.label({
		text = "Task",
		role = "label",
		token = "subtext",
		props = { Size = UDim2.fromScale(0.5, 1), ZIndex = 51 },
	})
	topTitle.Parent = top
	local textCollapsed = false
	function view.setCollapsed(value: boolean)
		textCollapsed = value
		view.applyCollapse()
	end
	local collapseButton = Controls.button({
		text = "Collapse",
		kind = "ghost",
		tooltip = "Shrink the task text so the details move up",
		onClick = function()
			textCollapsed = not textCollapsed
			view.applyCollapse()
		end,
		props = {
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.fromScale(0.89, 0.1),
			Size = UDim2.fromScale(0.34, 0.8),
			ZIndex = 52,
		},
		parent = top,
	}, maid)
	Controls.iconButton({
		icon = "close",
		tooltip = "Close details",
		shortcut = "Esc",
		onClick = function()
			Actions.openDrawer(nil)
		end,
		props = {
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.fromScale(1, 0),
			Size = UDim2.fromScale(0.1, 1),
			ZIndex = 52,
		},
		parent = top,
	}, maid)

	local body =
		Kit.frame({ Position = UDim2.fromScale(0, 0.08), Size = UDim2.fromScale(1, 0.92), ZIndex = 51, Parent = root })
	local contentMaid = Maid.new()
	maid:give(contentMaid)
	local stack = Stack.new(body, maid, { ZIndex = 51 })
	Kit.paddingXY(0.04, 0).Parent = stack.frame
	ctx.lock:register(stack)

	local shownId: string? = nil
	local shownVersion = ""
	local open = false

	local function save(itemId: string, fields: { [string]: any }, message: string?, editorBase: any?)
		Actions.updateItem(itemId, fields, message, editorBase)
	end

	local function stackedAt(width: number?, designWidth: number): boolean
		return (width or designWidth) < 330
	end

	local function fieldRow(text: string): (Frame, Frame)
		local row = Kit.frame({ ZIndex = 52 })
		local label = Kit.label({
			text = text,
			role = "hint",
			token = "dim",
			props = { Name = "FieldLabel", Size = UDim2.fromScale(0.26, 1), ZIndex = 52, Parent = row },
		})
		local slot = Kit.frame({
			Name = "FieldSlot",
			Position = UDim2.fromScale(0.26, 0.1),
			Size = UDim2.fromScale(0.74, 0.8),
			ZIndex = 52,
			Parent = row,
		})
		stack:add(row, function(designWidth: number, width: number?)
			local stacked = stackedAt(width, designWidth)
			local padding = label:FindFirstChildOfClass("UIPadding")
			if padding then
				padding.PaddingLeft = UDim.new(if stacked then 0 else 0.05, 0)
			end
			label.Size = UDim2.fromScale(if stacked then 1 else 0.26, if stacked then 0.4 else 1)
			slot.Position = UDim2.fromScale(if stacked then 0 else 0.26, if stacked then 0.42 else 0.1)
			slot.Size = UDim2.fromScale(if stacked then 1 else 0.74, if stacked then 0.52 else 0.8)
			return if stacked then Kit.rows.field / 1.8 else Kit.rows.field
		end)
		return row, slot
	end

	local function chipRow(
		parent: Instance,
		values: { { text: string, value: any, color: Color3? } },
		selected: any,
		onPick: (any) -> ()
	)
		local strip = Controls.chipStrip({ ZIndex = 52, Parent = parent }, 0, contentMaid)
		for index, entry in values do
			local chip = strip.add(entry.text, entry.color, index, function()
				onPick(entry.value)
			end)
			chip.setSelected(entry.value == selected)
		end
	end

	local function build(item: any, keepScroll: boolean)
		local editorBase = table.clone(item)
		local scroll = if keepScroll then stack.frame.CanvasPosition else Vector2.zero
		contentMaid:clean()
		stack:clear()
		local state = Store.get()
		local detail = state.detail :: any
		local editable = detail
			and (detail.role == "owner" or detail.role == "admin" or detail.role == "editor")
			and not detail.list.archived
		local mine = Actions.isAssigned(item, state.userId)
		local canToggle = editable or (mine and detail ~= nil and not detail.list.archived)

		local titleRow = Kit.frame({ ZIndex = 52, ClipsDescendants = false })
		local titleBox
		titleBox = GrowingTextBox.new({
			parent = titleRow,
			placeholder = "Task text",
			fill = true,
			action = if editable then { icon = "check", tooltip = "Save the task text", shortcut = "Enter" } else nil,
			maxLength = function()
				return Store.limit("itemMaxLength", Config.fallbackLimits.itemMaxLength)
			end,
			zIndex = 60,
			keepOnSubmit = true,
			onFocusLost = function(text, confirmed)
				local trimmed = string.match(text, "^%s*(.-)%s*$") or ""
				if editable and trimmed ~= "" and trimmed ~= editorBase.text then
					save(item.id, { text = trimmed }, "Task updated.", editorBase)
				elseif editable and confirmed then
					Actions.toast("info", "No changes to save.")
				end
			end,
			onLinesChanged = function()
				stack:lock()
			end,
		}, contentMaid)
		titleBox:setText(item.text)
		titleBox:setEditable(editable)
		view.boxes = { titleBox }
		stack:add(titleRow, function(designWidth: number, width: number?)
			local lines = if textCollapsed then Config.interaction.titleCollapsedLines else nil
			return designWidth / titleBox:fitHeight(width or designWidth, lines)
		end)
		function view.applyCollapse()
			collapseButton.setText(if textCollapsed then "Expand" else "Collapse")
			stack:lock()
		end
		collapseButton.setText(if textCollapsed then "Expand" else "Collapse")

		local doneRow = Kit.frame({ ZIndex = 52 })
		local doneButton = Controls.button({
			text = if item.done then "Done  ✓" else "Mark done",
			kind = if item.done then "secondary" else "primary",
			onClick = function()
				Actions.toggleDone(item.id)
			end,
			props = { Size = UDim2.fromScale(0.48, 1), ZIndex = 52 },
			parent = doneRow,
		}, contentMaid)
		local doneFace = doneButton.root
		doneButton.setEnabled(canToggle)
		local updated = Kit.label({
			text = if item.updatedBy
				then "Changed by " .. Store.shortName(item.updatedBy) .. " " .. Time.ago(item.updatedAt or 0)
				else "",
			role = "hint",
			token = "dim",
			wrap = true,
			props = { Position = UDim2.fromScale(0.52, 0), Size = UDim2.fromScale(0.48, 1), ZIndex = 52 },
		})
		updated.Parent = doneRow
		stack:add(doneRow, function(designWidth: number, width: number?)
			local stacked = stackedAt(width, designWidth)
			doneFace.Size = UDim2.fromScale(if stacked then 1 else 0.48, if stacked then 0.58 else 1)
			updated.Position = UDim2.fromScale(if stacked then 0 else 0.52, if stacked then 0.62 else 0)
			updated.Size = UDim2.fromScale(if stacked then 1 else 0.48, if stacked then 0.38 else 1)
			return if stacked then Kit.rows.button / 1.7 else Kit.rows.button
		end)

		local _, prioritySlot = fieldRow("Priority")
		chipRow(
			prioritySlot,
			{
				{ text = "None", value = 0 },
				{ text = "Low", value = 1 },
				{ text = "Medium", value = 2 },
				{ text = "High", value = 3 },
			},
			item.priority or 0,
			function(value)
				if editable then
					save(item.id, { priority = value })
				end
			end
		)

		local _, labelSlot = fieldRow("Label")
		local labelValues: { any } = { { text = "None", value = false } }
		for _, name in { "Scripting", "UI", "VFX", "Bug" } do
			table.insert(labelValues, { text = name, value = name, color = (Config.labelColors :: any)[name] })
		end
		chipRow(labelSlot, labelValues, item.label or false, function(value)
			if editable then
				save(item.id, { label = if value == false then Client.null else value })
			end
		end)

		local _, dueSlot = fieldRow(if item.dueAt then (Time.dueText(item.dueAt)) else "Due date")
		chipRow(
			dueSlot,
			{
				{ text = "None", value = false },
				{ text = "Today", value = 0 },
				{ text = "Tomorrow", value = 1 },
				{ text = "Next week", value = 7 },
				{ text = "Pick", value = "pick" },
			},
			if item.dueAt then -1 else false,
			function(value)
				if not editable then
					return
				end
				if value == false then
					save(item.id, { dueAt = Client.null })
				elseif value == "pick" then
					Overlay.prompt({
						title = "Due date",
						body = "Type a date like 2026 12 24, 20261224 or 12/24/2026.",
						placeholder = "YYYY MM DD",
						confirm = "Set date",
						maxLength = 16,
						onConfirm = function(text)
							local date = Time.parseDate(text)
							if date then
								save(item.id, { dueAt = date })
							else
								Actions.toast("error", "I couldn't read that date. Try 2026 12 24 or 20261224.")
							end
						end,
					})
				else
					save(item.id, { dueAt = Time.endOfDayMs(value) })
				end
			end
		)

		local _, sectionSlot = fieldRow("Section")
		local sectionButton
		sectionButton = Controls.button({
			text = item.section or "No section",
			onClick = function()
				if editable then
					Dropdown.open(Menus.section(item.id), sectionButton.root)
				end
			end,
			props = { ZIndex = 52 },
			parent = sectionSlot,
		}, contentMaid)

		local _, assigneeSlot = fieldRow("Assigned to")
		local assignees = Actions.assigneesOf(item)
		local names = {}
		for _, userId in assignees do
			table.insert(names, Store.shortName(userId))
		end
		local assignButton
		assignButton = Controls.button({
			text = if #names == 0 then "Nobody" else table.concat(names, ", "),
			onClick = function()
				if editable and Actions.requireOnline("Task assignments") then
					Dropdown.open(Menus.assign(item.id), assignButton.root)
				end
			end,
			tooltip = if editable then "Pick one or more people. Pick someone again to take them off." else nil,
			props = { ZIndex = 52 },
			parent = assigneeSlot,
		}, contentMaid)

		local _, linkSlot = fieldRow("Studio link")
		if item.link then
			Controls.button({
				text = "Go to " .. Links.describe(item.link),
				kind = "primary",
				onClick = function()
					local _, message = Links.open(item.link)
					Actions.toast("info", message)
				end,
				props = { Size = UDim2.fromScale(0.68, 1), ZIndex = 52 },
				parent = linkSlot,
			}, contentMaid)
			if editable then
				Controls.button({
					text = "Unlink",
					onClick = function()
						save(item.id, { link = Client.null })
					end,
					props = { Position = UDim2.fromScale(0.71, 0), Size = UDim2.fromScale(0.29, 1), ZIndex = 52 },
					parent = linkSlot,
				}, contentMaid)
			end
		else
			Controls.button({
				text = "Link my selection",
				onClick = function()
					if not editable then
						return
					end
					local link = Links.fromSelection()
					if link then
						save(item.id, { link = link })
					else
						Actions.toast("warning", "Select a part, model or script in the Explorer first.")
					end
				end,
				props = { ZIndex = 52 },
				parent = linkSlot,
			}, contentMaid)
		end

		local notesTitle = Controls.sectionTitle("Notes", { ZIndex = 52 })
		stack:add(notesTitle, Kit.rows.section)
		local notesRow = Kit.frame({ ZIndex = 52, ClipsDescendants = false })
		local notes
		notes = GrowingTextBox.new({
			parent = notesRow,
			placeholder = if editable then "Add notes" else "No notes",
			multiline = true,
			fill = true,
			action = if editable then { icon = "check", tooltip = "Save the notes" } else nil,
			onLinesChanged = function()
				stack:lock()
			end,
			maxLength = function()
				return Store.limit("notesMaxLength", Config.fallbackLimits.notesMaxLength)
			end,
			zIndex = 58,
			onFocusLost = function(text, confirmed)
				local trimmed = string.match(text, "^%s*(.-)%s*$") or ""
				if editable and trimmed ~= (editorBase.notes or "") then
					save(
						item.id,
						{ notes = if trimmed == "" then Client.null else trimmed },
						"Notes saved.",
						editorBase
					)
				elseif editable and confirmed then
					Actions.toast("info", "No changes to save.")
				end
			end,
		}, contentMaid)
		notes:setText(item.notes or "")
		notes:setEditable(editable)
		table.insert(view.boxes, notes)
		stack:add(notesRow, function(designWidth: number, width: number?)
			return designWidth / notes:fitHeight(width or designWidth)
		end)

		local commentsTitle = Controls.sectionTitle("Comments", { ZIndex = 52 })
		stack:add(commentsTitle, Kit.rows.section)
		local comments = state.comments
		if comments and comments.itemId == item.id then
			if comments.loading then
				local loading =
					Kit.label({ text = "Loading comments", role = "meta", token = "dim", props = { ZIndex = 52 } })
				stack:add(loading, Kit.rows.field)
			elseif #comments.list == 0 then
				local none = Kit.label({
					text = "No comments yet. Type @ and a username to mention someone.",
					role = "meta",
					token = "dim",
					wrap = true,
					props = { ZIndex = 52 },
				})
				stack:add(none, Kit.rows.field)
			end
			for _, comment in comments.list do
				local card = Kit.surface("card", { ZIndex = 52 }, {})
				Kit.separator({
					Position = UDim2.new(0.03, 0, 1, -1),
					Size = UDim2.new(0.94, 0, 0, 1),
					ZIndex = 53,
					Parent = card,
				})
				local who = Kit.label({
					text = Store.shortName(comment.authorId) .. "  ·  " .. Time.ago(comment.createdAt),
					role = "hint",
					token = "subtext",
					props = { Size = UDim2.fromScale(0.85, 0.3), ZIndex = 53 },
				})
				who.Parent = card
				local text = Kit.label({
					text = comment.body,
					role = "meta",
					wrap = true,
					yAlign = Enum.TextYAlignment.Top,
					props = { Position = UDim2.fromScale(0, 0.3), Size = UDim2.fromScale(1, 0.7), ZIndex = 53 },
				})
				text.Parent = card
				if comment.authorId == state.userId or detail.role == "owner" or detail.role == "admin" then
					local remove = Kit.hitbox({
						Text = "×",
						AnchorPoint = Vector2.new(1, 0),
						Position = UDim2.fromScale(1, 0),
						Size = UDim2.fromScale(0.1, 0.3),
						ZIndex = 54,
						Parent = card,
					})
					remove.FontFace = text.FontFace
					remove.TextSize = text.TextSize + 2
					remove.TextColor3 = Kit.color("dim")
					contentMaid:give(remove.Activated:Connect(function()
						Overlay.confirm({
							title = "Delete this comment?",
							body = "The comment is removed for everyone. This cannot be undone.",
							confirm = "Delete comment",
							danger = true,
							onConfirm = function()
								Actions.deleteComment(item.id, comment.id)
							end,
						})
					end))
				end
				local length = utf8.len(comment.body) or #comment.body
				stack:add(card, function(width)
					local perLine = math.max(10, width / math.max(6, text.TextSize * 0.55))
					local lines = math.ceil(length / perLine)
					return width / (text.TextSize * (lines + 1.6) * 1.3)
				end)
			end
			local canComment = editable or mine
			if canComment then
				local composerRow = Kit.frame({ ZIndex = 52, ClipsDescendants = false })
				local composer = GrowingTextBox.new({
					parent = composerRow,
					placeholder = "Write a comment, Enter sends",
					action = { icon = "forward", tooltip = "Send the comment", shortcut = "Enter" },
					maxLength = function()
						return Store.limit("commentMaxLength", Config.fallbackLimits.commentMaxLength)
					end,
					zIndex = 56,
					onSubmit = function(text)
						Actions.addComment(item.id, text)
					end,
				}, contentMaid)
				contentMaid:give(composer.input.Focused:Connect(function()
					if Client.isLocal() then
						composer.input:ReleaseFocus(false)
						Actions.requireOnline("Comments")
					end
				end))
				stack:add(composerRow, Kit.rows.composer)
				local mentionHint = Kit.label({
					text = "Mention people on this list with @username. They get a notification.",
					role = "hint",
					token = "dim",
					wrap = true,
					props = { ZIndex = 52 },
				})
				Overlay.registerHint(mentionHint)
				stack:add(mentionHint, Kit.rows.hint)
				table.insert(view.boxes, composer)
			end
		end

		if editable then
			local splitRow = Kit.frame({ ZIndex = 52 })
			Controls.button({
				text = "Split task",
				hint = "Turn one long task into a few. They stay in the same section",
				onClick = function()
					view.openSplit(item)
				end,
				props = { Size = UDim2.fromScale(1, 1), ZIndex = 52 },
				parent = splitRow,
			}, contentMaid)
			stack:add(splitRow, Kit.rows.button * 0.7)

			local deleteRow = Kit.frame({ ZIndex = 52 })
			Controls.button({
				text = "Delete task",
				kind = "danger",
				hint = "Moves it to the trash for 30 days",
				onClick = function()
					local run = function()
						Actions.deleteItem(item.id)
					end
					if state.prefs.confirmDelete then
						Overlay.confirm({
							title = "Delete this task?",
							body = '"'
								.. item.text
								.. '" moves to the trash. You or another editor can restore it for 30 days.',
							confirm = "Delete task",
							danger = true,
							onConfirm = run,
						})
					else
						run()
					end
				end,
				props = { Size = UDim2.fromScale(1, 1), ZIndex = 52 },
				parent = deleteRow,
			}, contentMaid)
			stack:add(deleteRow, Kit.rows.button * 0.7)
		end
		stack:lock()
		stack.frame.CanvasPosition = scroll
	end

	function view.splitGuess(text: string): string
		local marked = text
		for _, joiner in { ",%s+and%s+finally%s+", ",%s+and%s+then%s+", ",%s+then%s+", ",%s+also%s+", ";%s*" } do
			marked = string.gsub(marked, joiner, "\n")
		end
		marked = string.gsub(marked, "([%.!%?])%s+", "%1\n")
		local pieces = {}
		for piece in string.gmatch(marked .. "\n", "(.-)\n") do
			local trimmed = string.match(piece, "^%s*(.-)%s*$") or ""
			if trimmed ~= "" then
				table.insert(pieces, (string.gsub(trimmed, "^%l", string.upper)))
			end
		end
		if #pieces >= 2 then
			return table.concat(pieces, "\n")
		end
		return text
	end

	function view.openSplit(item: any)
		local maxParts = Store.limit("splitMaxParts", 10)
		local limit = Store.limit("itemMaxLength", Config.fallbackLimits.itemMaxLength)
		Overlay.prompt({
			title = "Split task",
			body = "Put each task on its own line. The first line stays as this task, the rest go right below it.",
			placeholder = "One task per line",
			initial = view.splitGuess(item.text),
			confirm = "Split",
			multiline = true,
			maxLength = limit * maxParts,
			onConfirm = function(text)
				local parts = {}
				for line in string.gmatch(text .. "\n", "(.-)\r?\n") do
					local trimmed = string.match(line, "^%s*(.-)%s*$") or ""
					if trimmed ~= "" then
						table.insert(parts, trimmed)
					end
				end
				if #parts < 2 then
					Actions.toast("warning", "Put at least two lines in to split the task.")
					return
				end
				if #parts > maxParts then
					Actions.toast("warning", string.format("You can split into up to %d tasks at once.", maxParts))
					return
				end
				for _, part in parts do
					if (utf8.len(part) or #part) > limit then
						Actions.toast("warning", string.format("Each task can be up to %d characters.", limit))
						return
					end
				end
				Actions.splitItem(item.id, parts)
			end,
		})
	end

	local function slide(visible: boolean)
		if visible == open then
			return
		end
		open = visible
		if visible then
			root.Visible = true
			root.Position = UDim2.fromScale(1.9, 0)
		end
		local tween = TweenService:Create(
			root,
			TweenInfo.new(Config.interaction.drawerSeconds, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{
				Position = UDim2.fromScale(if visible then 1 else 1.9, 0),
			}
		)
		tween:Play()
		if not visible then
			tween.Completed:Once(function()
				if not open then
					root.Visible = false
				end
			end)
		end
	end

	function view.render(state: Store.State)
		local item = findItem(state)
		local wide = (root.Parent and (root.Parent :: GuiObject).AbsoluteSize.X or 0) > 720
		root.Size = UDim2.fromScale(if wide then 0.5 else 0.92, 1)
		if not item or state.view ~= "list" then
			shownId = nil
			slide(false)
			return
		end
		topTitle.Text = if item.done then "Task  ·  done" else "Task"
		local commentsKey = if state.comments and state.comments.itemId == item.id
			then (if state.comments.loading then -1 else #state.comments.list)
			else -2
		local version = table.concat({
			tostring(item.version or 0),
			tostring(commentsKey),
			if item.pending then "p" else "",
			if item.waiting
				then table.concat({
					item.text,
					item.notes or "",
					tostring(item.done),
					tostring(item.priority),
					item.label or "",
					tostring(item.dueAt or ""),
					item.section or "",
					table.concat(item.assigneeIds or {}, ","),
				}, "|")
				else "",
		}, "#")
		if shownId ~= item.id or shownVersion ~= version then
			local focused = false
			if shownId == item.id then
				for _, box in view.boxes or {} do
					if box.input:IsFocused() then
						focused = true
					end
				end
			end
			if not focused then
				local sameItem = shownId == item.id
				shownId = item.id
				shownVersion = version
				build(item, sameItem)
			end
		end
		slide(true)
	end

	return view
end

return Drawer
