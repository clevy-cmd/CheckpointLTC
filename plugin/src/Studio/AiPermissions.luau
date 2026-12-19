--!strict

export type Permission = {
	key: string,
	title: string,
	description: string,
	default: boolean,
	locked: boolean?,
	warning: string?,
}

local AiPermissions = {}

AiPermissions.list = {
	{
		key = "read",
		title = "View lists and tasks",
		description = "Read your lists, tasks, comments, people, activity and reports. Always on.",
		default = true,
		locked = true,
	},
	{
		key = "tasks",
		title = "Create and edit tasks",
		description = "Add, edit, complete, move and split tasks, including notes, sections, priority and due dates.",
		default = true,
	},
	{ key = "comments", title = "Comment", description = "Post comments and delete its own.", default = true },
	{
		key = "lists",
		title = "Manage lists",
		description = "Create, rename, archive, duplicate, import and export lists.",
		default = true,
	},
	{
		key = "assign",
		title = "Assign people",
		description = "Assign people to tasks and lists. They get notified.",
		default = false,
	},
	{
		key = "trash",
		title = "Move to trash and restore",
		description = "Trash tasks and bring them back. Trashing a whole list asks you first.",
		default = false,
	},
	{
		key = "delete",
		title = "Delete permanently",
		description = "Empty your trash and delete trashed items for good. Always asks you first.",
		default = false,
		warning = "This cannot be undone.",
	},
	{
		key = "sharing",
		title = "Share and manage people",
		description = "Invite people, change roles, remove people and reveal or replace share codes. Always asks you first.",
		default = false,
		warning = "Can give other people access to your lists.",
	},
	{
		key = "notifications",
		title = "Notifications",
		description = "Mark your notifications read and clear them.",
		default = true,
	},
	{
		key = "reports",
		title = "Game reports and keys",
		description = "Approve or dismiss game reports and create or revoke game keys.",
		default = false,
	},
	{
		key = "files",
		title = "Files and attachments",
		description = "Upload attachments and open the file picker in Studio.",
		default = false,
	},
	{
		key = "studioView",
		title = "Studio: see",
		description = "See your selection and the plugin's state, and scan your scripts for TODO comments.",
		default = true,
	},
	{
		key = "studioControl",
		title = "Studio: control the plugin",
		description = "Open lists, tasks and scripts, switch views, dock or float the panel and change display settings.",
		default = true,
	},
	{
		key = "studioTasks",
		title = "Studio: make tasks from your place",
		description = "Link tasks to objects and turn your selection or TODO comments into tasks.",
		default = false,
	},
	{
		key = "studioEdit",
		title = "Studio: add game reporting",
		description = "Insert the reports module script into your place and create its game key. Always asks you first.",
		default = false,
		warning = "Changes your game.",
	},
	{
		key = "account",
		title = "Your account",
		description = "Change your preferences, sign your Studio devices out, sign the plugin in or out and send support reports. It still cannot create AI connections or approve its own requests.",
		default = false,
		warning = "Risky. Only turn this on if you need it.",
	},
} :: { Permission }

export type Group = { title: string, hint: string, keys: { string } }

AiPermissions.groups = {
	{
		title = "Lists and tasks",
		hint = "The everyday stuff. Good for most people.",
		keys = { "read", "tasks", "comments", "lists", "notifications" },
	},
	{ title = "People", hint = "Who else gets involved.", keys = { "assign", "sharing" } },
	{ title = "Trash and deleting", hint = "Trash can be undone. Deleting cannot.", keys = { "trash", "delete" } },
	{
		title = "Files and game reports",
		hint = "Attachments and reports from your game.",
		keys = { "files", "reports" },
	},
	{
		title = "Studio",
		hint = "Only works after you pair Studio with this connection.",
		keys = { "studioView", "studioControl", "studioTasks", "studioEdit" },
	},
	{ title = "Account", hint = "Leave this off unless you need it.", keys = { "account" } },
} :: { Group }

function AiPermissions.get(key: string): Permission?
	for _, permission in AiPermissions.list do
		if permission.key == key then
			return permission
		end
	end
	return nil
end

local studioAny = { "studioView", "studioControl", "studioTasks", "studioEdit" }
local studioTools: { [string]: { string } } = {
	getStudioState = studioAny,
	getSelection = { "studioView", "studioTasks" },
	scanTodos = { "studioView", "studioTasks" },
	getTodoResults = { "studioView", "studioTasks" },
	getDisplay = { "studioView", "studioControl" },
	selectTodos = { "studioControl", "studioTasks" },
	insertReportsModule = { "studioEdit" },
	markLocalNoticesRead = { "notifications" },
	startStudioLogin = { "account" },
	cancelStudioLogin = { "account" },
	signOutStudio = { "account" },
}
for _, name in
	{
		"openTaskLink",
		"openTodo",
		"setDisplay",
		"setFolded",
		"setTaskExpanded",
		"setDrawerCollapsed",
		"setPanelOpen",
		"setPanelMode",
		"showView",
		"openList",
		"openTask",
		"openSettings",
		"setSidebarOpen",
		"setLabelFilter",
		"setNotificationTab",
		"selectNotifications",
		"openNotification",
		"openCommandBar",
		"focusComposer",
		"refreshStudio",
		"showHelp",
		"openPluginLink",
	}
do
	studioTools[name] = { "studioControl" }
end
for _, name in
	{
		"linkSelection",
		"prepareTaskFromSelection",
		"setTaskDraft",
		"submitTaskDraft",
		"clearTaskDraft",
		"setTodoReminder",
		"importTodos",
	}
do
	studioTools[name] = { "studioTasks" }
end

function AiPermissions.allows(tool: string, scopes: { string }, args: any): boolean
	local needed = studioTools[tool]
	if tool == "pickFile" then
		needed = { if type(args) == "table" and args.kind == "import" then "lists" else "files" }
	end
	if not needed then
		return false
	end
	for _, scope in needed do
		if table.find(scopes, scope) then
			return true
		end
	end
	return false
end

function AiPermissions.usesStudio(scopes: { string }): boolean
	for _, scope in studioAny do
		if table.find(scopes, scope) then
			return true
		end
	end
	return false
end

function AiPermissions.titles(scopes: { string }): { string }
	local out = {}
	for _, permission in AiPermissions.list do
		if table.find(scopes, permission.key) then
			table.insert(out, permission.title)
		end
	end
	return out
end

return AiPermissions
