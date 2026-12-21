import type { Caller, Env } from "./env";
import { ApiError } from "./http";
import { hashKey } from "./crypto";

export interface Operation {
  key: string;
  kind: string;
  fingerprint: string;
}

function canonical(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(canonical);
  if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).sort(([a], [b]) => a.localeCompare(b)).map(([key, item]) => [key, canonical(item)]));
  return value;
}

export async function operationFor(request: Request, kind: string, body: unknown): Promise<Operation | undefined> {
  const key = request.headers.get("x-checkpoint-operation");
  if (key === null) return undefined;
  if (!/^[A-Za-z0-9:_-]{8,160}$/.test(key)) throw new ApiError("bad_request", "Invalid operation identifier.");
  return { key, kind, fingerprint: await hashKey(JSON.stringify(canonical(body))) };
}

export async function completedOperation(env: Env, caller: Caller, operation?: Operation): Promise<string | null> {
  if (!operation) return null;
  const found = await env.DB.prepare("SELECT kind, fingerprint, resource_id FROM business_operations WHERE user_id = ? AND operation_key = ?")
    .bind(caller.userId, operation.key).first<{ kind: string; fingerprint: string; resource_id: string }>();
  if (!found) return null;
  if (found.kind !== operation.kind || found.fingerprint !== operation.fingerprint) throw new ApiError("conflict", "This operation identifier was used for different content.");
  return found.resource_id;
}

export function recordOperation(env: Env, caller: Caller, operation: Operation, resourceId: string): D1PreparedStatement {
  return env.DB.prepare("INSERT INTO business_operations VALUES (?, ?, ?, ?, ?, ?)")
    .bind(caller.userId, operation.key, operation.kind, operation.fingerprint, resourceId, Date.now());
}
