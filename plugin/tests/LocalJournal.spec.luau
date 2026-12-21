return function(LocalJournal)
	local passed = {}
	local function check(value)
		assert(value, "Local journal invariant failed")
	end
	local function copy(value)
		if type(value) ~= "table" then
			return value
		end
		local result = {}
		for key, child in value do
			result[key] = copy(child)
		end
		return result
	end
	local function fixture()
		local f = { storage = {}, silent = false, fail = false }
		f.auth = {
			getSetting = function(key)
				return copy(f.storage[key])
			end,
			setSetting = function(key, value)
				if f.fail then
					return false
				end
				if not f.silent then
					f.storage[key] = copy(value)
				end
				return true
			end,
		}
		function f.new(owner, slots)
			return LocalJournal.new(f.auth, "probe", { owner = owner, slots = slots or 4, firstSlot = 1 })
		end
		return f
	end
	local function test(name, work)
		work()
		table.insert(passed, name)
	end
	test("two windows keep independently discoverable pending journals", function()
		local f = fixture()
		local a, b = f.new("a"), f.new("b")
		check(a.write(1, { entries = { { text = "window a" } } }, true))
		check(b.write(1, { entries = { { text = "window b" } } }, true))
		check(a.write(1, { entries = { { text = "newer a" } } }, true))
		local found = f.new("restart").scan(1)
		check(#found == 2)
		check(found[1].payload.entries[1].text == "newer a")
		check(found[2].payload.entries[1].text == "window b")
	end)
	test("account scans never include another account", function()
		local f = fixture()
		local a = f.new("a")
		check(a.write(1, { entries = { { text = "one" } } }, true))
		check(a.write(2, { entries = { { text = "two" } } }, true))
		check(#a.scan(1) == 1 and a.scan(1)[1].payload.entries[1].text == "one")
		check(#a.scan(2) == 1 and a.scan(2)[1].payload.entries[1].text == "two")
	end)
	test("silent writes fail verification and do not claim durability", function()
		local f = fixture()
		local a = f.new("a")
		f.silent = true
		check(not a.write(1, { entries = { { text = "retain in memory" } } }, true))
		check(not a.verify(1))
	end)
	test("one lost copy remains discoverable and losing both is detected", function()
		local f = fixture()
		local a = f.new("a")
		check(a.write(1, { entries = { { text = "retained" } } }, true))
		f.storage["probe:1:1"] = nil
		check(a.verify(1) and #f.new("restart").scan(1) == 1)
		f.storage["probe:1:1:backup"] = nil
		check(not a.verify(1))
	end)
	test("later foreign ownership is preserved and this window chooses another slot", function()
		local f = fixture()
		local a, b = f.new("a"), f.new("b")
		check(a.write(1, { entries = {} }, false))
		check(b.write(1, { entries = { { text = "b" } } }, true))
		check(a.write(1, { entries = { { text = "a" } } }, true))
		local found = a.scan(1)
		check(#found == 2 and found[1].pending and found[2].pending)
		check(found[2].payload.entries[1].text == "b")
	end)
	test("full and unrecognized slots are retained instead of overwritten", function()
		local f = fixture()
		f.storage["probe:1:1"] = { unrecognized = "keep" }
		local a, b = f.new("a", 2), f.new("b", 2)
		check(a.write(1, { entries = { { text = "a" } } }, true))
		check(not b.write(1, { entries = { { text = "b" } } }, true))
		check(f.storage["probe:1:1"].unrecognized == "keep")
		check(a.scan(1)[1].payload.entries[1].text == "a")
	end)
	test("a newer empty checkpoint suppresses an older pending backup", function()
		local f = fixture()
		local a = f.new("a")
		check(a.write(1, { entries = { { text = "already completed" } } }, true))
		local old = copy(f.storage["probe:1:1:backup"])
		check(a.write(1, { entries = {} }, false))
		f.storage["probe:1:1:backup"] = old
		local found = f.new("restart").scan(1)
		check(#found == 1 and not found[1].pending and #found[1].payload.entries == 0)
	end)
	test("reclaimed empty checkpoints cannot resurrect an older orphan copy", function()
		local f = fixture()
		local a, b = f.new("a"), f.new("b")
		check(a.write(1, { entries = { { text = "completed" } } }, true))
		local old = copy(f.storage["probe:1:1"])
		f.storage["probe:1:3:backup"] = old
		check(a.write(1, { entries = {} }, false))
		check(b.write(1, { entries = { { text = "new owner" } } }, true))
		local pending = 0
		for _, record in f.new("restart").scan(1) do
			if record.pending then
				pending += 1
				check(record.owner == "b")
			end
		end
		check(pending == 1)
	end)
	return { passed = #passed, cases = passed }
end
