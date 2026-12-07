import type { Caller, Env } from "../env";
import { ApiError, json, readBody } from "../http";
import { requireRole } from "../access";
import * as v from "../validate";
import { notificationsPayload } from "../notifications";
import { changesPayload, homePayload, readPresence, savePresence } from "./lists";

export async function poll(request: Request, env: Env, caller: Caller): Promise<Response> {
  const body = await readBody(request);
  const listId = body.listId === undefined || body.listId === null ? null : v.idText(body.listId, "listId");
  const since = body.since === undefined || body.since === null ? null : body.since;
  if (since !== null && (typeof since !== "number" || !Number.isSafeInteger(since) || since < 0)) {
    throw new ApiError("bad_request", "since must be a revision number.");
  }
  const spot =
    typeof body.presence !== "object" || body.presence === null
      ? null
      : readPresence(Array.isArray(body.presence) ? {} : (body.presence as Record<string, unknown>));

  let changes: Record<string, unknown> | null = null;
  if (listId) {
    try {
      if (since !== null) changes = await changesPayload(env, caller.userId, listId, since);
      else if (spot) await requireRole(env, listId, caller.userId, "viewer");
      if (spot) await savePresence(env, listId, caller.userId, spot);
    } catch (err) {
      if (!(err instanceof ApiError)) throw err;
      changes = { error: { code: err.code, message: err.message } };
    }
  }

  const [home, notifications] = await Promise.all([homePayload(env, caller), notificationsPayload(env, caller)]);
  return json({ home, notifications, changes });
}
