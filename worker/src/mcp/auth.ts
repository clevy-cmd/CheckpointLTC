import type { Caller, Env } from "../env";
import { ApiError } from "../http";
import { hashKey } from "../crypto";
import { activeBan, blocksLogin } from "../sessions";
import { enforceLicence } from "../licence";
import { isPaid } from "../oauth";
import type { Connection, McpCaller } from "./types";
import { normalizeScopes } from "./permissions";

export async function connectionCaller(env: Env, connectionId: string): Promise<McpCaller> {
  const connection = await env.DB.prepare("SELECT * FROM mcp_connections WHERE id = ?").bind(connectionId).first<Connection>();
  const now = Date.now();
  if (!connection || connection.revoked_at || (connection.expires_at !== 0 && connection.expires_at <= now) || connection.paused) {
    throw new ApiError("unauthorized", "This AI connection is expired, paused or revoked.");
  }
  const banLevel = await activeBan(env, connection.user_id);
  if (blocksLogin(banLevel)) throw new ApiError("banned", "This account cannot sign in.");
  const user = await env.DB.prepare("SELECT user_id, roblox_refresh, licence_checked_at FROM users WHERE user_id = ?")
    .bind(connection.user_id).first<{ user_id: number; roblox_refresh: string | null; licence_checked_at: number | null }>();
  if (!user) throw new ApiError("unauthorized", "Sign in again.");
  if (isPaid(env)) await enforceLicence(env, user);
  if (now - connection.last_seen_at > 60_000) {
    await env.DB.prepare("UPDATE mcp_connections SET last_seen_at = ? WHERE id = ?").bind(now, connectionId).run();
  }
  connection.scopes = JSON.stringify(normalizeScopes(JSON.parse(connection.scopes)));
  return { userId: connection.user_id, sessionId: connectionId, banLevel, connection, listScope: connection.list_ids };
}

export async function keyCaller(env: Env, token: string): Promise<McpCaller | null> {
  if (!/^ltcm_[A-Za-z0-9_-]{43}$/.test(token)) return null;
  const row = await env.DB.prepare("SELECT id FROM mcp_connections WHERE key_hash = ?").bind(await hashKey(token)).first<{ id: string }>();
  if (!row) throw new ApiError("unauthorized", "This AI key is not valid.");
  return connectionCaller(env, row.id);
}

export function grantedScopes(caller: McpCaller) {
  return JSON.parse(caller.connection.scopes) as string[];
}

export function availableScopes(row: Connection) {
  return normalizeScopes(JSON.parse(row.available_scopes ?? row.scopes));
}

export function allowedList(caller: McpCaller, listId: string) {
  if (caller.connection.list_ids !== null && !(JSON.parse(caller.connection.list_ids) as string[]).includes(listId)) {
    throw new ApiError("not_found", "This record is unavailable.");
  }
}

export async function recordList(env: Env, kind: "items" | "comments" | "game_reports", id: string) {
  const row = await env.DB.prepare(`SELECT list_id FROM ${kind} WHERE id = ?`).bind(id).first<{ list_id: string }>();
  if (!row) throw new ApiError("not_found", "This record is unavailable.");
  return row.list_id;
}

export async function audit(env: Env, caller: Caller, connectionId: string | null, tool: string, result: string) {
  await env.DB.prepare("INSERT INTO mcp_audit VALUES (?, ?, ?, ?, ?, ?)")
    .bind(crypto.randomUUID(), caller.userId, connectionId, tool, result, Date.now()).run();
}

export function publicConnection(row: Connection) {
  return {
    connectionId: row.id, label: row.label, scopes: normalizeScopes(JSON.parse(row.scopes)), availableScopes: availableScopes(row),
    personal: row.key_hash !== null,
    listIds: row.list_ids === null ? null : JSON.parse(row.list_ids),
    createdAt: row.created_at, expiresAt: row.expires_at || null, lastUsedAt: row.last_seen_at,
    revoked: row.revoked_at !== null, paused: row.paused === 1,
  };
}
