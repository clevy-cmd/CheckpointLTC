--!strict

local Actions = require(script.Parent.Parent.Parent.State.Actions)
local AiBridge = require(script.Parent.Parent.Parent.Studio.AiBridge)
local AiPermissions = require(script.Parent.Parent.Parent.Studio.AiPermissions)
local Config = require(script.Parent.Parent.Parent.Config)
local Controls = require(script.Parent.Parent.Components.Controls)
local AiAccess = require(script.Parent.AiAccess)
local AiSetup = require(script.Parent.AiSetup)
local Kit = require(script.Parent.Parent.Kit)
local Measure = require(script.Parent.Parent.Measure)
local Overlay = require(script.Parent.Parent.Components.Overlay)
local Store = require(script.Parent.Parent.Parent.State.Store)
local Time = require(script.Parent.Parent.Parent.Core.Time)

local AiConnections = {}

local function words(name: string): string
	local spaced = string.lower((string.gsub(name, "(%u)", " %1")))
	return string.upper(string.sub(spaced, 1, 1)) .. string.sub(spaced, 2)
end

local function review(title: string, text: string, confirm: string, run: () -> ())
	Overlay.prompt({
		title = title,
		placeholder = "",
		initial = text,
		maxLength = math.max(100, #text),
		readOnly = true,
		review = true,
		multiline = true,
		confirm = confirm,
		onConfirm = run,
	})
end

function AiConnections.showText(title: string, text: string)
	Overlay.prompt({
		title = title,
		placeholder = "",
		initial = text,
		maxLength = math.max(100, #text),
		readOnly = true,
		multiline = true,
		confirm = "Close",
	})
end

function AiConnections.build(add: (GuiObject, any) -> (), maid: any)
	local state = Store.get()
	local data = state.ai
	local function note(text: string)
		local label = Kit.label({ text = text, role = "hint", token = "subtext", wrap = true })
		label.RichText = false
		add(label, Measure.paragraph(text, "hint"))
	end
	local function button(text: string, run: () -> (), kind: string?)
		local control = Controls.button({ text = text, kind = kind or "secondary", onClick = run }, maid)
		add(control.root, Kit.rows.button)
		return control
	end
	local function heading(text: string)
		add(Controls.sectionTitle(text), Kit.rows.section)
	end
	local function meter(title: string, used: number, maximum: number, detail: string?)
		local root = Kit.frame({ Name = "AiUsage" })
		Kit.label({ text = title, role = "hint", props = { Size = UDim2.fromScale(1, 0.27), Parent = root } })
		Kit.label({
			text = tostring(used) .. " / " .. tostring(maximum),
			role = "label",
			props = { Position = UDim2.fromScale(0, 0.30), Size = UDim2.fromScale(1, 0.26), Parent = root },
		})
		local track = Kit.surface(
			"line",
			{ Position = UDim2.fromScale(0.02, 0.63), Size = UDim2.fromScale(0.96, 0.06), Parent = root },
			{}
		)
		local fraction = if maximum > 0 then math.clamp(used / maximum, 0, 1) else 0
		Kit.surface(
			if fraction >= 1 then "danger" elseif fraction >= 0.8 then "warning" else "accent",
			{ Size = UDim2.fromScale(fraction, 1), Parent = track },
			{}
		)
		Kit.label({
			text = tostring(math.max(0, maximum - used)) .. " remaining" .. (if detail and detail ~= ""
				then ". " .. detail
				else ""),
			wrap = true,
			role = "hint",
			token = "dim",
			props = { Position = UDim2.fromScale(0, 0.73), Size = UDim2.fromScale(1, 0.27), Parent = root },
		})
		add(root, Kit.rows.field / 2.6)
	end
	local function duration(seconds: number): string
		if seconds >= 3600 then
			return tostring(math.ceil(seconds / 3600)) .. "h"
		end
		if seconds >= 60 then
			return tostring(math.ceil(seconds / 60)) .. "m"
		end
		return tostring(seconds) .. "s"
	end
	local function usage(entries: { any })
		for _, entry in entries do
			local seconds = math.max(0, math.ceil((entry.resetsAt - Time.nowMs()) / 1000))
			meter(
				entry.label,
				entry.used,
				entry.limit,
				if entry.used == 0 then "Ready to use" else "Next allowance in " .. duration(seconds)
			)
		end
	end
	local function step(text: string)
		local label = Kit.label({ text = text, role = "label", token = "text", wrap = true })
		label.RichText = false
		add(label, Measure.paragraph(text, "label"))
	end
	local function fold(key: string, closed: string, open: string): boolean
		local folded = Actions.isFolded(key, true)
		button(if folded then closed else open, function()
			Actions.setFolded({ key }, not folded, true)
		end, "ghost")
		return not folded
	end
	local function guide(key: string, closed: string, open: string, lines: { string })
		if fold(key, closed, open) then
			for _, line in lines do
				note(line)
			end
		end
	end
	local active = {}
	for _, connection in if data then data.connections else {} do
		if not connection.revoked and not (connection.expiresAt and connection.expiresAt <= data.serverTime) then
			table.insert(active, connection)
		end
	end
	if data and #data.approvals > 0 then
		heading("Waiting for you")
		note("Your AI asked to do something that needs your OK. Check the details, then approve or deny.")
		for _, approval in data.approvals do
			step(approval.label .. ": " .. words(approval.tool))
			if approval.status == "pending" then
				button("Approve", function()
					review(
						"Approve this?",
						approval.label .. "\n" .. words(approval.tool) .. "\n\n" .. approval.arguments,
						"Approve",
						function()
							AiBridge.request("POST", "/approvals/" .. approval.approvalId, { approved = true })
						end
					)
				end, "primary")
				button("Deny", function()
					AiBridge.request("POST", "/approvals/" .. approval.approvalId, { approved = false })
				end)
			else
				note("Approved. The AI can run it now.")
			end
		end
	end
	for _, delivery in if data then data.deliveries else {} do
		button("Reveal new game key once", function()
			AiBridge.request("POST", "/secrets/" .. delivery.secretRef, {}, function(result)
				AiConnections.showText("Game key", result.key)
			end)
		end, "primary")
	end
	button("Watch AI connection video", function()
		AiConnections.showText("Copy this link into your browser", Config.aiVideoUrl)
	end, "ghost")
	note("Copy the link and open it in your browser. Video coming soon.")
	heading("Your connections")
	if not data then
		note("Loading your AI connections.")
	elseif #active == 0 then
		note("Nothing connected yet. Follow the steps below to connect Claude, ChatGPT or another AI app.")
	end
	local currentRuntime = AiBridge.runtimeId()
	for _, connection in active do
		step(connection.label)
		local on = #connection.scopes
		note(
			(if connection.paused then "Paused" else "Active")
				.. ". "
				.. tostring(on)
				.. " of "
				.. tostring(#AiPermissions.list)
				.. " permissions on. "
				.. (if connection.listIds
					then tostring(#connection.listIds) .. (if #connection.listIds == 1 then " list" else " lists")
					else "All lists")
				.. ". Last used "
				.. Time.ago(connection.lastUsedAt)
				.. "."
		)
		button("Permissions and lists", function()
			AiAccess.open(connection)
		end)
		if currentRuntime and AiPermissions.usesStudio(connection.scopes) then
			button("Pair Studio", function()
				review(
					"Pair Studio",
					connection.label
						.. " may use CheckpointLTC in "
						.. game.Name
						.. " with the Studio permissions you turned on. Anything that changes your game still asks you first.",
					"Pair",
					function()
						AiBridge.request(
							"POST",
							"/runtimes/" .. currentRuntime .. "/pair",
							{ connectionId = connection.connectionId }
						)
					end
				)
			end)
		end
		if fold("ai:" .. connection.connectionId, "Usage", "Hide usage") then
			usage(connection.usage)
		end
	end
	if currentRuntime and #active > 0 then
		button("Pause Studio control", function()
			AiBridge.request("POST", "/runtimes/" .. currentRuntime, { paused = true })
		end, "ghost")
	end
	heading(if #active == 0 then "Connect your AI" else "Connect another AI")
	if #active == 0 or fold("ai:connect", "Show the steps", "Hide the steps") then
		note(
			"Choose one connection method. Use browser sign in below if your app supports OAuth, or choose Use a personal key instead for token or header fields. You do not need both."
		)
		step("1. Add CheckpointLTC to your AI app")
		button("Copy server URL", function()
			AiConnections.showText("MCP server URL", Config.apiBaseUrl .. "/mcp")
		end, "primary")
		guide("ai:setupUrl", "How to add it", "Hide how to add it", {
			"In your AI app, add a custom connector or MCP server using Streamable HTTP and paste this URL.",
			"For browser sign in, choose OAuth. If your app shows token or header fields instead, use a personal key and follow its copy instructions here.",
			"The app then opens a CheckpointLTC page in your browser showing a sign in code. Keep that page open.",
		})
		step("2. Approve the sign in code")
		button("Approve AI sign in", function()
			AiSetup.open(false)
		end, "primary")
		guide("ai:setupApprove", "How approving works", "Hide how approving works", {
			"Enter the code from the browser page, choose what the AI may do and which lists it can see, then allow it.",
			"Go back to the browser and continue. Your AI app finishes connecting on its own. You can change any of this later.",
		})
		step("3. Optional: pair Studio")
		note("To let the AI see your selection or turn TODO comments into tasks, choose Pair Studio on the connection.")
		guide("ai:setup", "Full instructions", "Hide full instructions", {
			"1. Choose Copy server URL and add it to your AI app as a custom connector or MCP server, using OAuth.\n2. Your AI app opens a CheckpointLTC page with a sign in code.\n3. Choose Approve AI sign in, enter the code, pick the permissions you want and choose its lists.\n4. Review and allow the connection, then go back to the browser and continue.\n5. Back in your AI app, ask it to read one of your lists to check it works.\n6. For Studio actions, choose Pair Studio on the connection.",
			"Keep your AI app's approval prompts on. Pause or revoke connections you stop using. Anything the AI has already read stays with your AI provider.",
		})
		if fold("ai:personal", "Use a personal key instead", "Hide personal keys") then
			note(
				"Use this when your AI app accepts a Bearer token or Authorization header. Choose permissions once, then copy the server URL and the matching credential value. No browser sign in is needed."
			)
			note("The key is shown once and works like a password. You can change its permissions or revoke it here.")
			button("Create a personal key", function()
				AiSetup.open(true)
			end)
		end
	end
	if not data then
		return
	end
	heading("Usage and limits")
	button("Refresh usage", AiBridge.refresh, "ghost")
	local primary, extra = {}, {}
	for _, entry in data.accountUsage or {} do
		table.insert(
			if entry.key == "mcp" or entry.key == "shared" or entry.key == "daily" then primary else extra,
			entry
		)
	end
	usage(primary)
	meter("Active AI connections", data.activeConnections, data.activeConnectionLimit, "No automatic expiry")
	local moreFolded = Actions.isFolded("ai:limits", true)
	button(if moreFolded then "More limits" else "Fewer limits", function()
		Actions.setFolded({ "ai:limits" }, not moreFolded, true)
	end, "ghost")
	if not moreFolded then
		usage(extra)
		if data.queued then
			meter(
				"Studio queue",
				data.queued.queuedCommands or 0,
				data.queueLimit,
				tostring(data.queued.runningCommands or 0) .. " commands running"
			)
		end
		if data.concurrency and data.concurrency.account then
			meter(
				"Running AI requests",
				data.concurrency.account.used,
				data.concurrency.account.limit,
				"Studio runs one command at a time"
			)
		end
		note("Each connection can run 4 requests at once. Account operations include plugin and AI activity.")
	end
	if data.storageUsage then
		heading("Storage")
		meter("Owned lists", data.storageUsage.listsOwned, data.storageLimits.listsPerOwner)
		local listsFolded = Actions.isFolded("ai:lists", true)
		button(if listsFolded then "List storage details" else "Hide list storage", function()
			Actions.setFolded({ "ai:lists" }, not listsFolded, true)
		end, "ghost")
		if not listsFolded then
			for _, entry in data.storageUsage.lists do
				meter(entry.title, entry.items, data.storageLimits.itemsPerList, "Tasks")
				meter("Members", entry.editors, data.storageLimits.membersPerList)
				meter("List assignments", entry.assigned, data.storageLimits.assignmentsPerList)
			end
		end
	end
	local storageFolded = Actions.isFolded("ai:storage", true)
	button(if storageFolded then "All storage limits" else "Hide storage limits", function()
		Actions.setFolded({ "ai:storage" }, not storageFolded, true)
	end, "ghost")
	if not storageFolded then
		local keys = {}
		for key in data.storageLimits or {} do
			table.insert(keys, key)
		end
		table.sort(keys)
		for _, key in keys do
			note(key .. ": " .. tostring(data.storageLimits[key]))
		end
	end
	note("Signed in Roblox account: " .. tostring(state.userId) .. ". Environment: " .. data.environment .. ".")
end

return AiConnections
