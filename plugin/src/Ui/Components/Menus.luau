--!strict

local Actions = require(script.Parent.Parent.Parent.State.Actions)
local Client = require(script.Parent.Parent.Parent.Api.Client)
local Config = require(script.Parent.Parent.Parent.Config)
local Dropdown = require(script.Parent.Dropdown)
local Overlay = require(script.Parent.Overlay)
local Store = require(script.Parent.Parent.Parent.State.Store)

local Menus = {}

local labelNames = { "Scripting", "UI", "VFX", "Bug" }

local function liveItem(itemId: string): any?
	local detail = Store.get().detail
	if not detail then
		return nil
	end
	for _, item in detail.items do
		if item.id == itemId then
			return item
		end
	end
	return nil
end

function Menus.people(detail: any): { number }
	local seen: { [number]: boolean } = {}
	local ids: { number } = {}
	local function add(userId: number?)
		if userId and not seen[userId] then
			seen[userId] = true
			table.insert(ids, userId)
		end
	end
	add(Store.get().userId)
	add(detail.list.ownerId)
	for _, person in detail.members do
		add(person.userId)
	end
	for _, person in detail.assignments do
		add(person.userId)
	end
	return ids
end

local function personText(userId: number): string
	if userId == Store.get().userId then
		return "Me  ·  " .. Store.personName(userId)
	end
	return Store.personName(userId)
end

function Menus.assign(itemId: string): () -> { Dropdown.Item }
	return function()
		local detail = Store.get().detail
		local item = liveItem(itemId)
		if not detail or not item then
			return {}
		end
		local current = Actions.assigneesOf(item)
		local entries: { Dropdown.Item } = {}
		for _, userId in Menus.people(detail) do
			table.insert(entries, {
				text = personText(userId),
				checked = table.find(current, userId) ~= nil,
				keepOpen = true,
				run = function()
					Actions.toggleAssignee(itemId, userId)
				end,
			})
		end
		table.insert(entries, { text = "", divider = true })
		table.insert(entries, {
			text = "Nobody",
			checked = #current == 0,
			keepOpen = true,
			disabled = #current == 0,
			run = function()
				Actions.updateItem(itemId, { assigneeIds = {} })
			end,
		})
		return entries
	end
end

function Menus.autoAssign(listId: string): () -> { Dropdown.Item }
	return function()
		local detail = Store.get().detail
		if not detail or detail.list.id ~= listId then
			return {}
		end
		local current = detail.list.autoAssignees or {}
		local entries: { Dropdown.Item } = {}
		for _, userId in Menus.people(detail) do
			table.insert(entries, {
				text = personText(userId),
				checked = table.find(current, userId) ~= nil,
				keepOpen = true,
				run = function()
					local live = Store.get().detail
					local ids = table.clone(if live then live.list.autoAssignees or {} else current)
					local at = table.find(ids, userId)
					if at then
						table.remove(ids, at)
					else
						table.insert(ids, userId)
					end
					Actions.setAutoAssignees(listId, ids)
				end,
			})
		end
		table.insert(entries, { text = "", divider = true })
		table.insert(entries, {
			text = "Nobody, turn auto assign off",
			checked = #current == 0,
			keepOpen = true,
			disabled = #current == 0,
			run = function()
				Actions.setAutoAssignees(listId, {})
			end,
		})
		return entries
	end
end

function Menus.priority(itemId: string): () -> { Dropdown.Item }
	return function()
		local item = liveItem(itemId)
		if not item then
			return {}
		end
		local entries: { Dropdown.Item } = {}
		for level = 3, 0, -1 do
			table.insert(entries, {
				text = Config.priorityNames[level],
				checked = (item.priority or 0) == level,
				run = function()
					Actions.updateItem(itemId, { priority = level })
				end,
			})
		end
		return entries
	end
end

function Menus.label(itemId: string): () -> { Dropdown.Item }
	return function()
		local item = liveItem(itemId)
		if not item then
			return {}
		end
		local entries: { Dropdown.Item } = {
			{
				text = "No label",
				checked = item.label == nil,
				run = function()
					Actions.updateItem(itemId, { label = Client.null })
				end,
			},
		}
		for _, name in labelNames do
			table.insert(entries, {
				text = name,
				checked = item.label == name,
				run = function()
					Actions.updateItem(itemId, { label = name })
				end,
			})
		end
		return entries
	end
end

function Menus.section(itemId: string): () -> { Dropdown.Item }
	return function()
		local detail = Store.get().detail
		local item = liveItem(itemId)
		if not detail or not item then
			return {}
		end
		local entries: { Dropdown.Item } = {
			{
				text = "No section",
				checked = item.section == nil,
				run = function()
					Actions.updateItem(itemId, { section = Client.null })
				end,
			},
		}
		local seen: { [string]: boolean } = {}
		for _, other in detail.items do
			local name = other.section
			if name and not seen[name] then
				seen[name] = true
				table.insert(entries, {
					text = name,
					checked = item.section == name,
					run = function()
						Actions.updateItem(itemId, { section = name })
					end,
				})
			end
		end
		table.insert(entries, { text = "", divider = true })
		table.insert(entries, {
			text = "New section",
			run = function()
				Overlay.prompt({
					title = "New section",
					placeholder = "Section name",
					confirm = "Add",
					maxLength = 40,
					onConfirm = function(text)
						Actions.updateItem(itemId, { section = text })
					end,
				})
			end,
		})
		return entries
	end
end

return Menus
