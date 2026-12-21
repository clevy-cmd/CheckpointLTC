import { z } from "zod";
import type { Env } from "../env";
import { ApiError, databaseError } from "../http";
import { hashKey, newId } from "../crypto";
import { downloadExport } from "../routes/lists";
import { limits } from "../config";
import { me } from "../routes/me";
import { seal } from "../licence";
import { audit, connectionCaller, grantedScopes, publicConnection } from "./auth";
import { requirePermission } from "./permissions";
import { authorizeTargets, define, payload, tools, type Args, type Tool } from "./tools";
import { accountBudgets, budgets, day, type McpCaller } from "./types";
import { cleanUnusedClients } from "./OAuthStore";

const id = z.string().regex(/^[a-z0-9]{6,32}$/);
const text = z.string().max(240);
const draftLink = z.object({ kind: z.enum(["script", "instance"]), path: z.string().max(400), guid: z.string().max(64).optional(), line: z.number().int().positive().optional(), placeId: z.number().int().positive().optional() }).strict();
const studioFields = { studioSessionId: id, listId: id.optional() };
const studioShapes: Record<string, z.ZodRawShape> = {
  getStudioState: {}, getSelection: {}, linkSelection: { itemId: id, selectionToken: z.string().regex(/^[a-f0-9]{32}$/), selectionPath: z.string().max(2048) }, openTaskLink: { itemId: id },
  prepareTaskFromSelection: { listId: id, selectionToken: z.string().regex(/^[a-f0-9]{32}$/), selectionPath: z.string().max(2048) }, setTaskDraft: { listId: id, text }, submitTaskDraft: { listId: id, text, link: draftLink.optional() }, clearTaskDraft: {},
  scanTodos: {}, getTodoResults: {}, selectTodos: { indices: z.array(z.number().int().min(1).max(500)).max(500), selected: z.boolean() },
  setTodoReminder: { days: z.union([z.literal(0), z.literal(1), z.literal(3), z.literal(7)]) }, importTodos: { listId: id, todos: z.array(z.object({ path: z.string().max(400), line: z.number().int().positive(), text }).strict()).min(1).max(20), days: z.union([z.literal(0), z.literal(1), z.literal(3), z.literal(7)]) }, openTodo: { index: z.number().int().min(1).max(500) },
  insertReportsModule: { secretRef: id }, getDisplay: {},
  setDisplay: { taskLines: z.union([z.literal(0), z.literal(1), z.literal(2), z.literal(3), z.literal(5)]) },
  setFolded: { keys: z.array(z.string().max(150)).max(400), folded: z.boolean() },
  setTaskExpanded: { itemId: id, expanded: z.boolean() }, setDrawerCollapsed: { collapsed: z.boolean() },
  setPanelOpen: { open: z.boolean() }, setPanelMode: { mode: z.enum(["dock", "float"]) },
  showView: { view: z.enum(["list", "myTasks", "notifications", "search", "trash", "settings", "people", "inbox", "todo", "activity", "empty"]) },
  openList: { listId: id }, openTask: { listId: id, itemId: id }, openSettings: { tab: z.enum(["preferences", "hints", "plan", "support", "devices", "ai"]).optional() },
  setSidebarOpen: { open: z.boolean() }, setLabelFilter: { label: z.enum(["Scripting", "UI", "VFX", "Bug"]).nullable() },
  setNotificationTab: { tab: z.enum(["fix", "due", "mentions", "shared", "updates"]) },
  selectNotifications: { keys: z.array(z.string().max(120)).max(100), selected: z.boolean() },
  openNotification: { notificationId: z.number().int().positive() }, markLocalNoticesRead: { keys: z.array(z.string().max(120)).max(100) },
  openCommandBar: {}, focusComposer: {}, refreshStudio: {}, showHelp: { page: z.enum(["tour", "whatsNew"]) },
  openPluginLink: { page: z.enum(["guide", "updates", "privacy", "terms", "store"]) },
  pickFile: { kind: z.enum(["import", "attachment"]) }, startStudioLogin: {}, cancelStudioLogin: {}, signOutStudio: {},
};

