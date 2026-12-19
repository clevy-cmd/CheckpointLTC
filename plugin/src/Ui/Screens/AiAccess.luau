--!strict

local Client = require(script.Parent.Parent.Parent.Api.Client)
local AiBridge = require(script.Parent.Parent.Parent.Studio.AiBridge)
local AiPermissions = require(script.Parent.Parent.Parent.Studio.AiPermissions)
local Controls = require(script.Parent.Parent.Components.Controls)
local Kit = require(script.Parent.Parent.Kit)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Measure = require(script.Parent.Parent.Measure)
local Overlay = require(script.Parent.Parent.Components.Overlay)
local Stack = require(script.Parent.Parent.Layout.Stack)
local Store = require(script.Parent.Parent.Parent.State.Store)
local Theme = require(script.Parent.Parent.Theme)

local AiAccess = {}

local function copy(list: { string }?): { string }
	return table.clone(list or {})
end

function AiAccess.open(connection: any)
	local card, maid = Overlay.modalCard(0.8)
	card.Name = "AiAccess"
	Kit.label({
		text = connection.label,
		role = "title",
		props = { Size = UDim2.fromScale(1, 0.08), ZIndex = 113, Parent = card },
	})
	Kit.label({
		text = "Changes save on their own",
		role = "hint",
		token = "accent",
		props = { Position = UDim2.fromScale(0, 0.09), Size = UDim2.fromScale(1, 0.05), ZIndex = 113, Parent = card },
	})
	local body =
		Kit.frame({ Position = UDim2.fromScale(0, 0.15), Size = UDim2.fromScale(1, 0.71), ZIndex = 113, Parent = card })
	local stack = Stack.new(body, maid, { ZIndex = 113 })
	local contentMaid = Maid.new()
	maid:give(contentMaid)
	local feedback = Kit.label({
		text = "",
		role = "hint",
		token = "warning",
		wrap = true,
		props = { Position = UDim2.fromScale(0, 0.86), Size = UDim2.fromScale(1, 0.06), ZIndex = 113, Parent = card },
	})
	local done = Controls.button({
		text = "Done",
		onClick = Overlay.closeModal,
		props = { Position = UDim2.fromScale(0, 0.93), Size = UDim2.fromScale(1, 0.07), ZIndex = 114, Parent = card },
	}, maid)
	for _, child in done.root:GetDescendants() do
		if child:IsA("GuiObject") then
			child.ZIndex = 114
		end
	end

	local scopes = copy(connection.scopes)
	local available = copy(connection.availableScopes or connection.scopes)
	local listIds: { string }? = if connection.listIds then copy(connection.listIds) else nil
	local paused = connection.paused == true
	local render: () -> ()

	local function raise(root: Instance)
		for _, child in root:GetDescendants() do
			if child:IsA("GuiObject") then
				child.ZIndex = 114
			end
		end
	end
	local function note(text: string, token: string?)
		local label = Kit.label({
			text = text,
			role = "hint",
			token = token or "subtext",
			wrap = true,
			props = { ZIndex = 114 },
		})
		label.RichText = false
		stack:add(label, Measure.paragraph(text, "hint"))
	end
	local function section(text: string)
		stack:add(Controls.sectionTitle(text, { ZIndex = 114 }), Kit.rows.section)
	end
	local function switch(options: Controls.CheckOptions)
		local control = Controls.switch(options, contentMaid, { ZIndex = 114 })
		raise(control.root)
		stack:add(control.root, function(designWidth: number, width: number?)
			local height = math.max(designWidth / Kit.rows.setting, control.fit(width or designWidth) * 1.02)
			return designWidth / height
		end)
	end
	local function button(text: string, kind: string, run: () -> ())
		local control =
			Controls.button({ text = text, kind = kind, onClick = run, props = { ZIndex = 114 } }, contentMaid)
		raise(control.root)
		stack:add(control.root, Kit.rows.button)
	end

	local confirmed = { scopes = copy(scopes), listIds = listIds and copy(listIds), paused = paused }
	local dirty: { [string]: boolean } = {}
	local serial, busy, due = 0, false, false

	local function status(text: string, token: string?)
		if card.Parent then
			feedback.Text = text
			Theme.bind(feedback, "TextColor3", token or "subtext")
		end
	end

	local function flush()
		if busy then
			due = next(dirty) ~= nil
			return
		end
		if next(dirty) == nil then
			return
		end
		local fields = {}
		for key in dirty do
			if key == "scopes" then
				fields.scopes = copy(scopes)
			elseif key == "listIds" then
				fields.listIds = if listIds then copy(listIds) else Client.null
			else
				fields.paused = paused
			end
		end
		table.clear(dirty)
		busy, due = true, false
		status("Saving...")
		task.spawn(function()
			local ok, result = pcall(Client.ai, "PATCH", "/connections/" .. connection.connectionId, fields)
			busy = false
			if ok and result.ok then
				confirmed.scopes = fields.scopes or confirmed.scopes
				if fields.listIds ~= nil then
					confirmed.listIds = if fields.listIds == Client.null then nil else fields.listIds
				end
				if fields.paused ~= nil then
					confirmed.paused = fields.paused
				end
				AiBridge.refresh()
				if due then
					flush()
				elseif next(dirty) == nil then
					status("Saved")
				end
				return
			end
			if fields.scopes and not dirty.scopes then
				scopes = copy(confirmed.scopes)
			end
			if fields.listIds ~= nil and not dirty.listIds then
				listIds = confirmed.listIds and copy(confirmed.listIds)
			end
			if fields.paused ~= nil and not dirty.paused then
				paused = confirmed.paused
			end
			if card.Parent then
				render()
			end
			status(
				if ok then result.error.message else "Could not save. Check your connection and try again.",
				"warning"
			)
			if due then
				flush()
			end
		end)
	end

	local function queue(key: string)
		dirty[key] = true
		serial += 1
		local mine = serial
		status("Saving...")
		task.delay(0.8, function()
			if serial == mine then
				flush()
			end
		end)
	end
	maid:give(flush)

	local function setScope(key: string, value: boolean)
		local index = table.find(scopes, key)
		if value and not index then
			table.insert(scopes, key)
		elseif not value and index then
			table.remove(scopes, index)
		end
		queue("scopes")
		render()
	end

	local function setLists(next: { string }?)
		listIds = next
		queue("listIds")
		render()
	end

	local function knownLists(): { { id: string, title: string } }
		local home = Store.get().home
		local out, seen = {}, {}
		for _, group in { home and home.mine or {}, home and home.opened or {}, home and home.assigned or {} } do
			for _, list in group do
				if not seen[list.id] and not list.archived then
					seen[list.id] = true
					table.insert(out, { id = list.id, title = list.title })
				end
			end
		end
		return out
	end

	function render()
		local scroll = stack.frame.CanvasPosition
		contentMaid:clean()
		stack:clear()
		local on = 0
		for _, permission in AiPermissions.list do
			if table.find(scopes, permission.key) then
				on += 1
			end
		end
		note(
			`{if connection.personal then "Personal key" else "Signed in app"}. {on} of {#AiPermissions.list} permissions on. Turn things on or off any time and the AI picks it up on its next request.`
		)
		if paused then
			note("This connection is paused. Nothing runs until you resume it.", "warning")
		end
		for _, group in AiPermissions.groups do
			section(group.title)
			note(group.hint, "dim")
			for _, key in group.keys do
				local permission = AiPermissions.get(key)
				if not permission then
					continue
				end
				local requested = table.find(available, key) ~= nil
				switch({
					text = permission.title,
					hint = permission.description,
					warning = if requested
						then permission.warning
						else "Your AI app did not ask for this. Connect again from the app to add it.",
					checked = requested and table.find(scopes, key) ~= nil,
					enabled = requested,
					locked = permission.locked,
					onChange = function(value)
						setScope(key, value)
					end,
				})
			end
		end
		section("Lists")
		note("Which lists this connection can see.", "dim")
		local lists = knownLists()
		switch({
			text = "All my lists",
			hint = "Every list you can open, including new ones.",
			checked = listIds == nil,
			onChange = function(value)
				if value then
					setLists(nil)
					return
				end
				local first = Store.get().listId or (lists[1] and lists[1].id)
				if not first then
					status("Open a list first, then choose it here.", "warning")
					render()
					return
				end
				setLists({ first })
			end,
		})
		if listIds then
			local current = listIds
			local shown = 0
			for _, list in lists do
				local picked = table.find(current, list.id) ~= nil
				if picked then
					shown += 1
				end
				switch({
					text = list.title,
					checked = picked,
					onChange = function(value)
						local next = copy(current)
						local index = table.find(next, list.id)
						if value and not index then
							table.insert(next, list.id)
						elseif not value and index then
							table.remove(next, index)
						end
						if #next == 0 then
							status("Keep at least one list, or turn on All my lists.", "warning")
							render()
							return
						end
						setLists(next)
					end,
				})
			end
			if #current > shown then
				note(`Plus {#current - shown} other lists you have not opened in this session.`, "dim")
			end
		end
		section("Connection")
		button(if paused then "Resume connection" else "Pause connection", "secondary", function()
			paused = not paused
			queue("paused")
			render()
		end)
		button("Revoke connection", "danger", function()
			Overlay.confirm({
				title = "Revoke connection?",
				body = "The AI loses access right away and pending Studio commands stop. Changes it already made stay.",
				confirm = "Revoke",
				danger = true,
				onConfirm = function()
					AiBridge.request("DELETE", "/connections/" .. connection.connectionId)
				end,
			})
		end)
		stack:lock()
		stack.frame.CanvasPosition = scroll
	end

	maid:give(stack.frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		stack:lock()
	end))
	render()
end

return AiAccess
