import type { Caller, Env } from "../env";
import { ApiError, json } from "../http";
import { resolveAccess } from "../access";
import { limits } from "../config";

// Only check what happened; do not create anything during recovery.
// A missing result can mean the original request is still running.
export async function operationStatus(_request: Request, env: Env, caller: Caller, key: string): Promise<Response> {
  try { key = decodeURIComponent(key); }
  catch { throw new ApiError("bad_request", "Invalid operation identifier."); }
  if (!/^[A-Za-z0-9:_-]{8,160}$/.test(key)) throw new ApiError("bad_request", "Invalid operation identifier.");
  const operation = await env.DB.prepare("SELECT kind, resource_id FROM business_operations WHERE user_id = ? AND operation_key = ?")
    .bind(caller.userId, key).first<{ kind: string; resource_id: string }>();
  if (!operation) return json({ state: "unknown" });
  if (operation.kind === "startUpload") {
    const upload = await env.DB.prepare("SELECT id,status,received,expires_at FROM uploads WHERE id = ? AND user_id = ?")
      .bind(operation.resource_id,caller.userId).first<{id:string;status:string;received:number;expires_at:number|null}>();
    if (!upload || !["pending","complete"].includes(upload.status) || upload.expires_at !== null && upload.expires_at <= Date.now()) return json({state:"unavailable",kind:operation.kind});
    return json({state:upload.status === "complete" ? "complete" : "pending",kind:operation.kind,uploadId:upload.id,received:upload.received});
  }
  if (operation.kind === "submitSupport") {
    const submission = await env.DB.prepare("SELECT id, status, created_at FROM submissions WHERE id = ? AND user_id = ?")
      .bind(operation.resource_id, caller.userId).first<{ id: string; status: string; created_at: number }>();
    if (!submission) return json({ state: "unavailable", kind: operation.kind });
    const state = submission.status === "sent" ? "complete" : submission.status === "failed" || submission.status === "prepared" && submission.created_at < Date.now()-limits.uploadLeaseMs ? "retryable" : "pending";
    return json({ state, kind: operation.kind, submissionId: submission.id, nextAllowedAt: submission.created_at+limits.submissionCooldownMs });
  }
  if (operation.kind === "createList" || operation.kind === "importList" || operation.kind.startsWith("duplicateList:")) {
    const access = await resolveAccess(env, operation.resource_id, caller.userId);
    const inScope = caller.listScope == null || (JSON.parse(caller.listScope) as string[]).includes(operation.resource_id);
    if (!access || !inScope) return json({ state: "unavailable", kind: operation.kind });
    return json({ state: "complete", kind: operation.kind, listId: access.list.id });
  }
  return json({ state: "unavailable" });
}
