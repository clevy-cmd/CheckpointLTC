return function(ReportsModule, legacySource)
	local passed = {}
	local function check(value, message)
		assert(value, message or "Reports integration safety invariant failed")
	end
	local function test(name, work)
		local service = Instance.new("Folder") -- Unparented: generated loaders cannot execute.
		local dependencies = {
			ServerScriptService = service,
			ChangeHistoryService = {
				TryBeginRecording = function()
					return nil
				end,
			},
			Selection = { Set = function() end },
		}
		local ok, problem = pcall(work, service, dependencies)
		service:Destroy()
		check(ok, problem)
		table.insert(passed, name)
	end
	test("generated integration can be updated with a new key", function(service, dependencies)
		check(ReportsModule.insert("ltcg_fixture_one", dependencies))
		local folder = service.CheckpointLTC
		check(type(folder.CheckpointLTCReports:GetAttribute("CheckpointLTCGeneratedHash")) == "string")
		check(ReportsModule.insert("ltcg_fixture_two", dependencies))
		check(string.find(folder.StartReports.Source, "ltcg_fixture_two", 1, true))
	end)
	test("custom module edits are refused without changing either script", function(service, dependencies)
		check(ReportsModule.insert("ltcg_fixture_one", dependencies))
		local folder = service.CheckpointLTC
		folder.CheckpointLTCReports.Source ..= "\n-- User customization\n"
		local beforeModule, beforeLoader = folder.CheckpointLTCReports.Source, folder.StartReports.Source
		check(not ReportsModule.insert("ltcg_fixture_two", dependencies))
		check(folder.CheckpointLTCReports.Source == beforeModule and folder.StartReports.Source == beforeLoader)
	end)
	test("custom loader and Secrets configuration survive a generated module update", function(service, dependencies)
		check(ReportsModule.insert("ltcg_fixture_one", dependencies))
		local folder = service.CheckpointLTC
		folder.StartReports.Source = "-- Custom Secrets loader\nreturn true\n"
		local before = folder.StartReports.Source
		local ok, message = ReportsModule.insert("ltcg_fixture_two", dependencies)
		check(ok and string.find(message, "custom StartReports", 1, true))
		check(folder.StartReports.Source == before)
	end)
	test("unexpected integration types cannot cause partial overwrites", function(service, dependencies)
		local existing = Instance.new("Model")
		existing.Name, existing.Parent = "CheckpointLTC", service
		check(not ReportsModule.insert("ltcg_fixture_one", dependencies))
		check(#existing:GetChildren() == 0)
	end)
	test("unmarked custom modules are preserved", function(service, dependencies)
		local folder = Instance.new("Folder")
		folder.Name, folder.Parent = "CheckpointLTC", service
		local module = Instance.new("ModuleScript")
		module.Name, module.Source, module.Parent = "CheckpointLTCReports", "return {}", folder
		check(not ReportsModule.insert("ltcg_fixture_one", dependencies))
		check(module.Source == "return {}" and folder:FindFirstChild("StartReports") == nil)
	end)
	if legacySource then
		test(
			"known previous generated template updates without needing a pre-existing marker",
			function(service, dependencies)
				local folder = Instance.new("Folder")
				folder.Name, folder.Parent = "CheckpointLTC", service
				local module = Instance.new("ModuleScript")
				module.Name, module.Source, module.Parent = "CheckpointLTCReports", legacySource, folder
				check(ReportsModule.insert("ltcg_fixture_one", dependencies))
				check(
					module.Source ~= legacySource
						and type(module:GetAttribute("CheckpointLTCGeneratedHash")) == "string"
				)
			end
		)
	end
	return { passed = #passed, cases = passed }
end
