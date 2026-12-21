--!strict

local Config = require(script.Parent.Parent.Config)

local Debounce = {}

local busy: { [string]: any } = {}
local lastRun: { [string]: number } = {}

function Debounce.run(key: string, work: () -> (), cooldown: number?): boolean
	local now = os.clock()
	local gap = cooldown or Config.interaction.debounceSeconds
	if busy[key] or (lastRun[key] and now - lastRun[key] < gap) then
		return false
	end
	local owner = {}
	busy[key] = owner
	lastRun[key] = now
	task.spawn(function()
		local ok, err = pcall(work)
		if busy[key] == owner then
			busy[key] = nil
		end
		if not ok then
			warn("[CheckpointLTC]", key, err)
		end
	end)
	return true
end
function Debounce.isBusy(key: string): boolean
	return busy[key] ~= nil
end
function Debounce.reset()
	table.clear(busy)
	table.clear(lastRun)
end
return Debounce
