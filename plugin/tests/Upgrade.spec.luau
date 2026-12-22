return function(makeFixture)
	local f = makeFixture()
	local passed = {}
	local function check(value)
		assert(value, "Upgrade preservation check " .. tostring(#passed + 1) .. " failed")
		return value
	end
	check(f.currentConfig.localWorkspaces and f.currentConfig.settingPrefix == f.previousConfig.settingPrefix)
	table.insert(passed, "production upgrade preserves the settings namespace")
	f.previousAuth.saveKey(7, "fixture-existing-session")
	check(f.currentAuth.loadKey(7) == "fixture-existing-session" and f.currentAuth.loadKey(8) == nil)
	table.insert(passed, "existing session keys remain readable only for their account")
	f.previousAuth.setSetting("lastList:7", "fixturelist")
	f.previousAuth.setSetting("display", { offlineMode = true, panelMode = "dock" })
	check(f.currentAuth.getSetting("lastList:7") == "fixturelist")
	check(f.currentAuth.getSetting("display").offlineMode == true)
	table.insert(passed, "existing navigation and recovery preferences are retained")
	f.previousOffline.load(7)
	check(
		f.previousOffline.recordAdd(
			"fixturelist",
			"fixture-draft",
			{ text = "Retained draft", done = false, position = 1 },
			{ text = "Retained draft" }
		)
	)
	f.currentOffline.load(7)
	local drafts = f.currentOffline.attentionList()
	check(#drafts == 1 and drafts[1].fields.text == "Retained draft")
	table.insert(passed, "previous-version journal drafts remain reviewable after upgrade")
	local pending = check(f.previousPending.prepare("createList", { title = "Retained request" }))
	f.currentPending.load()
	local requests = f.currentPending.list()
	check(#requests == 1 and requests[1].id == pending.id and requests[1].input.title == "Retained request")
	table.insert(passed, "saved request identities survive without another submission")
	f.currentAuth.setSetting("workspaceMode", "local")
	f.currentAuth.setSetting("workspaceMode", "online")
	check(f.currentAuth.loadKey(7) == "fixture-existing-session")
	check(f.currentOffline.attentionList()[1].fields.text == "Retained draft")
	check(f.currentPending.list()[1].id == pending.id)
	table.insert(passed, "mode preferences preserve sessions and both recovery queues")
	check(f.testConfig.settingPrefix ~= f.currentConfig.settingPrefix)
	check(f.testAuth.loadKey(7) == nil)
	f.testAuth.saveKey(7, "fixture-test-session")
	check(f.currentAuth.loadKey(7) == "fixture-existing-session")
	table.insert(passed, "test settings remain isolated from the production upgrade")
	f.otherOffline.load(8)
	check(#f.otherOffline.attentionList() == 0 and #f.otherPending.list() == 0)
	table.insert(passed, "another account cannot recover the previous account drafts")
	return passed
end
