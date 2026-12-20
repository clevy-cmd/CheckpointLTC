--!strict

local Client = require(script.Parent.Parent.Parent.Api.Client)
local AiBridge = require(script.Parent.Parent.Parent.Studio.AiBridge)
local AiPermissions = require(script.Parent.Parent.Parent.Studio.AiPermissions)
local Config = require(script.Parent.Parent.Parent.Config)
local Controls = require(script.Parent.Parent.Components.Controls)
local GrowingTextBox = require(script.Parent.Parent.Components.GrowingTextBox)
local Kit = require(script.Parent.Parent.Kit)
local Maid = require(script.Parent.Parent.Parent.Core.Maid)
local Measure = require(script.Parent.Parent.Measure)
local Overlay = require(script.Parent.Parent.Components.Overlay)
local Stack = require(script.Parent.Parent.Layout.Stack)
local Store = require(script.Parent.Parent.Parent.State.Store)
local Theme = require(script.Parent.Parent.Theme)
local Typography = require(script.Parent.Parent.Typography)

local AiSetup = {}

function AiSetup.open(personal: boolean)
	local card, maid = Overlay.modalCard(0.72)
	card.Name = "AiSetup"
	local title = Kit.label({
		text = if personal then "Personal AI key" else "Connect your AI",
		role = "title",
		props = { Size = UDim2.fromScale(1, 0.08), ZIndex = 113, Parent = card },
	})
	local progress = Kit.label({
		text = if personal then "1 / 3   Name the connection" else "1 / 3   Sign in",
		role = "hint",
		token = "accent",
		props = { Position = UDim2.fromScale(0, 0.09), Size = UDim2.fromScale(1, 0.05), ZIndex = 113, Parent = card },
	})
	local body =
		Kit.frame({ Position = UDim2.fromScale(0, 0.16), Size = UDim2.fromScale(1, 0.70), ZIndex = 113, Parent = card })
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
	local close = Controls.button({
		text = "Cancel",
		onClick = Overlay.closeModal,
		props = {
			Position = UDim2.fromScale(0, 0.93),
			Size = UDim2.fromScale(1, 0.07),
			ZIndex = 114,
			Parent = card,
		},
	}, maid)
	for _, child in close.root:GetDescendants() do
		if child:IsA("GuiObject") then
			child.ZIndex = 114
		end
	end
	local busy = false
	local code = ""
	local label = ""
	local client = ""
	local available: { string } = {}
	local selected: { [string]: boolean } = {}
	local allLists = false
	local function setAvailable(scopes: { string })
		available = scopes
		selected = {}
		for _, permission in AiPermissions.list do
			selected[permission.key] = permission.default and table.find(scopes, permission.key) ~= nil
		end
	end
	local function granted(): { string }
		local out = {}
		for _, permission in AiPermissions.list do
			if selected[permission.key] and table.find(available, permission.key) then
				table.insert(out, permission.key)
			end
		end
		return out
	end
	if personal then
		local all = {}
		for _, permission in AiPermissions.list do
			table.insert(all, permission.key)
		end
		setAvailable(all)
	end
	local listId = Store.get().listId
	local choose: () -> ()
	local review: () -> ()
	local function reset(step: string)
		local scroll = if progress.Text == step then stack.frame.CanvasPosition else Vector2.zero
		contentMaid:clean()
		stack:clear()
		stack.frame.CanvasPosition = Vector2.zero
		progress.Text = step
		feedback.Text = ""
		return scroll
	end
	local function note(text: string, role: string?, token: string?)
		local labelView = Kit.label({
			text = text,
			role = role or "hint",
			token = token or "subtext",
			wrap = true,
			props = { ZIndex = 114 },
		})
		stack:add(labelView, Measure.paragraph(text, role or "hint"))
	end
	local function raise(root: Instance)
		for _, child in root:GetDescendants() do
			if child:IsA("GuiObject") then
				child.ZIndex = 114
			end
		end
	end
	local function check(options: Controls.CheckOptions)
		local control = Controls.check(options, contentMaid, { ZIndex = 114 })
		raise(control.root)
		stack:add(control.root, function(designWidth: number, width: number?)
			local height = math.max(designWidth / Kit.rows.setting, control.fit(width or designWidth) * 1.02)
			return designWidth / height
		end)
	end
	local function section(text: string)
		local heading = Controls.sectionTitle(text, { ZIndex = 114 })
		stack:add(heading, Kit.rows.section)
	end
	local function button(text: string, run: () -> (), primary: boolean?)
		local control = Controls.button({
			text = text,
			kind = if primary then "primary" else "secondary",
			onClick = function()
				if not busy then
					run()
				end
			end,
			props = { ZIndex = 114 },
		}, contentMaid)
		for _, child in control.root:GetDescendants() do
			if child:IsA("GuiObject") then
				child.ZIndex = 114
			end
		end
		stack:add(control.root, Kit.rows.button)
		return control
	end
	local function request(path: string, fields: any, done: (any) -> ())
		if busy then
			return
		end
		busy = true
		feedback.Text = "Checking with the server..."
		task.spawn(function()
			local ok, result = pcall(Client.ai, "POST", path, fields)
			busy = false
			if not card.Parent then
				return
			end
			if ok and result.ok then
				feedback.Text = ""
				done(result.data)
				AiBridge.refresh()
			else
				feedback.Text = if not ok
					then "Could not connect. Try again."
					elseif
						path == "/authorizations/inspect" and result.error.code == "bad_request"
					then "Enter the sign in code exactly as shown in your browser."
					elseif
						path == "/authorizations/inspect" and result.error.code == "not_found"
					then "This code is unavailable. Start a new sign in in your AI app."
					else result.error.message
			end
		end)
	end
	local function copyField(name: string, text: string)
		local field = Kit.surface("input", { Name = name .. "Field", ZIndex = 114 }, {})
		local input = Kit.create("TextBox", {
			Name = name,
			Text = text,
			TextEditable = false,
			ClearTextOnFocus = false,
			TextScaled = false,
			TextWrapped = true,
			BackgroundTransparency = 1,
			Size = UDim2.fromScale(1, 1),
			ZIndex = 115,
			Parent = field,
		}, { Kit.padding(0.05) })
		Typography.apply(input, "body")
		Theme.bind(input, "TextColor3", "text")
		stack:add(field, function(designWidth: number, width: number?)
			local height = math.max(
				designWidth / (Kit.rows.field / 1.8),
				Measure.height(text, "body", (width or designWidth) * 0.9) + Typography.lineHeight("body") * 0.6
			)
			return designWidth / height
		end)
	end
	local function serverAddress()
		note("MCP server URL", "body", "text")
		copyField("McpServerUrl", Config.apiBaseUrl .. "/mcp")
		note("Select and copy this address into your AI app's MCP server URL field.")
	end
	local function finish(result: any)
		reset(if personal then "3 / 3   Ready to connect" else "3 / 3   Connected")
		title.Text = if personal then "Your AI key is ready" else "Connection approved"
		close.setText("Done")
		if personal then
			note(
				"Add this server to your AI app using Streamable HTTP. The key is shown once. Keep it out of chat and screenshots."
			)
		end
		serverAddress()
		if personal then
			note("For a Bearer token field", "body", "text")
			copyField("PersonalAiKey", result.key)
			note("If your app has a Bearer token field, copy the key above into it without adding anything.")
			note("For header fields", "body", "text")
			note("Header name", "body", "text")
			copyField("AuthorizationHeaderName", "Authorization")
			note("Authorization header value", "body", "text")
			copyField("AuthorizationHeaderValue", "Bearer " .. result.key)
			note(
				"Copy the header name and the complete value above into your app's Headers fields. The value already includes Bearer and the space. Do not add anything."
			)
			note(
				"Use either the Bearer token field or Headers, not both. Bearer token env var means an environment variable name, not your key. Leave that field empty when using Headers."
			)
			note(
				"Save the connection in your AI app. Your chosen permissions already apply. Do not use Approve AI sign in for this key or create another connection."
			)
		end
		note("Stays connected until you revoke it. You can pause or revoke access in AI connections.")
		note(
			if personal
				then "1. Save the key in your AI app and connect."
				else "1. Return to the browser and choose Continue after approving in Studio."
		)
		note("2. Return to your AI app and finish connecting. Ask it to read your test list.")
		note("3. For Studio actions, pair this connection from AI connections after closing this frame.")
		note("4. Keep your AI app's confirmation prompts enabled. Action confirmation stays in chat.")
		stack:lock()
	end
	function review()
		if not allLists and not listId then
			feedback.Text = "Open a list first, or choose all your lists."
			return
		end
		reset("2 / 3   Review access")
		note(client ~= "" and client or label, "body")
		local allowed, blocked, warnings = {}, {}, {}
		for _, permission in AiPermissions.list do
			if selected[permission.key] and table.find(available, permission.key) then
				table.insert(allowed, permission.title)
				if permission.warning then
					table.insert(warnings, permission.title .. ": " .. permission.warning)
				end
			else
				table.insert(blocked, permission.title)
			end
		end
		section("Allowed")
		note(table.concat(allowed, "\n"), "body", "text")
		for _, warning in warnings do
			note(warning, "hint", "warning")
		end
		if #blocked > 0 then
			section("Not allowed")
			note(table.concat(blocked, "\n"))
		end
		section("Lists")
		note(
			if allLists
				then "All lists you can access, including future lists."
				else "Only the list that was open when you started this connection.",
			"body",
			"text"
		)
		note("No automatic expiry. Enabled permissions authorize their actions. The AI receives the content it reads.")
		button("Allow connection", function()
			local grant = {
				label = string.sub(label, 1, 40),
				scopes = granted(),
				listIds = if allLists then Client.null else { listId },
			}
			request(
				if personal then "/connections" else "/authorizations/approve",
				if personal then grant else { code = code, grant = grant },
				finish
			)
		end, true)
		button("Back", choose)
		stack:lock()
	end
	function choose()
		local scroll = reset("2 / 3   Choose access")
		note(client ~= "" and client or label, "body")
		local requested = 0
		for _, permission in AiPermissions.list do
			if table.find(available, permission.key) then
				requested += 1
			end
		end
		note(
			if personal
				then "Tick what this key can do. You can change it any time in AI connections."
				elseif
					requested < #AiPermissions.list
				then `Your AI app asked for {requested} of {#AiPermissions.list} permissions. Tick what this connection can do. You can change it any time in AI connections.`
				else "Tick what this connection can do. You can change it any time in AI connections."
		)
		for _, group in AiPermissions.groups do
			section(group.title)
			note(group.hint, "hint", "dim")
			for _, key in group.keys do
				local permission = AiPermissions.get(key) :: AiPermissions.Permission
				local isRequested = table.find(available, permission.key) ~= nil
				check({
					text = permission.title,
					hint = permission.description,
					warning = if isRequested
						then permission.warning
						else "Your AI app did not ask for this. Connect again from the app to add it.",
					checked = isRequested and selected[permission.key] == true,
					enabled = isRequested,
					locked = permission.locked,
					onChange = function(value)
						selected[permission.key] = value
					end,
				})
			end
		end
		section("Lists")
		check({
			text = "Only the open list",
			hint = if listId then "The list open right now." else "Open a list first to use this.",
			checked = not allLists,
			enabled = listId ~= nil,
			onChange = function()
				allLists = false
				choose()
			end,
		})
		check({
			text = "All my lists",
			hint = "Every list you can access, including future lists.",
			checked = allLists,
			onChange = function()
				allLists = true
				choose()
			end,
		})
		button("Review access", review, true)
		stack:lock()
		stack.frame.CanvasPosition = scroll
	end
	serverAddress()
	note(
		if personal
			then "Use this when your AI app accepts a Bearer token or Authorization header. Name the connection, choose its access, then copy the server URL and the matching credential value into your app. No browser sign in is needed."
			else "Use this only if you chose OAuth or browser sign in in your AI app. Enter the code shown on the CheckpointLTC browser page. Personal key connections do not need this step."
	)
	local slot = Kit.frame({ ZIndex = 114 })
	local field = GrowingTextBox.new({
		parent = slot,
		placeholder = if personal then "Connection name" else "Sign in request code",
		maxLength = function()
			return if personal then 40 else 64
		end,
		zIndex = 114,
	}, contentMaid)
	stack:add(slot, Kit.rows.field / 1.6)
	button(if personal then "Choose access" else "Review request", function()
		local value = string.match(field.input.Text, "^%s*(.-)%s*$") or ""
		if value == "" then
			feedback.Text = if personal then "Enter a connection name." else "Enter the sign in code from your browser."
			return
		end
		if personal then
			label = value
			choose()
		else
			code = string.lower(value)
			request("/authorizations/inspect", { code = code }, function(result)
				label = result.clientName or result.clientLabel
				client = if label == result.clientLabel then label else label .. "\n" .. result.clientLabel
				setAvailable(result.scopes)
				choose()
			end)
		end
	end, true)
	maid:give(stack.frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		stack:lock()
	end))
	stack:lock()
end

return AiSetup