for (const [name, shape] of Object.entries(studioShapes)) {
  define(name, `Run ${name} in the explicitly paired Studio runtime. Requires the open plugin.${["linkSelection", "prepareTaskFromSelection"].includes(name) ? " Read getSelection first and supply its current selectionToken and path as selectionPath. Changed selections invalidate the action." : ""}`, { ...studioFields, ...shape }, {
    studio: true, write: !["getStudioState", "getSelection", "getTodoResults", "getDisplay"].includes(name),
    destructive: ["insertReportsModule", "linkSelection", "prepareTaskFromSelection", "setTaskDraft", "clearTaskDraft", "signOutStudio"].includes(name),
  });
}
define("listStudioSessions", "List your paired live Studio runtimes.", {});
define("getStudioCommand", "Read the status of your own Studio command.", { commandId: id });
define("cancelStudioCommand", "Cancel your own unclaimed Studio command. Committed changes cannot be cancelled.", { commandId: id });
define("getConnection", "Read this connection's identity, permissions and expiry.", {});
define("getMcpLimits", "Read all effective limits, current use, remaining allowance and reset times.", {});
define("getMcpActivity", "Read recent action metadata for this connection without private content.", {});
define("signOut", "Revoke this AI connection immediately.", {});
export function coordinator(env: Env, userId: number) {
  if (!env.MCP_COORDINATOR) throw new ApiError("unavailable", "AI limits are not configured.");
  return env.MCP_COORDINATOR.getByName(String(userId));
}

function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value && typeof value === "object") return `{${Object.entries(value).sort(([a], [b]) => a.localeCompare(b)).map(([key, val]) => `${JSON.stringify(key)}:${canonical(val)}`).join(",")}}`;
  return JSON.stringify(value);
}

async function sanitize(env: Env, caller: McpCaller, tool: Tool, data: any, args: Args): Promise<unknown> {
  const allow = (listId: string) => caller.connection.list_ids === null || (JSON.parse(caller.connection.list_ids) as string[]).includes(listId);
  const walk = (value: any, field = ""): any => {
    if (Array.isArray(value)) return value.filter((entry) => !entry || typeof entry !== "object" || !(entry.listId || entry.list_id || ["mine", "assigned", "opened", "lists"].includes(field)) || allow(entry.listId || entry.list_id || entry.id)).map((entry) => walk(entry));
    if (!value || typeof value !== "object") return value;
    return Object.fromEntries(Object.entries(value).filter(([key]) => !["key", "keyHash", "key_hash", "shareCode", "share_code", "url", "token", "secret", "roblox_refresh"].includes(key)).map(([key, val]) => [key, walk(val, key)]));
  };
  if (tool.name === "exportList" && typeof data.url === "string") {
    const token = data.url.split("/").pop()!;
    const response = await downloadExport(new Request(`${env.publicOrigin}/export/${token}`), env, token);
    if (!response.ok) throw new ApiError("unavailable", "The export could not be read.");
    return { content: await response.text(), expiresAt: data.expiresAt };
  }
  if (tool.name === "createGameKey") {
    if (!env.TOKEN_KEY) throw new ApiError("unavailable", "Secret delivery is not configured.");
    const secretRef = newId();
    await env.DB.prepare("INSERT INTO mcp_deliveries VALUES (?, ?, ?, ?, ?)")
      .bind(secretRef, caller.userId, caller.connection.id, await seal(env, data.key), Date.now() + 600_000).run();
    return { secretRef, message: "The user can reveal the key once in the CheckpointLTC plugin, under AI connections." };
  }
  if (tool.name === "getShareCode" || tool.name === "rotateShareCode") return { shareCode: data.list?.shareCode };
  if (tool.name === "listSections") return { sections: [...new Set((data.items || []).map((item: any) => item.section).filter(Boolean))] };
  if (tool.name === "getPeople") return { owner: data.list?.owner, members: data.members, assignments: data.assignments };
  if (tool.name === "getAccount" && caller.connection.list_ids !== null) {
    data.usage.lists = data.usage.lists.filter((entry: any) => allow(entry.id));
    data.usage.listsOwned = data.usage.lists.length;
  }
  if (tool.name === "search") return walk(data);
  if (tool.name === "getMyTasks") {
    const resultLimit = limits.myTasksMaxResults;
    const mayHaveMore = (data.items?.length || 0) >= resultLimit;
    return { ...walk(data), resultLimit, mayHaveMore, nextOffset: mayHaveMore ? (args.offset || 0) + resultLimit : null };
  }
  return walk(data);
}

