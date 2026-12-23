--!strict

local Actions = require(script.Parent.Parent.Parent.State.Actions)
local Config = require(script.Parent.Parent.Parent.Config)
local Controls = require(script.Parent.Parent.Components.Controls)
local Dropdown = require(script.Parent.Parent.Components.Dropdown)
local Kit = require(script.Parent.Parent.Kit)
local Overlay = require(script.Parent.Parent.Components.Overlay)
local Theme = require(script.Parent.Parent.Theme)

local Consolidation = {}

function Consolidation.new(ctx: any): any
	local root = Kit.frame({ Name = "Consolidation" })
	local column =
		Kit.frame({ Position = UDim2.fromScale(0.06, 0.12), Size = UDim2.fromScale(0.88, 0.76), Parent = root })
	Kit.label({
		text = "Bring your work together",
		role = "title",
		props = { Size = UDim2.fromScale(1, 0.12), Parent = column },
	})
	local message = Kit.label({
		text = "",
		role = "body",
		token = "subtext",
		wrap = true,
		props = { Position = UDim2.fromScale(0, 0.15), Size = UDim2.fromScale(1, 0.19), Parent = column },
	})
	local details = Kit.frame({
		Position = UDim2.fromScale(0, 0.29),
		Size = UDim2.fromScale(1, 0.3),
		Visible = false,
		Parent = column,
	})
	local localValue = Kit.label({
		text = "",
		role = "body",
		wrap = true,
		props = { Size = UDim2.fromScale(1, 0.44), Parent = details },
	})
	Controls.divider({ Position = UDim2.fromScale(0, 0.49), Size = UDim2.fromScale(1, 0.004), Parent = details })
	local onlineValue = Kit.label({
		text = "",
		role = "body",
		wrap = true,
		props = { Position = UDim2.fromScale(0, 0.56), Size = UDim2.fromScale(1, 0.44), Parent = details },
	})
	local sectionRule =
		Controls.divider({ Position = UDim2.fromScale(0, 0.355), Size = UDim2.fromScale(1, 0.003), Parent = column })
	local actionRule =
		Controls.divider({ Position = UDim2.fromScale(0, 0.665), Size = UDim2.fromScale(1, 0.003), Parent = column })
	local track = Kit.surface("card", {
		Name = "ConsolidationProgress",
		Position = UDim2.fromScale(0, 0.39),
		Size = UDim2.fromScale(1, 0.085),
		Parent = column,
	}, { Kit.create("UICorner", { CornerRadius = UDim.new(0.5, 0) }) })
	local fill = Kit.frame({
		Name = "Fill",
		Size = UDim2.fromScale(0, 1),
		BackgroundTransparency = 0,
		BackgroundColor3 = Color3.new(1, 1, 1),
		Parent = track,
	}, { Kit.create("UICorner", { CornerRadius = UDim.new(0.5, 0) }) })
	local gradient = Kit.create("UIGradient", { Parent = fill })
	local percentage = Kit.label({
		text = "0%",
		role = "label",
		align = Enum.TextXAlignment.Center,
		noPeek = true,
		props = {
			Position = UDim2.fromScale(0.35, 0.08),
			Size = UDim2.fromScale(0.3, 0.84),
			ZIndex = 3,
			TextStrokeTransparency = 0.35,
			TextStrokeColor3 = Color3.fromRGB(15, 18, 24),
			Parent = track,
		},
	})
	local summary = Kit.label({
		text = "",
		role = "hint",
		token = "dim",
		wrap = true,
		props = { Position = UDim2.fromScale(0, 0.51), Size = UDim2.fromScale(1, 0.13), Parent = column },
	})
	local current: any = nil
	local fieldLabels = {
		text = "task wording",
		title = "list name",
		done = "completion status",
		priority = "priority",
		dueAt = "due date",
		label = "label",
		section = "section",
		notes = "notes",
		assigneeIds = "assignments",
		link = "Studio link",
		position = "task order",
		archived = "archive status",
		placeId = "linked place",
	}
	local labels = {
		["local"] = "Keep local",
		online = "Keep online",
		keep_both = "Keep both tasks",
		keep_local = "Keep on this computer",
		create_new = "Create a separate online list",
		delete_online = "Delete online",
		restore_local = "Restore on this computer",
		restore_online = "Restore online",
		keep_deleted = "Keep deleted",
		restore_as_new = "Restore as a separate task",
		keep_separate = "Keep separate lists",
		merge_local = "Combine local lists",
		combine = "Combine these tasks",
		unarchive = "Unarchive and consolidate",
	}
	local operationLabels = {
		createList = "Create list",
		updateList = "Update list",
		deleteList = "Move list to online trash",
		addItem = "Add task",
		updateItem = "Update task",
		deleteItem = "Move task to online trash",
		joinLocalList = "Combine local lists",
		restoreList = "Restore online list",
		restoreItem = "Restore online task",
		forkList = "Create a separate list",
		forkItem = "Create a separate task",
	}
	local showValue: any
	local preview = Controls.button({
		text = "See planned changes",
		kind = "ghost",
		parent = column,
		props = { Position = UDim2.fromScale(0, 0.59), Size = UDim2.fromScale(1, 0.06) },
		onClick = function()
			if not current or not current.plan then
				return
			end
			local entries = {}
			for _, change in current.plan.localChanges do
				table.insert(entries, operationLabels[change.kind] or "Update a saved local copy")
			end
			for _, change in current.plan.operations do
				local fields = {}
				for field, value in change.fields or {} do
					if fieldLabels[field] then
						table.insert(
							fields,
							(fieldLabels[field] or field)
								.. ": "
								.. showValue(
									{ value = if value == "@@checkpointltc.null@@" then nil else value },
									field
								)
						)
					end
				end
				table.sort(fields)
				table.insert(
					entries,
					(operationLabels[change.kind] or "Update")
						.. ": "
						.. tostring(change.title or "List")
						.. (if change.taskText then "\n" .. change.taskText else "")
						.. (if #fields > 0 then "\n" .. table.concat(fields, "\n") else "")
				)
			end
			local function showPage(page: number)
				local lines = {}
				local first, last = (page - 1) * 15 + 1, math.min(#entries, page * 15)
				for index = first, last do
					table.insert(lines, tostring(index) .. ". " .. entries[index])
				end
				local contents = if #lines > 0
					then table.concat(lines, "\n\n")
					else "No writes are planned. Matched work will be confirmed against your account."
				Overlay.prompt({
					title = "Planned changes",
					body = if #entries > 0
						then tostring(first) .. " to " .. tostring(last) .. " of " .. tostring(#entries)
						else "Your saved copies stay available.",
					placeholder = "",
					initial = contents,
					readOnly = true,
					review = last < #entries,
					multiline = true,
					maxLength = #contents,
					confirm = if last < #entries then "Next" else "Done",
					onConfirm = function()
						if last < #entries then
							showPage(page + 1)
						end
					end,
				})
			end
			showPage(1)
		end,
	}, ctx.maid)
	showValue = function(value: any, field: string?): string
		if field and type(value) == "table" then
			value = value.value
		end
		if value == nil then
			return "Not set"
		end
		if field == "dueAt" and type(value) == "number" then
			return DateTime.fromUnixTimestampMillis(value):FormatLocalTime("MMM D, YYYY HH:mm", "en-us")
		end
		if field == "priority" and type(value) == "number" then
			return Config.priorityNames[value] or tostring(value)
		end
		if type(value) == "boolean" then
			return if value then "Yes" else "No"
		end
		if type(value) == "string" then
			return value
		end
		if type(value) == "table" then
			if value.path then
				return value.path .. (if value.line then ":" .. tostring(value.line) else "")
			end
			if value.text then
				return value.text .. (if value.notes then "\nNotes: " .. value.notes else "")
			end
			if value.title then
				return value.title .. (if value.itemCount then "\n" .. value.itemCount .. " tasks" else "")
			end
			if value.role then
				return "Current access: " .. value.role
			end
			local lines = {}
			for _, entry in value do
				if type(entry) == "table" then
					table.insert(lines, showValue(entry))
				elseif type(entry) == "number" then
					table.insert(lines, tostring(entry))
				end
			end
			return if #lines > 0 then table.concat(lines, "\n") else "Not available"
		end
		return tostring(value)
	end
	local primary = Controls.button({
		text = "Review",
		kind = "primary",
		parent = column,
		props = { Position = UDim2.fromScale(0, 0.7), Size = UDim2.fromScale(1, 0.12) },
		onClick = function()
			if not current then
				return
			end
			if current.issue then
				local issue = current.issue
				local choices = {}
				for _, choice in issue.choices do
					local label = labels[choice]
					if issue.kind == "local_field" then
						label = if choice == "local" then "Keep second local copy" else "Keep first local copy"
					end
					if not label then
						for _, candidate in if type(issue.online) == "table" then issue.online else {} do
							if type(candidate) == "table" and candidate.id == choice then
								label = candidate.title or candidate.text
							end
						end
					end
					table.insert(choices, {
						text = label or "Use this match",
						danger = choice == "delete_online",
						run = function()
							Actions.chooseConsolidation(choice, issue)
						end,
					})
				end
				table.insert(choices, 1, {
					text = "See the difference",
					run = function()
						local field = (issue.kind == "field" or issue.kind == "local_field") and issue.localValue.field
							or nil
						local localPair = issue.kind == "local_field"
							or issue.kind == "local_task_match"
							or issue.kind == "local_list_similarity"
						local function describe(value: any, side: string): string
							local text = showValue(value, field)
							if issue.kind == "task_delete" or issue.kind == "list_delete" then
								return text
									.. "\nStatus: "
									.. (
										if side == "local"
											then "In local trash"
											elseif side == "online" then "Available online"
											else "Available at last sync"
									)
							elseif
								(issue.kind == "task_unavailable" or issue.kind == "list_unavailable")
								and side == "online"
							then
								return "Missing or inaccessible to this account"
							end
							return text
						end
						local text = (if localPair then "SECOND LOCAL COPY\n" else "LOCAL\n")
							.. describe(issue.localValue, "local")
							.. (if localPair then "\n\nFIRST LOCAL COPY\n" else "\n\nONLINE\n")
							.. describe(issue.online, "online")
							.. (if issue.base then "\n\nLAST SYNCED\n" .. describe(issue.base, "base") else "")
						Overlay.prompt({
							title = "Review this difference",
							body = field and ("Choose the " .. (fieldLabels[field] or field) .. " to keep.")
								or "Compare the saved versions before choosing.",
							placeholder = "",
							initial = text,
							readOnly = true,
							multiline = true,
							maxLength = #text,
							confirm = "Done",
						})
					end,
				})
				table.insert(choices, 2, { text = "", divider = true })
				Dropdown.open(choices)
			elseif current.stage == "paused" then
				Actions.retryConnection()
				Actions.reviewConsolidation()
			elseif current.stage == "complete" then
				if current.lastListId then
					Actions.openList(current.lastListId)
				else
					Actions.showView("empty")
				end
			else
				Actions.applyConsolidation()
			end
		end,
	}, ctx.maid)
	local secondary = Controls.button({
		text = "Pause for now",
		kind = "ghost",
		parent = column,
		props = { Position = UDim2.fromScale(0, 0.85), Size = UDim2.fromScale(1, 0.1) },
		onClick = function()
			Actions.pauseConsolidation()
			Actions.showView("empty")
		end,
	}, ctx.maid)
	return {
		root = root,
		render = function(state: any)
			current = state.consolidation
			if not current then
				return
			end
			local percent = math.clamp(current.percent or 0, 0, 100)
			message.Text, percentage.Text = current.message, tostring(percent) .. "%"
			local issue = current.issue
			if issue and issue.kind == "online_capacity" then
				message.Text = issue.localValue.title .. "\n" .. issue.localValue.reason
			end
			local comparingFields = issue and (issue.kind == "field" or issue.kind == "local_field")
			local comparingDeletion = issue and (issue.kind == "task_delete" or issue.kind == "list_delete")
			local comparingUnavailable = issue
				and (issue.kind == "task_unavailable" or issue.kind == "list_unavailable")
			local comparing = comparingFields or comparingDeletion or comparingUnavailable
			message.Size = UDim2.fromScale(1, if comparing then 0.12 else 0.19)
			details.Visible = comparing == true
			track.Position = UDim2.fromScale(0, if comparing then 0.65 else 0.39)
			track.Size = UDim2.fromScale(1, if comparing then 0.06 else 0.085)
			sectionRule.Position = UDim2.fromScale(0, if comparing then 0.62 else 0.355)
			actionRule.Position = UDim2.fromScale(0, if comparing then 0.8 else 0.665)
			summary.Position = UDim2.fromScale(0, if comparing then 0.73 else 0.51)
			summary.Size = UDim2.fromScale(1, 0.06)
			preview.root.Visible = not comparing and not current.busy and current.stage == "review"
			primary.root.Position = UDim2.fromScale(0, if comparing then 0.82 else 0.7)
			primary.root.Size = UDim2.fromScale(1, if comparing then 0.1 else 0.12)
			secondary.root.Position = UDim2.fromScale(0, if comparing then 0.94 else 0.85)
			secondary.root.Size = UDim2.fromScale(1, if comparing then 0.06 else 0.1)
			if comparingFields then
				local field = issue.localValue.field
				message.Text = tostring(issue.localValue.title or "This task")
					.. "\nChoose which "
					.. (fieldLabels[field] or field)
					.. " to keep."
				localValue.Text = (if issue.kind == "local_field" then "Second local copy: " else "Local: ")
					.. showValue(issue.localValue, field)
				onlineValue.Text = (if issue.kind == "local_field" then "First local copy: " else "Online: ")
					.. showValue(issue.online, field)
			elseif comparingDeletion or comparingUnavailable then
				local subject = tostring(issue.localValue.text or issue.localValue.title or "This saved work")
				message.Text = subject
					.. "\n"
					.. (
						if comparingDeletion
							then "Choose whether to delete online or restore locally."
							else "Choose how to preserve this work."
					)
				localValue.Text = if comparingDeletion then "Local: In trash" else "Local: Saved on this computer"
				onlineValue.Text = if comparingDeletion then "Online: Available" else "Online: Missing or inaccessible"
			elseif issue then
				local prompts = {
					task_match = "Review possible matching online tasks.",
					list_match = "Review possible matching online lists.",
					local_task_match = "Review these similar or duplicate local tasks.",
					local_list_similarity = "Review these similar local list names.",
					list_access = "Online access changed. Choose how to preserve this local copy.",
					list_archived = "The online list is archived. Review reopening it before consolidating.",
				}
				if prompts[issue.kind] then
					message.Text = tostring(issue.localValue.text or issue.localValue.title or "This saved work")
						.. "\n"
						.. prompts[issue.kind]
				end
			end
			fill.Size = UDim2.fromScale(percent / 100, 1)
			local accent, success = Theme.get("accent"), Theme.get("success")
			gradient.Color = ColorSequence.new(accent:Lerp(success, percent / 400), accent:Lerp(success, percent / 100))
			local plan = current.plan
			summary.Text = if plan
				then tostring(#plan.operations)
					.. (if #plan.operations == 1 then " change · " else " changes · ")
					.. tostring(#plan.conflicts)
					.. (if #plan.conflicts == 1 then " difference to review" else " differences to review")
				else "Local copies stay saved throughout consolidation."
			primary.setText(
				if current.issue
					then "Review difference"
					elseif current.stage == "paused" then "Refresh comparison"
					elseif current.stage == "complete" then "Done"
					else "Consolidate"
			)
			primary.root.Visible = not current.busy
			secondary.root.Visible = current.stage ~= "complete"
		end,
	}
end

return Consolidation
