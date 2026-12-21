import { z } from "zod";
import type { Caller, Env } from "../env";
import { ApiError, json, readBody } from "../http";
import { authenticate, enforceRateLimit } from "../auth";
import { hashKey, newId, randomToken } from "../crypto";
import { requireRole } from "../access";
import { unseal } from "../licence";
import { audit, availableScopes, connectionCaller, publicConnection } from "./auth";
import { coordinator, revoke, notifyConnectionRuntimes } from "./service";
import { accountBudgets, budgets, day, type Connection } from "./types";
import { authorizeTargets, tools } from "./tools";
import { isKnownScope, mcpScopes, normalizeScopes, permits } from "./permissions";
import { me } from "../routes/me";

const id = z.string().regex(/^[a-z0-9]{6,32}$/);
const signInCode = z.string().trim().toLowerCase().pipe(id);
const scopeList = z.array(z.string().max(20).refine((scope) => scope !== "offline_access" && isKnownScope(scope))).min(1).max(32).transform(normalizeScopes);
const listAccess = z.array(id).min(1).max(50).nullable();
const grants = z.object({
  label: z.string().trim().min(1).max(40), scopes: scopeList,
  listIds: listAccess,
  // Accepted for older clients only. Approved connections remain indefinite.
  expiresDays: z.number().int().min(1).max(90).optional().describe("Deprecated compatibility field; approved connections do not expire automatically."),
}).strict();

async function body<T extends z.ZodType>(request: Request, schema: T, maxBytes = 64 * 1024): Promise<z.infer<T>> {
  const result = schema.safeParse(await readBody(request, maxBytes));
  if (!result.success) throw new ApiError("bad_request", `Check these fields: ${[...new Set(result.error.issues.map((issue) => issue.path.join(".") || "request"))].join(", ")}.`);
  return result.data;
}

export async function createConnection(env: Env, caller: Caller, fields: z.infer<typeof grants>, keyHash: string | null, available: readonly string[] = mcpScopes) {
  if (!fields.scopes.includes("read")) throw new ApiError("bad_request", "Read access is required.");
  for (const listId of fields.listIds || []) await requireRole(env, listId, caller.userId, "viewer");
  const gate = await coordinator(env, caller.userId).take([{ key: "keys", label: "New AI connections", limit: 5, windowMs: day, amount: 1 }]);
  if (!gate.ok) throw new ApiError("rate_limited", "You can create five AI connections per day.", { retryAfterMs: gate.blocked.retryAfterMs });
  const connectionId = newId();
  const now = Date.now();
  const result = await env.DB.prepare(
    "INSERT INTO mcp_connections (id, user_id, key_hash, label, scopes, list_ids, created_at, expires_at, last_seen_at, revoked_at, paused, available_scopes) SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 0, ? WHERE (SELECT COUNT(*) FROM mcp_connections WHERE user_id = ? AND revoked_at IS NULL AND (expires_at = 0 OR expires_at > ?)) < 10",
  ).bind(connectionId, caller.userId, keyHash, fields.label, JSON.stringify([...new Set(fields.scopes)]), fields.listIds === null ? null : JSON.stringify([...new Set(fields.listIds)]), now, 0, now, JSON.stringify([...new Set(available)]), caller.userId, now).run();
  if (!result.meta.changes) throw new ApiError("limit_reached", "Revoke an old connection first. You can have ten active connections.");
  await audit(env, caller, connectionId, "createConnection", "succeeded");
  return connectionId;
}