async function queueStudio(env: Env, caller: McpCaller, tool: Tool, args: Args) {
  const runtime = await env.DB.prepare(
    "SELECT r.* FROM mcp_runtimes r JOIN mcp_pairings p ON p.runtime_id = r.id JOIN sessions s ON s.id = r.session_id WHERE r.id = ? AND r.user_id = ? AND p.connection_id = ? AND r.paused = 0",
  ).bind(args.studioSessionId, caller.userId, caller.connection.id).first<{ id: string; place_id: number; session_id: string; last_seen_at: number }>();
  if (!runtime) throw new ApiError("unavailable", "The paired Studio session is disconnected or paused.");
  if (runtime.last_seen_at <= Date.now() - 15_000 && !await coordinator(env, caller.userId).runtimeOnline(runtime.id, runtime.session_id)) {
    throw new ApiError("unavailable", "The paired Studio session is disconnected or paused.");
  }
  const commandId = newId();
  const now = Date.now();
  const result = await env.DB.prepare(
    "INSERT INTO mcp_commands SELECT ?, ?, ?, ?, ?, ?, ?, 'queued', NULL, ?, ?, ? WHERE (SELECT COUNT(*) FROM mcp_commands WHERE user_id = ? AND status = 'queued' AND expires_at > ?) < 20",
  ).bind(commandId, caller.userId, caller.connection.id, runtime.id, runtime.place_id, tool.name, JSON.stringify(payload(args, ["studioSessionId"])), now, now + 60_000, args.requestId || commandId, caller.userId, now).run();
  if (!result.meta.changes) throw new ApiError("rate_limited", "Your Studio command queue is full.");
  // Save the command before sending hints. Reconnecting checks the queue again.
  await coordinator(env, caller.userId).hintRuntime(runtime.id).catch(() => undefined);
  return { commandId, status: "queued", expiresAt: now + 60_000 };
}

