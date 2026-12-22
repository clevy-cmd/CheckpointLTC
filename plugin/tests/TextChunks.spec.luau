return function(TextChunks)
	local passed = {}
	local function check(text, name, validUtf8)
		local chunks = TextChunks.split(text)
		assert(#chunks > 0, name .. " has no copy field")
		assert(table.concat(chunks) == text, name .. " lost or changed contents")
		for _, chunk in chunks do
			assert(#chunk <= 100000, name .. " exceeds the safe field size")
			if validUtf8 then
				assert(utf8.len(chunk) ~= nil, name .. " splits a Unicode character")
			end
		end
		table.insert(passed, name)
	end
	check("", "empty copy", true)
	check("short copy", "single part", true)
	for _, size in { 99999, 100000, 100001, 199999, 200000, 1179076, 4194304 } do
		check(string.rep("a", size), "ASCII size " .. size, true)
	end
	for _, codepoint in { 233, 20013, 128512 } do
		local character = utf8.char(codepoint)
		for offset = 1, 4 do
			check(
				string.rep("a", 100000 - offset) .. string.rep(character, 100004),
				"Unicode " .. codepoint .. "/" .. offset,
				true
			)
		end
	end
	check(string.rep(string.char(128), 200001), "invalid byte preservation", false)
	return passed
end
