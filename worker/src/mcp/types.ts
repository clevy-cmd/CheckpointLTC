import type { Caller } from "../env";

export { mcpScopes, type McpScope } from "./permissions";

export interface Connection {
  id: string;
  user_id: number;
  key_hash: string | null;
  label: string;
  scopes: string;
  list_ids: string | null;
  created_at: number;
  expires_at: number;
  last_seen_at: number;
  revoked_at: number | null;
  paused: number;
  available_scopes: string | null;
}

export interface McpCaller extends Caller {
  connection: Connection;
}

export interface Budget {
  key: string;
  label: string;
  limit: number;
  windowMs: number;
  amount: number;
}

export const minute = 60_000;
export const day = 86_400_000;

export function accountBudgets(): Budget[] {
  return [
    { key: "keys", label: "New AI connections", limit: 5, windowMs: day, amount: 0 },
    { key: "polls", label: "Studio polling", limit: 120, windowMs: minute, amount: 0 },
    { key: "control", label: "AI status and approvals", limit: 120, windowMs: minute, amount: 0 },
  ];
}

export function budgets(connectionId: string, heavy = false, records = 0): Budget[] {
  return [
    { key: `connection:${connectionId}`, label: "This connection", limit: 60, windowMs: minute, amount: 1 },
    { key: "mcp", label: "All AI connections", limit: 90, windowMs: minute, amount: 1 },
    { key: "shared", label: "Plugin and AI operations", limit: 120, windowMs: minute, amount: 1 },
    { key: "daily", label: "Daily AI calls", limit: 10_000, windowMs: day, amount: 1 },
    { key: `burst:${connectionId}`, label: "Connection burst", limit: 10, windowMs: 1000, amount: 1 },
    { key: "heavy", label: "Heavy operations", limit: 10, windowMs: minute, amount: heavy ? 1 : 0 },
    { key: "records", label: "Records changed", limit: 600, windowMs: minute, amount: records },
  ];
}