export async function invoke(env: Env, caller: McpCaller, name: string, raw: unknown): Promise<unknown> {
  const tokenScopes = JSON.parse(caller.connection.scopes) as string[];
  caller = await connectionCaller(env, caller.connection.id);
  caller.connection.scopes = JSON.stringify((JSON.parse(caller.connection.scopes) as string[]).filter((scope) => tokenScopes.includes(scope)));
  const tool = tools.find((entry) => entry.name === name);
  if (!tool) throw new ApiError("not_found", "Unknown tool.");
  const parsed = tool.schema.safeParse(raw);
  if (!parsed.success) throw new ApiError("bad_request", "Arguments do not match this tool's schema.");
  const args: Args = parsed.data;
  requirePermission(tool.name, grantedScopes(caller), args);
  if (tool.write && env.mcpWritesEnabled !== "true") throw new ApiError("forbidden", "AI writes are paused by the operator.");
  if (tool.write && !args.requestId) throw new ApiError("bad_request", "Supply a unique requestId to protect this action from duplicate retries.");
  await authorizeTargets(env, caller, tool, args);
  if (["getConnection", "getMcpLimits", "getMcpActivity", "listStudioSessions", "getStudioCommand", "cancelStudioCommand"].includes(name)) {
    const control = await coordinator(env, caller.userId).take([{ key: "control", label: "AI status", limit: 120, windowMs: 60_000, amount: 1 }]);
    if (!control.ok) throw new ApiError("rate_limited", "AI status request limit reached.", { retryAfterMs: control.blocked.retryAfterMs });
  }
  if (name === "getConnection") return publicConnection(caller.connection);
  if (name === "getMcpLimits") {
    const account = await (await me(new Request(env.publicOrigin), env, caller)).json() as { usage: unknown };
    const counts = await env.DB.prepare("SELECT (SELECT COUNT(*) FROM mcp_connections WHERE user_id = ?1 AND revoked_at IS NULL AND (expires_at = 0 OR expires_at > ?2)) AS connections, (SELECT COUNT(*) FROM lists WHERE owner_id = ?1 AND deleted_at IS NULL) AS listsOwned, (SELECT COUNT(*) FROM mcp_commands WHERE user_id = ?1 AND status = 'queued' AND expires_at > ?2) AS queuedCommands").bind(caller.userId, Date.now()).first();
    return { limits: await coordinator(env, caller.userId).inspect([...budgets(caller.connection.id), ...accountBudgets()]), storageLimits: limits, storageUsage: account.usage, counts, activeConnectionLimit: 10, queueLimit: 20, concurrency: await coordinator(env, caller.userId).concurrency(caller.connection.id), serverTime: Date.now() };
  }
  if (name === "signOut") {
    await revoke(env, caller.userId, caller.connection.id);
    return { signedOut: true };
  }
  if (name === "getMcpActivity") return { events: (await env.DB.prepare("SELECT tool, result, created_at AS createdAt FROM mcp_audit WHERE user_id = ? AND connection_id = ? ORDER BY created_at DESC LIMIT 100").bind(caller.userId, caller.connection.id).all()).results };
  if (name === "listStudioSessions") return { sessions: (await env.DB.prepare("SELECT r.id AS studioSessionId, r.label, r.place_id AS placeId, r.version, r.last_seen_at AS lastSeenAt, r.paused FROM mcp_runtimes r JOIN mcp_pairings p ON r.id = p.runtime_id WHERE p.connection_id = ? AND r.user_id = ?").bind(caller.connection.id, caller.userId).all()).results };
  if (["getStudioCommand", "cancelStudioCommand"].includes(name)) {
    if (name === "cancelStudioCommand") await env.DB.prepare("UPDATE mcp_commands SET status = 'cancelled' WHERE id = ? AND user_id = ? AND connection_id = ? AND status = 'queued'").bind(args.commandId, caller.userId, caller.connection.id).run();
    const row = await env.DB.prepare("SELECT id AS commandId, status, result, expires_at AS expiresAt FROM mcp_commands WHERE id = ? AND user_id = ? AND connection_id = ?").bind(args.commandId, caller.userId, caller.connection.id).first<{ result: string | null }>();
    if (!row) throw new ApiError("not_found", "This record is unavailable.");
    return { ...row, result: row.result ? JSON.parse(row.result) : null };
  }
  if (name === "createGameKey" && !env.TOKEN_KEY) throw new ApiError("unavailable", "Secret delivery is not configured.");
  const receiptFingerprint = await hashKey(canonical({ name, args: payload(args) }));
  let recoveringCommitted = false;
  if (tool.write) {
    const existing = await env.DB.prepare("SELECT fingerprint, status, result FROM mcp_receipts WHERE connection_id = ? AND receipt = ?").bind(caller.connection.id, args.requestId).first<{ fingerprint: string; status: string; result: string | null }>();
    if (existing) {
      if (existing.fingerprint !== receiptFingerprint) throw new ApiError("conflict", "This requestId was used for different arguments.");
      if (existing.result) return JSON.parse(existing.result);
      if (["createList", "importList", "duplicateList"].includes(name)) {
        const saved = await env.DB.prepare("SELECT resource_id FROM business_operations WHERE user_id = ? AND operation_key = ?")
          .bind(caller.userId, `mcp:${caller.connection.id}:${await hashKey(args.requestId)}`).first();
        recoveringCommitted = Boolean(saved);
      }
      if (!recoveringCommitted) throw new ApiError("conflict", "This action is executing or its outcome is uncertain. Do not repeat it with a different requestId.");
    }
  }
  let records = tool.write ? Math.max(1, (args.items?.length || 0) + (args.lists?.length || 0) + (args.ids?.length || 0), args.parts?.length || 0) : 0;
  if (["duplicateList", "importList", "emptyTrash", "importTodos"].includes(name)) records = 500;
  const gate = await coordinator(env, caller.userId).take(budgets(caller.connection.id, tool.heavy, records), caller.connection.id);
  if (!gate.ok) throw new ApiError("rate_limited", `${gate.blocked.label} limit reached.`, { retryAfterMs: gate.blocked.retryAfterMs });
  try {
    if (tool.write && !recoveringCommitted) {
      const inserted = await env.DB.prepare("INSERT OR IGNORE INTO mcp_receipts VALUES (?, ?, ?, 'executing', NULL, ?)").bind(caller.connection.id, args.requestId, receiptFingerprint, Date.now()).run();
      if (!inserted.meta.changes) throw new ApiError("conflict", "This action is already executing.");
    }
    caller = await connectionCaller(env, caller.connection.id);
    caller.connection.scopes = JSON.stringify((JSON.parse(caller.connection.scopes) as string[]).filter((scope) => tokenScopes.includes(scope)));
    requirePermission(tool.name, grantedScopes(caller), args);
    await authorizeTargets(env, caller, tool, args);
    args.actingUserId = caller.userId;
    const result = tool.studio ? await queueStudio(env, caller, tool, args) : await sanitize(env, caller, tool, await tool.run!(args, env, caller), args);
    if (["createList", "importList", "duplicateList"].includes(name) && caller.connection.list_ids !== null && (result as any)?.list?.id) {
      const createdId = (result as any).list.id;
      await env.DB.prepare(`UPDATE mcp_connections SET list_ids = CASE
        WHEN list_ids IS NULL THEN NULL
        WHEN EXISTS (SELECT 1 FROM json_each(list_ids) WHERE value = ?1) THEN list_ids
        ELSE json_insert(list_ids, '$[#]', ?1) END WHERE id = ?2 AND revoked_at IS NULL`)
        .bind(createdId, caller.connection.id).run();
    }
    if (tool.write) await env.DB.prepare("UPDATE mcp_receipts SET status = 'succeeded', result = ? WHERE connection_id = ? AND receipt = ?").bind(JSON.stringify(result), caller.connection.id, args.requestId).run();
    await audit(env, caller, caller.connection.id, name, "succeeded");
    return result;
  } catch (error) {
    const known = databaseError(error);
    await audit(env, caller, caller.connection.id, name, known?.code ?? "internal");
    throw known ?? error;
  } finally {
    if (gate.lease) await coordinator(env, caller.userId).release(gate.lease);
  }
}

