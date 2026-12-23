-- From the repo root: lune run plugin/tests/runHttp.luau [oldHttpSourcePath]
-- An optional old module runs the identical contract cases and reports failures.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

local config = luau.load(fs.readFile("plugin/src/Config.luau"), {
	environment = {
		script = { Parent = {
			FindFirstChild = function()
				return nil
			end,
		} },
		Color3 = roblox.Color3,
		Enum = roblox.Enum,
	},
})()
local signal = luau.load(fs.readFile("plugin/src/Core/Signal.luau"))()
local source = fs.readFile(process.args[1] or "plugin/src/Api/Http.luau")
local run = luau.load(fs.readFile("plugin/tests/Http.spec.luau"))()
local fakeMath = table.clone(math)
fakeMath.random = function()
	return 0.5
end
local cases = run(function(deps)
	return luau.load(source, {
		debugName = "Http under test",
		environment = {
			game = {
				GetService = function()
					return deps.HttpService
				end,
			},
			script = { Parent = { Parent = { Config = "Config", Core = { Signal = "Signal" } } } },
			require = function(name)
				assert(name == "Config" or name == "Signal", "Unexpected HTTP dependency")
				return if name == "Config" then config else signal
			end,
			task = deps.task,
			os = { clock = deps.clock },
			math = fakeMath,
		},
	})()
end)
local passed = 0
for _, case in cases do
	passed += if case.passed then 1 else 0
	print(
		string.format(
			"%s | %s | at %.2fs modeled popups=%d requests=%d%s",
			if case.passed then "PASS" else "FAIL",
			case.name,
			case.at,
			case.popups,
			case.requests,
			if case.message then " | " .. case.message else ""
		)
	)
end
print(string.format("%d/%d HTTP contracts passed", passed, #cases))
assert(passed == #cases, "HTTP contract failures")
