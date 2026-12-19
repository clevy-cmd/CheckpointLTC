import { ApiError } from "../http";

export const mcpScopes = [
  "read", "tasks", "comments", "lists", "assign", "trash", "delete", "sharing", "notifications",
  "reports", "files", "studioView", "studioControl", "studioTasks", "studioEdit", "account",
] as const;
export type McpScope = (typeof mcpScopes)[number];

export const scopeLabels: Record<McpScope, string> = {
  read: "View lists and tasks", tasks: "Create and edit tasks", comments: "Comment", lists: "Manage lists",
  assign: "Assign people", trash: "Move to trash and restore", delete: "Delete permanently",
  sharing: "Share and manage people", notifications: "Notifications", reports: "Game reports and keys",
  files: "Files and attachments", studioView: "Studio: see", studioControl: "Studio: control the plugin",
  studioTasks: "Studio: make tasks from your place", studioEdit: "Studio: add game reporting to your place",
  account: "Your account",
};

const legacy: Record<string, McpScope[]> = {
  write: ["tasks", "comments", "lists", "assign", "trash", "notifications", "files", "reports"],
  studio: ["studioView", "studioControl", "studioEdit"],
};

export function normalizeScopes(raw: readonly string[]): McpScope[] {
  const out = new Set<McpScope>();
  for (const scope of raw) {
    if ((mcpScopes as readonly string[]).includes(scope)) out.add(scope as McpScope);
    for (const mapped of legacy[scope] || []) out.add(mapped);
  }
  if (raw.includes("studio") && raw.includes("write")) out.add("studioTasks");
  return mcpScopes.filter((scope) => out.has(scope));
}

export function isKnownScope(scope: string) {
  return scope === "offline_access" || (mcpScopes as readonly string[]).includes(scope) || scope in legacy;
}

const studioAny: McpScope[] = ["studioView", "studioControl", "studioTasks", "studioEdit"];
const groups: [McpScope[], string[]][] = [
  [["read"], [
    "getMeta", "getAccount", "getPreferences", "lookupUsers", "listLists", "getList", "getListChanges", "refresh", "listTemplates",
    "markListSeen", "getMyTasks", "search", "listSections", "listComments", "getPeople", "getNotifications", "getActivity", "getTrash",
    "listGameKeys", "getReports", "getConnection", "getMcpLimits", "getMcpActivity", "signOut", "requestActionApproval",
    "getActionApproval", "getStudioCommand", "cancelStudioCommand",
  ]],
  [["tasks"], ["createTask", "updateTask", "setTaskDone", "moveTask", "splitTask", "setTaskSection", "setPresence", "clearPresence"]],
  [["tasks", "lists"], ["undo"]],
  [["comments"], ["addComment", "deleteComment"]],
  [["lists"], ["createList", "importList", "updateList", "renameList", "setListArchived", "setListPlace", "duplicateList", "forgetList", "exportList"]],
  [["assign"], ["setTaskAssignees", "setAutoAssignees", "assignList", "unassignList"]],
  [["trash"], ["deleteTask", "restoreTask", "deleteList", "restoreList", "restoreTrash"]],
  [["delete"], ["deleteTrash", "emptyTrash"]],
  [["sharing"], ["openByCode", "rotateShareCode", "getShareCode", "addPerson", "setPersonRole", "removePerson", "leaveList"]],
  [["notifications"], ["markNotificationsRead", "deleteNotifications", "markLocalNoticesRead"]],
  [["reports", "studioEdit"], ["createGameKey"]],
  [["reports"], ["approveReport", "dismissReport", "revokeGameKey"]],
  [["files"], ["startUpload", "uploadPart", "cancelUpload"]],
  [["files", "lists"], ["pickFile"]],
  [studioAny, ["listStudioSessions", "getStudioState"]],
  [["studioView", "studioTasks"], ["getSelection", "scanTodos", "getTodoResults"]],
  [["studioView", "studioControl"], ["getDisplay"]],
  [["studioControl"], [
    "openTaskLink", "openTodo", "setDisplay", "setFolded", "setTaskExpanded", "setDrawerCollapsed", "setPanelOpen", "setPanelMode",
    "showView", "openList", "openTask", "openSettings", "setSidebarOpen", "setLabelFilter", "setNotificationTab", "selectNotifications",
    "openNotification", "openCommandBar", "focusComposer", "refreshStudio", "showHelp", "openPluginLink",
  ]],
  [["studioControl", "studioTasks"], ["selectTodos"]],
  [["studioTasks"], ["linkSelection", "prepareTaskFromSelection", "setTaskDraft", "submitTaskDraft", "clearTaskDraft", "setTodoReminder", "importTodos"]],
  [["studioEdit"], ["insertReportsModule"]],
  [["account"], ["updatePreferences", "listSessions", "revokeSession", "submitSupport", "startStudioLogin", "cancelStudioLogin", "signOutStudio"]],
];

export const toolScopes = new Map<string, McpScope[]>();
for (const [scopes, names] of groups) {
  for (const name of names) {
    if (toolScopes.has(name)) throw new Error(`Duplicate tool permission ${name}`);
    toolScopes.set(name, scopes);
  }
}

function requirements(name: string, base: McpScope[], args?: Record<string, any>): McpScope[][] {
  if (!args) return [base];
  const out = [base];
  if (["createTask", "updateTask"].includes(name) && args.assigneeIds !== undefined) out.push(["assign"]);
  if (name === "updateList" && args.autoAssignees !== undefined) out.push(["assign"]);
  if (name === "pickFile") out[0] = [args.kind === "import" ? "lists" : "files"];
  return out;
}

export function missingScopes(name: string, scopes: readonly string[], args?: Record<string, any>): McpScope[] {
  const base = toolScopes.get(name);
  if (!base) return ["read"];
  return requirements(name, base, args).filter((anyOf) => !anyOf.some((scope) => scopes.includes(scope))).map((anyOf) => anyOf[0]);
}

export function permits(name: string, scopes: readonly string[], args?: Record<string, any>) {
  return toolScopes.has(name) && missingScopes(name, scopes, args).length === 0;
}

export function requirePermission(name: string, scopes: readonly string[], args?: Record<string, any>) {
  const missing = missingScopes(name, scopes, args);
  if (missing.length) {
    throw new ApiError("forbidden", `This connection needs the ${missing.map((scope) => scopeLabels[scope]).join(" and ")} permission. Ask the user to turn it on in the CheckpointLTC plugin, under AI connections.`, { missingScopes: missing });
  }
}