export async function notifyConnectionRuntimes(env: Env, userId: number, connectionId: string) {
  const runtimes = await env.DB.prepare("SELECT r.id FROM mcp_pairings p JOIN mcp_runtimes r ON r.id = p.runtime_id WHERE p.connection_id = ? AND r.user_id = ?")
    .bind(connectionId,userId).all<{id:string}>();
  await Promise.all(runtimes.results.map(row => coordinator(env,userId).hintRuntime(row.id).catch(() => undefined)));
}

export async function revoke(env: Env, userId: number, connectionId: string) {
  await env.DB.batch([
    env.DB.prepare("UPDATE mcp_connections SET revoked_at = ? WHERE id = ? AND user_id = ?").bind(Date.now(), connectionId, userId),
    env.DB.prepare("UPDATE mcp_commands SET status = 'cancelled' WHERE connection_id = ? AND user_id = ? AND status = 'queued'").bind(connectionId, userId),
    env.DB.prepare("UPDATE mcp_approvals SET status = 'denied' WHERE connection_id = ? AND user_id = ? AND status IN ('pending', 'approved')").bind(connectionId, userId),
  ]);
  await notifyConnectionRuntimes(env,userId,connectionId);
}

export async function cleanMcp(env: Env) {
  const now = Date.now();
  await env.DB.batch([
    env.DB.prepare("UPDATE mcp_oauth_state SET value = NULL, metadata = NULL, expires_at = NULL WHERE expires_at < ?").bind(now),
    env.DB.prepare("DELETE FROM mcp_audit WHERE created_at < ?").bind(now - 90 * day),
    env.DB.prepare("UPDATE mcp_commands SET result = NULL WHERE created_at < ? AND result IS NOT NULL").bind(now - 60 * 60_000),
    env.DB.prepare("DELETE FROM mcp_commands WHERE created_at < ?").bind(now - day),
    env.DB.prepare("DELETE FROM mcp_runtimes WHERE last_seen_at < ?").bind(now - day),
    env.DB.prepare("DELETE FROM mcp_receipts WHERE created_at < ?").bind(now - day),
    env.DB.prepare("DELETE FROM mcp_deliveries WHERE expires_at < ?").bind(now),
    env.DB.prepare("DELETE FROM mcp_authorizations WHERE expires_at < ?").bind(now),
    env.DB.prepare("DELETE FROM mcp_approvals WHERE expires_at < ?").bind(now),
  ]);
  await cleanUnusedClients(env);
}
