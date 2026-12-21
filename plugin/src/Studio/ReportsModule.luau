--!strict

local ServerScriptService = game:GetService("ServerScriptService")
local Selection = game:GetService("Selection")
local ChangeHistoryService = game:GetService("ChangeHistoryService")

local Config = require(script.Parent.Parent.Config)

local ReportsModule = {}

local moduleSource = [=[

local HttpService = game:GetService("HttpService")
local MemoryStoreService = game:GetService("MemoryStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TextService = game:GetService("TextService")

local API_URL = "{{API_URL}}/v1/game/reports"
local SECRET_NAME = "CheckpointLTC"
local MAX_LENGTH = 500

local function boundedText(text: string): string?
	if not utf8.len(text) then
		return nil
	end
	local units = 0
	for offset, codepoint in utf8.codes(text) do
		units += if codepoint > 0xffff then 2 else 1
		if units > MAX_LENGTH then
			return string.sub(text, 1, offset - 1)
		end
	end
	return text
end

local ONE_REPORT_EVERY_SECONDS = 3600

local Reports = {}

local key: any = nil
local lastSent: { [number]: number } = {}
local cooldowns = MemoryStoreService:GetHashMap("CheckpointLTCReports")

local function findKey(fallback: string?): any
	local ok, secret = pcall(HttpService.GetSecret, HttpService, SECRET_NAME)
	if ok and secret then
		return secret
	end
	if type(fallback) == "string" and string.match(fallback, "^ltcg_") then
		return fallback
	end
	return nil
end

local function claim(userId: number): boolean
	local ok, claimed = pcall(function()
		local got = false
		cooldowns:UpdateAsync(tostring(userId), function(old)
			got = false
			if old then
				return nil
			end
			got = true
			return os.time()
		end, ONE_REPORT_EVERY_SECONDS)
		return got
	end)
	if ok then
		return claimed
	end
	return RunService:IsStudio()
end

local function release(userId: number)
	lastSent[userId] = nil
	pcall(cooldowns.RemoveAsync, cooldowns, tostring(userId))
end

local function filtered(player: Player, text: string): string?
	local ok, result = pcall(function()
		return TextService:FilterStringAsync(text, player.UserId, Enum.TextFilterContext.PublicChat):GetNonChatStringForBroadcastAsync()
	end)
	return if ok then result else nil
end

function Reports.submit(player: Player, kind: any, text: any): (boolean, string)
	if not key then
		return false, "Reports are not set up for this game yet."
	end
	if kind ~= "bug" and kind ~= "feedback" then
		return false, "Pick bug or feedback."
	end
	if type(text) ~= "string" then
		return false, "Type something first."
	end
	text = boundedText(string.match(text, "^%s*(.-)%s*$") or "")
	if text == nil then
		return false, "That text contains an invalid character. Please type it again."
	end
	if text == "" then
		return false, "Type something first."
	end

	local now = os.clock()
	if lastSent[player.UserId] and now - lastSent[player.UserId] < ONE_REPORT_EVERY_SECONDS then
		return false, "You can send one report per hour."
	end
	lastSent[player.UserId] = now
	if not claim(player.UserId) then
		return false, "You can send one report per hour."
	end

	local clean = filtered(player, text)
	if not clean then
		release(player.UserId)
		return false, "Could not check that text. Try again."
	end
	clean = boundedText(clean)
	if not clean or clean == "" then
		release(player.UserId)
		return false, "Could not check that text. Try again."
	end
	local encoded, body = pcall(HttpService.JSONEncode, HttpService, {
		kind = kind, text = clean, playerId = player.UserId, playerName = player.Name,
		placeId = if game.PlaceId > 0 then game.PlaceId else nil, filtered = true,
	})
	if not encoded then
		release(player.UserId)
		return false, "Could not prepare that report. Try again."
	end
	local ok, response = pcall(HttpService.RequestAsync, HttpService, {
		Url = API_URL,
		Method = "POST",
		Headers = { ["Content-Type"] = "application/json", ["X-Checkpoint-Key"] = key },
		Body = body,
	})
	if ok and response.Success then
		return true, "Thanks, it was sent to the developers."
	end
	if ok and response.StatusCode == 429 then
		return false, "You can send one report per hour."
	end
	if ok and response.StatusCode == 401 then
		warn("CheckpointLTC: your game key was refused. It may have been turned off. Make a new one in the plugin.")
		return false, "Reports are off right now."
	end
	release(player.UserId)
	return false, "Could not send it right now."
end

local started = false

function Reports.start(options: { gameKey: string? }?)
	if started then
		return
	end
	started = true
	key = findKey(options and options.gameKey)
	if not key then
		warn("CheckpointLTC: no game key. Add a secret named " .. SECRET_NAME .. " or put the key in StartReports.")
	end
	local remote = ReplicatedStorage:FindFirstChild("CheckpointLTCReport") or Instance.new("RemoteFunction")
	remote.Name = "CheckpointLTCReport"
	remote.Parent = ReplicatedStorage;
	(remote :: RemoteFunction).OnServerInvoke = function(player: Player, kind: any, text: any)
		local ok, sent, message = pcall(Reports.submit, player, kind, text)
		if ok then
			return sent, message
		end
		return false, "Could not send it right now."
	end
end

Players.PlayerRemoving:Connect(function(player)
	lastSent[player.UserId] = nil
end)

return Reports
]=]

local loaderSource = [=[



require(script.Parent:WaitForChild("CheckpointLTCReports")).start({
	gameKey = "{{GAME_KEY}}",
})
]=]

local function fill(source: string, values: { [string]: string }): string
	return (string.gsub(source, "{{(%u+_?%u*)}}", function(name)
		return values[name]
	end))
end

local function sourceHash(source: string): string
	local encoding = game:GetService("EncodingService")
	local hash =
		encoding:ComputeBufferHash(buffer.fromstring((string.gsub(source, "\r\n", "\n"))), Enum.HashAlgorithm.Sha256)
	local encoded = buffer.tostring(encoding:Base64Encode(hash))
	return (string.gsub(string.gsub(string.gsub(encoded, "%+", "-"), "/", "_"), "=", ""))
end

-- Recognize our older generated scripts by their hashes. A matching name
-- alone is not enough to replace someone's custom script.
local previousGenerated = {
	["3eXEDM3zi4qAFrdliaLon3hMn99sp8K7_QLYaq-BULY"] = true,
	["E1_pP-m0JjLNb7cgS8CaRF_mWGSDcyHIFzSKQpO857M"] = true,
}

function ReportsModule.insert(gameKey: string, dependencies: any?): (boolean, string)
	if not string.match(gameKey, "^ltcg_[%w_%-]+$") then
		return false, "That game key does not look right."
	end
	local deps = dependencies or {}
	local service = deps.ServerScriptService or ServerScriptService
	local history = deps.ChangeHistoryService or ChangeHistoryService
	local selection = deps.Selection or Selection
	local folder = service:FindFirstChild("CheckpointLTC")
	if folder and not folder:IsA("Folder") then
		return false,
			"CheckpointLTC already exists as a different instance type. Keep it safe and review the integration manually."
	end
	local existingModule = if folder then folder:FindFirstChild("CheckpointLTCReports") else nil
	local existingLoader = if folder then folder:FindFirstChild("StartReports") else nil
	if
		existingModule and not existingModule:IsA("ModuleScript")
		or existingLoader and not existingLoader:IsA("Script")
	then
		return false, "Existing report instances have unexpected types. They were left unchanged."
	end
	local newModuleSource = fill(moduleSource, { API_URL = Config.apiBaseUrl })
	if existingModule then
		local hash = sourceHash((existingModule :: any).Source)
		if
			hash ~= sourceHash(newModuleSource)
			and not previousGenerated[hash]
			and hash ~= existingModule:GetAttribute("CheckpointLTCGeneratedHash")
		then
			return false,
				"Your CheckpointLTCReports module has custom changes. It was left unchanged. Back it up and merge the updated report logic manually."
		end
	end
	local preserveLoader = false
	if existingLoader then
		local source = (existingLoader :: any).Source
		local oldKey = string.match(source, 'gameKey%s*=%s*"([%w_%-]+)"')
		preserveLoader = oldKey == nil or source ~= fill(loaderSource, { GAME_KEY = oldKey :: string })
	end
	local recording = history:TryBeginRecording("Insert CheckpointLTC reports")
	local ok, problem = pcall(function()
		folder = folder or Instance.new("Folder")
		folder.Name = "CheckpointLTC"
		folder.Parent = service
		local module = folder:FindFirstChild("CheckpointLTCReports") or Instance.new("ModuleScript")
		module.Name = "CheckpointLTCReports"
		(module :: any).Source = newModuleSource
		module:SetAttribute("CheckpointLTCGeneratedHash", sourceHash(newModuleSource))
		module.Parent = folder
		local loader = folder:FindFirstChild("StartReports") or Instance.new("Script")
		loader.Name = "StartReports"
		if not preserveLoader then
			(loader :: any).Source = fill(loaderSource, { GAME_KEY = gameKey })
		end
		loader.Parent = folder
		selection:Set({ loader })
	end)
	if recording then
		history:FinishRecording(
			recording,
			if ok then Enum.FinishRecordingOperation.Commit else Enum.FinishRecordingOperation.Cancel
		)
	end
	if preserveLoader then
		return true,
			"Updated the generated reports module. Your custom StartReports was kept unchanged; update its game key or Secrets configuration manually."
	end
	if not ok then
		return false,
			"Studio would not let me add the scripts. Allow script injection for this plugin in Manage Plugins. "
				.. tostring(problem)
	end
	return true,
		"Added CheckpointLTC reports to ServerScriptService. Turn on Allow HTTP Requests, then move the key from StartReports into your game's Secrets as CheckpointLTC."
end

return ReportsModule