export async function manage(request: Request, env: Env): Promise<Response> {
  const caller = await authenticate(request, env);
  const url = new URL(request.url);
  const path = url.pathname.slice("/v1/mcp".length);
  await enforceRateLimit(env.apiLimiter, String(caller.userId));
  const stream = /^\/runtimes\/([a-z0-9]{6,32})\/stream$/.exec(path);
  if (request.method === "GET" && stream) {
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") throw new ApiError("bad_request", "A WebSocket upgrade is required.");
    return coordinator(env, caller.userId).fetch(new Request("https://runtime.internal/stream", { headers: {
      upgrade: "websocket", "x-runtime-user": String(caller.userId), "x-runtime-id": stream[1], "x-runtime-session": caller.sessionId,
    } }));
  }
  if (request.method === "GET" && path === "/connections") {
    const rows = await env.DB.prepare("SELECT * FROM mcp_connections WHERE user_id = ? ORDER BY created_at DESC LIMIT 100").bind(caller.userId).all<Connection>();
    const accountSpecs = [...budgets("account").filter((entry) => !entry.key.includes(":")), ...accountBudgets()];
    const usage = await coordinator(env, caller.userId).inspectMany([...rows.results.map((row) => budgets(row.id)), accountSpecs]);
    const connections = rows.results.map((row, index) => ({ ...publicConnection(row), usage: usage[index] }));
    const approvals: never[] = [];
    const deliveries = (await env.DB.prepare("SELECT id AS secretRef, connection_id AS connectionId, expires_at AS expiresAt FROM mcp_deliveries WHERE user_id = ? AND expires_at > ?").bind(caller.userId, Date.now()).all()).results;
    const runtimes = (await env.DB.prepare("SELECT id AS studioSessionId, label, place_id AS placeId, paused, last_seen_at AS lastSeenAt FROM mcp_runtimes WHERE user_id = ?1 AND (last_seen_at > ?2 OR id IN (SELECT value FROM json_each(?3)))").bind(caller.userId, Date.now() - 60_000, JSON.stringify(await coordinator(env, caller.userId).liveRuntimes())).all()).results;
    const account = await (await me(request, env, caller)).json() as { usage: unknown };
    const queued = await env.DB.prepare("SELECT SUM(status = 'queued') AS queuedCommands, SUM(status = 'claimed') AS runningCommands FROM mcp_commands WHERE user_id = ? AND expires_at > ?").bind(caller.userId, Date.now()).first();
    return json({ connections, approvals, deliveries, runtimes, serverUrl: `${env.publicOrigin}/mcp`, environment: env.environmentName, accountUsage: usage.at(-1), storageLimits: (await import("../config")).limits, storageUsage: account.usage, activeConnections: rows.results.filter((row) => !row.revoked_at && (!row.expires_at || row.expires_at > Date.now())).length, activeConnectionLimit: 10, queueLimit: 20, queued, concurrency: await coordinator(env, caller.userId).concurrency(), serverTime: Date.now() });
  }
  if (request.method === "POST" && path === "/connections") {
    const fields = await body(request, grants);
    const key = `ltcm_${randomToken()}`;
    const connectionId = await createConnection(env, caller, fields, await hashKey(key));
    return json({ connectionId, key, expiresAt: null }, 201);
  }
  const connectionMatch = /^\/connections\/([a-z0-9]{6,32})$/.exec(path);
  if (connectionMatch) {
    const row = await env.DB.prepare("SELECT * FROM mcp_connections WHERE id = ? AND user_id = ? AND revoked_at IS NULL").bind(connectionMatch[1], caller.userId).first<Connection>();
    if (!row) throw new ApiError("not_found", "This record is unavailable.");
    if (request.method === "DELETE") {
      await revoke(env, caller.userId, connectionMatch[1]);
      return json({ revoked: true });
    }
    if (request.method === "PATCH") {
      const fields = await body(request, z.object({ paused: z.boolean().optional(), scopes: scopeList.optional(), listIds: listAccess.optional() }).strict());
      if (fields.scopes) {
        const available = availableScopes(row);
        if (!fields.scopes.includes("read")) throw new ApiError("bad_request", "Read access is required.");
        if (fields.scopes.some((scope) => !available.includes(scope))) throw new ApiError("bad_request", "Your AI app did not ask for that permission. Connect again from the app to add it.");
      }
      for (const listId of fields.listIds || []) await requireRole(env, listId, caller.userId, "viewer");
      const updates: [string, unknown][] = [];
      if (fields.paused !== undefined) updates.push(["paused", fields.paused ? 1 : 0]);
      if (fields.scopes) updates.push(["scopes", JSON.stringify([...new Set(fields.scopes)])]);
      if (fields.listIds !== undefined) updates.push(["list_ids", fields.listIds === null ? null : JSON.stringify([...new Set(fields.listIds)])]);
      if (!updates.length) throw new ApiError("bad_request", "Nothing to change.");
      await env.DB.prepare(`UPDATE mcp_connections SET ${updates.map(([column]) => `${column} = ?`).join(", ")} WHERE id = ? AND user_id = ?`).bind(...updates.map(([, value]) => value), row.id, caller.userId).run();
      if (fields.paused || fields.scopes || fields.listIds !== undefined) {
        await env.DB.prepare("UPDATE mcp_commands SET status = 'cancelled' WHERE connection_id = ? AND user_id = ? AND status = 'queued'").bind(row.id, caller.userId).run();
      }
      if (fields.scopes || fields.listIds !== undefined) await audit(env, caller, row.id, "updateConnection", "succeeded");
      await notifyConnectionRuntimes(env,caller.userId,row.id);
      const updated = await env.DB.prepare("SELECT * FROM mcp_connections WHERE id = ?").bind(row.id).first<Connection>();
      return json({ paused: updated!.paused === 1, connection: publicConnection(updated!) });
    }
  }
  const secretMatch = /^\/secrets\/([a-z0-9]{6,32})$/.exec(path);
  if (request.method === "POST" && secretMatch) {
    const row = await env.DB.prepare("DELETE FROM mcp_deliveries WHERE id = ? AND user_id = ? AND expires_at > ? RETURNING secret").bind(secretMatch[1], caller.userId, Date.now()).first<{ secret: string }>();
    if (!row) throw new ApiError("not_found", "This secret is unavailable.");
    return json({ key: await unseal(env, row.secret) });
  }
  if (request.method === "POST" && path === "/runtimes") {
    const fields = await body(request, z.object({ placeId: z.number().int().nonnegative(), label: z.string().max(60), version: z.string().max(20) }).strict());
    const runtimeId = newId();
    await env.DB.prepare("INSERT INTO mcp_runtimes VALUES (?, ?, ?, ?, ?, ?, ?, 1)").bind(runtimeId, caller.userId, caller.sessionId, fields.placeId, fields.label, fields.version, Date.now()).run();
    return json({ studioSessionId: runtimeId, paused: true }, 201);
  }
  const runtimeMatch = /^\/runtimes\/([a-z0-9]{6,32})(\/poll|\/pair|\/finish)?$/.exec(path);
  if (request.method === "POST" && runtimeMatch) {
    const runtimeId = runtimeMatch[1];
    const runtime = await env.DB.prepare("SELECT * FROM mcp_runtimes WHERE id = ? AND user_id = ? AND session_id = ?").bind(runtimeId, caller.userId, caller.sessionId).first<{ place_id: number; paused: number }>();
    if (!runtime) throw new ApiError("not_found", "This runtime is unavailable.");
    if (runtimeMatch[2] === "/pair") {
      const fields = await body(request, z.object({ connectionId: id }).strict());
      const connection = await connectionCaller(env, fields.connectionId);
      if (connection.userId !== caller.userId) throw new ApiError("not_found", "This record is unavailable.");
      await env.DB.batch([
        env.DB.prepare("INSERT OR IGNORE INTO mcp_pairings VALUES (?, ?)").bind(fields.connectionId, runtimeId),
        env.DB.prepare("UPDATE mcp_runtimes SET paused = 0 WHERE id = ?").bind(runtimeId),
      ]);
      await coordinator(env, caller.userId).hintRuntime(runtimeId);
      return json({ paired: true });
    }
    if (!runtimeMatch[2]) {
      const fields = await body(request, z.object({ paused: z.boolean() }).strict());
      await env.DB.prepare("UPDATE mcp_runtimes SET paused = ? WHERE id = ?").bind(fields.paused ? 1 : 0, runtimeId).run();
      if (fields.paused) await env.DB.prepare("UPDATE mcp_commands SET status = 'cancelled' WHERE runtime_id = ? AND status = 'queued'").bind(runtimeId).run();
      await coordinator(env, caller.userId).hintRuntime(runtimeId);
      return json({ paused: fields.paused });
    }
    if (runtimeMatch[2] === "/finish") {
      const fields = await body(request, z.object({ commandId: id, result: z.unknown(), succeeded: z.boolean() }).strict(), 1600 * 1024);
      const result = await env.DB.prepare("UPDATE mcp_commands SET status = ?, result = ? WHERE id = ? AND runtime_id = ? AND user_id = ? AND status IN ('claimed','unknown')")
        .bind(fields.succeeded ? "succeeded" : "failed", JSON.stringify(fields.result), fields.commandId, runtimeId, caller.userId).run();
      if (!result.meta.changes) {
        const previous = await env.DB.prepare("SELECT status FROM mcp_commands WHERE id = ? AND runtime_id = ? AND user_id = ?")
          .bind(fields.commandId, runtimeId, caller.userId).first<{ status: string }>();
        if (previous?.status !== "succeeded" && previous?.status !== "failed") throw new ApiError("not_found", "This command is unavailable.");
      }
      return json({ finished: true });
    }
    const fields = await body(request, z.object({ placeId: z.number().int().nonnegative() }).strict());
    if (fields.placeId !== runtime.place_id) {
      await env.DB.prepare("UPDATE mcp_runtimes SET paused = 1 WHERE id = ?").bind(runtimeId).run();
      throw new ApiError("conflict", "The Studio place changed. Register and pair this runtime again.");
    }
    const activePair = runtime.paused ? null : await env.DB.prepare(`SELECT 1 AS ok FROM mcp_pairings p JOIN mcp_connections c ON c.id = p.connection_id
      WHERE p.runtime_id = ? AND c.user_id = ? AND c.revoked_at IS NULL AND c.paused = 0 AND (c.expires_at = 0 OR c.expires_at > ?) LIMIT 1`)
      .bind(runtimeId,caller.userId,Date.now()).first();
    if (runtime.paused || !activePair) return json({command:null,paused:true});
    const gate = await coordinator(env, caller.userId).take([{ key: "polls", label: "Studio polling", limit: 120, windowMs: 60_000, amount: 1 }]);
    if (!gate.ok) throw new ApiError("rate_limited", "Studio polling limit reached.");
    await env.DB.batch([
      env.DB.prepare("UPDATE mcp_runtimes SET last_seen_at = ? WHERE id = ?").bind(Date.now(), runtimeId),
      env.DB.prepare("UPDATE mcp_commands SET status = 'expired' WHERE runtime_id = ? AND status = 'queued' AND expires_at <= ?").bind(runtimeId, Date.now()),
      env.DB.prepare("UPDATE mcp_commands SET status = 'unknown', result = NULL WHERE runtime_id = ? AND status = 'claimed' AND expires_at < ?").bind(runtimeId, Date.now() - 60_000),
    ]);
    if (runtime.paused) return json({ command: null, paused: true });
    const command = await env.DB.prepare("SELECT * FROM mcp_commands WHERE runtime_id = ? AND user_id = ? AND status = 'queued' AND expires_at > ? AND NOT EXISTS (SELECT 1 FROM mcp_commands WHERE runtime_id = ? AND status = 'claimed') ORDER BY created_at LIMIT 1")
      .bind(runtimeId, caller.userId, Date.now(), runtimeId).first<{ id: string; connection_id: string; tool: string; arguments: string; place_id: number }>();
    if (!command) return json({ command: null, paused: false });
    const connection = await connectionCaller(env, command.connection_id);
    const tool = tools.find((entry) => entry.name === command.tool)!;
    if (tool.write && env.mcpWritesEnabled !== "true") {
      await env.DB.prepare("UPDATE mcp_commands SET status = 'cancelled' WHERE id = ? AND status = 'queued'").bind(command.id).run();
      return json({ command: null, paused: false });
    }
    const commandArgs = JSON.parse(command.arguments);
    const commandScopes = JSON.parse(connection.connection.scopes) as string[];
    if (!permits(tool.name, commandScopes, commandArgs)) {
      await env.DB.prepare("UPDATE mcp_commands SET status = 'cancelled' WHERE id = ? AND status = 'queued'").bind(command.id).run();
      return json({ command: null, paused: false });
    }
    await authorizeTargets(env, connection, tool, commandArgs);
    const claimed = await env.DB.prepare("UPDATE mcp_commands SET status = 'claimed' WHERE id = ? AND status = 'queued' AND NOT EXISTS (SELECT 1 FROM mcp_commands WHERE runtime_id = ? AND status = 'claimed') RETURNING id")
      .bind(command.id, runtimeId).first();
    return json({ command: claimed ? { commandId: command.id, tool: command.tool, arguments: JSON.parse(command.arguments), placeId: command.place_id, scopes: commandScopes, allowedListIds: connection.connection.list_ids === null ? null : JSON.parse(connection.connection.list_ids) } : null, paused: false });
  }
  if (request.method === "POST" && path === "/authorizations/inspect") {
    const fields = await body(request, z.object({ code: signInCode }).strict());
    const row = await env.DB.prepare("SELECT id, client_label, auth_request FROM mcp_authorizations WHERE id = ? AND connection_id IS NULL AND expires_at > ?").bind(fields.code, Date.now()).first<{ client_label: string; auth_request: string }>();
    if (!row) throw new ApiError("not_found", "This sign in request is unavailable.");
    const authRequest = JSON.parse(row.auth_request);
    const client = await env.OAUTH_PROVIDER?.lookupClient(authRequest.clientId);
    return json({ code: fields.code, clientLabel: row.client_label, clientName: client?.clientName || row.client_label, scopes: normalizeScopes(authRequest.scope || []), redirectUri: authRequest.redirectUri });
  }
  if (request.method === "POST" && path === "/authorizations/approve") {
    const fields = await body(request, z.object({ code: signInCode, grant: grants }).strict());
    const row = await env.DB.prepare("SELECT auth_request FROM mcp_authorizations WHERE id = ? AND connection_id IS NULL AND expires_at > ?").bind(fields.code, Date.now()).first<{ auth_request: string }>();
    if (!row || !env.OAUTH_PROVIDER) throw new ApiError("not_found", "This sign in request is unavailable.");
    const authRequest = JSON.parse(row.auth_request);
    const requested = normalizeScopes(authRequest.scope || []) as string[];
    if (fields.grant.scopes.some((scope) => !requested.includes(scope))) throw new ApiError("bad_request", "Only requested permissions can be granted.");
    const connectionId = await createConnection(env, caller, fields.grant, null, requested);
    const claim = await env.DB.prepare("UPDATE mcp_authorizations SET connection_id = ? WHERE id = ? AND connection_id IS NULL RETURNING id").bind(connectionId, fields.code).first();
    if (!claim) { await revoke(env, caller.userId, connectionId); throw new ApiError("conflict", "This request was already handled."); }
    const result = await env.OAUTH_PROVIDER.completeAuthorization({ request: authRequest, userId: String(caller.userId), metadata: { connectionId }, scope: [...requested, ...((authRequest.scope || []).includes("offline_access") ? ["offline_access"] : [])], props: { connectionId }, revokeExistingGrants: false });
    await env.DB.prepare("UPDATE mcp_authorizations SET redirect_to = ? WHERE id = ?").bind(result.redirectTo, fields.code).run();
    return json({ approved: true, connectionId });
  }
  throw new ApiError("not_found", "Unknown endpoint.");
}
