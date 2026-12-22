--!strict

local Config = require(script.Parent.Parent.Config)
local HttpService = game:GetService("HttpService")

local LocalFormats = {}

LocalFormats.templates = {
	launch = {
		title = "Game launch checklist",
		sections = {
			{
				name = "Gameplay",
				items = {
					"Full playtest with a fresh account",
					"Check every badge and game pass",
					"Balance pass on rewards",
				},
			},
			{ name = "Polish", items = { "Thumbnail and icon", "Game description and tags", "Mobile controls check" } },
			{
				name = "Tech",
				items = {
					"Data stores tested with real players",
					"Error logs clean in the Developer Console",
					"Server size and streaming settings",
				},
			},
			{
				name = "Launch",
				items = {
					"Set the game to public",
					"Announce in the group and Discord",
					"Watch analytics for the first day",
				},
			},
		},
	},
	triage = {
		title = "Bug triage",
		sections = {
			{ name = "New", items = { "Reproduce the bug", "Note the device and platform" } },
			{ name = "Fixing", items = { "Find the cause", "Write the fix" } },
			{ name = "Verify", items = { "Test the fix in a live server", "Close the report" } },
		},
	},
}

local function text(value: any, maximum: number, required: boolean): string?
	if value == nil and not required then
		return nil
	end
	assert(type(value) == "string", "Imported text must be a string.")
	local cleaned = string.gsub(value, "^%s*(.-)%s*$", "%1")
	assert(#cleaned <= maximum and (not required or #cleaned > 0), "Imported text exceeds the supported length.")
	return if #cleaned > 0 then cleaned else nil
end

function LocalFormats.item(raw: any): any
	assert(type(raw) == "table", "Each imported task must be an object.")
	local result: any = { text = text(raw.text, Config.fallbackLimits.itemMaxLength, true), done = false, priority = 0 }
	if raw.done ~= nil then
		assert(type(raw.done) == "boolean", "Task completion must be true or false.")
		result.done = raw.done
	end
	if raw.priority ~= nil then
		assert(
			type(raw.priority) == "number" and raw.priority >= 0 and raw.priority <= 3 and raw.priority % 1 == 0,
			"Task priority is invalid."
		)
		result.priority = raw.priority
	end
	result.notes = text(raw.notes, Config.fallbackLimits.notesMaxLength, false)
	result.section = text(raw.section, 40, false)
	if raw.label ~= nil then
		assert(table.find({ "Scripting", "UI", "VFX", "Bug" }, raw.label), "Task label is invalid.")
		result.label = raw.label
	end
	if raw.dueAt ~= nil then
		assert(
			type(raw.dueAt) == "number" and raw.dueAt >= 0 and raw.dueAt <= 32503680000000 and raw.dueAt % 1 == 0,
			"Task due date is invalid."
		)
		result.dueAt = raw.dueAt
	end
	if raw.link ~= nil then
		assert(
			type(raw.link) == "table" and (raw.link.kind == "instance" or raw.link.kind == "script"),
			"Task link is invalid."
		)
		assert(type(raw.link.path) == "string" and #raw.link.path <= 400, "Task link path is invalid.")
		result.link = table.clone(raw.link)
	end
	return result
end

function LocalFormats.decode(format: string, content: string): any
	assert(#content <= 4 * 1024 * 1024, "This import is too large.")
	local raw: any
	if format == "json" then
		raw = HttpService:JSONDecode(content)
		assert(type(raw) == "table" and type(raw.items) == "table", "This JSON file has no tasks list.")
	else
		raw = { title = "Imported list", items = {} }
		local section = nil
		for line in string.gmatch(content .. "\n", "([^\n]*)\n") do
			local heading, title = string.match(line, "^(#+)%s+(.+)%s*$")
			if heading then
				if #heading == 1 then
					raw.title = title
				else
					section = title
				end
				continue
			end
			local checked, body = string.match(line, "^%s*[-*]%s+%[([ xX])%]%s+(.+)$")
			body = body or string.match(line, "^%s*[-*]%s+(.+)$")
			if body then
				table.insert(raw.items, { text = body, done = checked == "x" or checked == "X", section = section })
			end
		end
	end
	assert(#raw.items <= 500, "This list contains too many tasks.")
	local result =
		{ title = text(raw.title or "Imported list", Config.fallbackLimits.titleMaxLength, true), items = {} }
	for _, item in raw.items do
		table.insert(result.items, LocalFormats.item(item))
	end
	return result
end

function LocalFormats.encode(format: string, list: any): string
	local items = {}
	for _, item in list.items do
		if not item.deleted and not item.purged then
			table.insert(items, item)
		end
	end
	table.sort(items, function(a, b)
		return a.position < b.position
	end)
	if format == "json" then
		local encoded = {}
		for _, item in items do
			table.insert(encoded, LocalFormats.item(item))
		end
		return HttpService:JSONEncode({
			format = "checkpointltc.list",
			version = 1,
			title = list.title,
			items = encoded,
		})
	end
	local lines, section = { "# " .. list.title, "" }, nil
	for _, item in items do
		if item.section ~= section and item.section then
			table.insert(lines, "## " .. item.section)
			section = item.section
		end
		table.insert(lines, "- [" .. (if item.done then "x" else " ") .. "] " .. item.text)
	end
	return table.concat(lines, "\n")
end

return LocalFormats
