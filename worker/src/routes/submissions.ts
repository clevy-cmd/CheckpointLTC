import type { BanLevel, Caller, Env } from "../env";
import { ApiError, json, readBody } from "../http";
import { newId, randomToken, hashKey } from "../crypto";
import { limits, uploadTypes } from "../config";
import * as v from "../validate";
import { assemble, fileKey, requireUploadsAllowed, type UploadRow } from "./uploads";
import { moderateImage, moderateText, moderateVideo, type Verdict } from "../moderation";
import { discordReady, postSubmission, reviewAlert, type SubmissionKind } from "../discord";
import { usersById } from "../users";
import { endAllSessions } from "../sessions";
import { completedOperation, operationFor, recordOperation } from "../operations";

export async function cooldowns(env: Env, userId: number): Promise<Record<SubmissionKind, number>> {
  const rows = await env.DB.prepare(
    "SELECT kind, MAX(created_at) AS last FROM submissions WHERE user_id = ? AND status <> 'failed' AND created_at > ? GROUP BY kind",
  )
    .bind(userId, Date.now() - limits.submissionCooldownMs)
    .all<{ kind: SubmissionKind; last: number }>();
  const out: Record<SubmissionKind, number> = { bug: 0, feedback: 0 };
  for (const r of rows.results) out[r.kind] = r.last + limits.submissionCooldownMs;
  return out;
}

const rank: Record<BanLevel, number> = { upload: 1, full: 2, illegal: 3 };

export function banStatements(env: Env, userId: number, level: BanLevel, reason: string, uploadId: string | null): D1PreparedStatement[] {
  const now = Date.now();
  return [
    env.DB.prepare(`INSERT INTO strikes (user_id, upload_id, level, reason, created_at)
      SELECT ?1, ?2, ?3, ?4, ?5 WHERE ?2 IS NULL OR NOT EXISTS
        (SELECT 1 FROM strikes WHERE user_id = ?1 AND upload_id = ?2 AND level = ?3)`)
      .bind(userId, uploadId, level, reason, now),
    env.DB.prepare(`UPDATE bans SET lifted_at = ?1 WHERE user_id = ?2 AND lifted_at IS NULL
      AND CASE level WHEN 'upload' THEN 1 WHEN 'full' THEN 2 ELSE 3 END < ?3`)
      .bind(now, userId, rank[level]),
    env.DB.prepare(`INSERT INTO bans (user_id, level, reason, created_at)
      SELECT ?1, ?2, ?3, ?4 WHERE NOT EXISTS (SELECT 1 FROM bans WHERE user_id = ?1 AND lifted_at IS NULL)`)
      .bind(userId, level, reason, now),
    ...(level !== "upload" ? endAllSessions(env, userId) : []),
  ];
}

export async function applyBan(env: Env, userId: number, level: BanLevel, reason: string, uploadId: string | null): Promise<void> {
  await env.DB.batch(banStatements(env, userId, level, reason, uploadId));
}

async function verdictFor(env: Env, upload: UploadRow, bytes: Uint8Array): Promise<Verdict> {
  const kind = uploadTypes[upload.extension].kind;
  if (kind === "image") return moderateImage(env, bytes);
  if (kind === "video") return moderateVideo(env, fileKey(upload.id), bytes);
  return moderateText(env, new TextDecoder().decode(bytes));
}

export async function submit(request: Request, env: Env, caller: Caller): Promise<Response> {
  const body = await readBody(request);
  const kind = v.oneOf(body.kind, "kind", ["bug", "feedback"] as const);
  if (!discordReady(env, kind)) throw new ApiError("unavailable", "Reports are not set up on the server yet.");
  const title = v.text(body.title, "Title", limits.submissionTitleMaxLength);
  const text = v.optionalText(body.body, kind === "bug" ? "What happened" : "Your idea", limits.submissionBodyMaxLength);
  if (!text) throw new ApiError("bad_request", kind === "bug" ? "Tell me what happened." : "Tell me your idea or request.");
  const steps = kind === "bug" ? v.optionalText(body.steps ?? null, "Steps to reproduce", limits.submissionBodyMaxLength) : null;
  const category = kind === "feedback" && body.category != null ? v.oneOf(body.category, "category", ["UI", "Feature", "Other"] as const) : null;
  const includeInfo = body.includeInfo === true;
  const pluginVersion = includeInfo || kind === "feedback" ? v.optionalText(request.headers.get("x-plugin-version") ?? null, "Plugin version", 20) : null;
  const studioInfo = includeInfo ? v.optionalText(body.studioInfo ?? null, "Studio info", 500) : null;
  const uploadId = body.uploadId === undefined || body.uploadId === null ? null : v.idText(body.uploadId, "uploadId");

  const operation = await operationFor(request, "submitSupport", body);
  let id = await completedOperation(env, caller, operation);
  let retry = false;
  if (id) {
    const previous = await env.DB.prepare("SELECT status, created_at FROM submissions WHERE id = ? AND user_id = ?")
      .bind(id, caller.userId).first<{ status: string; created_at: number }>();
    if (!previous) throw new ApiError("not_found", "This earlier submission is no longer available. It will not be sent again automatically.");
    if (previous.status === "sent") return json({ sent: true, submissionId: id, nextAllowedAt: previous.created_at + limits.submissionCooldownMs, message: "This report was already sent. Thanks!" });
    if (previous.status === "prepared" && previous.created_at < Date.now() - limits.uploadLeaseMs) {
      await env.DB.prepare("UPDATE submissions SET status = 'failed' WHERE id = ? AND status = 'prepared' AND created_at < ?")
        .bind(id, Date.now() - limits.uploadLeaseMs).run();
      const state = await env.DB.prepare("SELECT status FROM submissions WHERE id = ?").bind(id).first<{ status: string }>();
      if (state?.status !== "failed") return json({ sent: false, pending: true, submissionId: id, message: "This report is already being processed." }, 202);
    } else if (previous.status !== "failed") return json({ sent: false, pending: true, submissionId: id, message: "This report is already being processed, or its delivery needs confirmation. It has not been sent again." }, 202);
    retry = true;
  }
  const ready = await cooldowns(env, caller.userId);
  if (ready[kind] > Date.now()) throw new ApiError("cooldown", "You can send one of each kind per hour.", { retryAt: ready[kind], retryAfterMs: ready[kind] - Date.now() });

  let upload: UploadRow | null = null;
  if (uploadId) {
    requireUploadsAllowed(caller);
    upload = await env.DB.prepare("SELECT * FROM uploads WHERE id = ? AND user_id = ?").bind(uploadId, caller.userId).first<UploadRow>();
    if (!upload || !(upload.status === "complete" || retry && upload.status === "held")) throw new ApiError("bad_request", "That attachment did not finish uploading. Attach it again.");
  }
  id ??= newId();
  const now = Date.now();
  const guard = `submission:${id}`;
  const attemptToken = newId();
  const prepare = retry
    ? env.DB.prepare(`UPDATE submissions SET status = 'prepared', created_at = ?1, attempt_token = ?6 WHERE id = ?2 AND status = 'failed'
        AND NOT EXISTS (SELECT 1 FROM submissions WHERE user_id = ?3 AND kind = ?4 AND status <> 'failed' AND created_at > ?5)`)
        .bind(now, id, caller.userId, kind, now - limits.submissionCooldownMs, attemptToken)
    : env.DB.prepare(`INSERT INTO submissions (id, user_id, kind, title, body, extra, attachment_id, status, created_at, attempt_token)
        SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, 'prepared', ?8, ?10 WHERE NOT EXISTS
        (SELECT 1 FROM submissions WHERE user_id = ?2 AND kind = ?3 AND status <> 'failed' AND created_at > ?9)`)
        .bind(id, caller.userId, kind, title, text, JSON.stringify({ steps, category, pluginVersion, studioInfo }), uploadId, now, now - limits.submissionCooldownMs, attemptToken);
  try {
    await env.DB.batch([
      prepare,
      env.DB.prepare("INSERT INTO mutation_guards VALUES (?, CASE WHEN changes() = 1 THEN 1 ELSE 0 END)").bind(guard),
      ...(!retry && operation ? [recordOperation(env, caller, operation, id)] : []),
      env.DB.prepare("DELETE FROM mutation_guards WHERE id = ?").bind(guard),
    ]);
  } catch (error) {
    const saved = await completedOperation(env, caller, operation);
    if (saved) return json({ sent: false, pending: true, submissionId: saved, message: "This report is already being processed. It has not been sent again." }, 202);
    throw error;
  }

  let attachment: { name: string; bytes: Uint8Array; mime: string } | null = null;
  let heldReviewUrl: string | null = null;
  let attachmentStatus: string | null = null;
  let deliveryStarted = false;
  let delivered = false;
  let threadId: string | null = null;
  let messageId: string | null = null;
  const uploadToken = newId();
  try {
    if (upload) {
      const lease = await env.DB.prepare(`UPDATE uploads SET processing_token = ?, processing_until = ? WHERE id = ?
        AND status IN ('complete','held') AND (processing_until IS NULL OR processing_until < ?)`)
        .bind(uploadToken, now + limits.uploadLeaseMs, upload.id, now).run();
      if (lease.meta.changes !== 1) throw new ApiError("conflict", "That attachment is busy. Try again shortly.");
      const bytes = await assemble(env, upload);
      const verdict = await verdictFor(env, upload, bytes);
      if (verdict.status === "clean") {
        attachment = { name: upload.name, bytes, mime: uploadTypes[upload.extension].mime };
        attachmentStatus = "clean";
      } else {
        const token = randomToken();
        heldReviewUrl = `${env.publicOrigin}/review/${token}`;
        attachmentStatus = "held";
        await env.DB.prepare("UPDATE uploads SET status = 'held', reserved = 0, verdict = ?, scores = ?, review_hash = ?, expires_at = ? WHERE id = ? AND processing_token = ?")
          .bind(verdict.reason, JSON.stringify(verdict.scores), await hashKey(token), Date.now() + limits.heldUploadMs, upload.id, uploadToken).run();
      }
    }
    const names = await usersById(env, [caller.userId]);
    const who = names.get(caller.userId);
    const sending = await env.DB.prepare("UPDATE submissions SET status = 'sending' WHERE id = ? AND status = 'prepared' AND attempt_token = ?").bind(id, attemptToken).run();
    if (sending.meta.changes !== 1) throw new ApiError("conflict", "This report is already being processed.");
    deliveryStarted = true;
    const delivery = await postSubmission(env, {
      kind, userId: caller.userId, username: who?.name ?? String(caller.userId), displayName: who?.displayName ?? "",
      title, body: text, steps, category, pluginVersion, studioInfo, attachment, heldReviewUrl,
    });
    delivered = true;
    threadId = delivery.threadId;
    messageId = delivery.messageId ?? null;
    await env.DB.prepare("UPDATE submissions SET status = 'sent', thread_id = ?, delivery_id = ? WHERE id = ?")
      .bind(threadId, messageId, id).run();
    if (heldReviewUrl && upload) await reviewAlert(env, `Attachment held for review on ${kind} report "${title}" from UserId ${caller.userId}. Review: ${heldReviewUrl}`);
    if (upload && attachmentStatus === "clean") {
      await env.UPLOADS.delete(fileKey(upload.id));
      await env.DB.prepare("UPDATE uploads SET status = 'sent', reserved = 0, expires_at = NULL WHERE id = ? AND processing_token = ?")
        .bind(upload.id, uploadToken).run();
    }
  } catch (error) {
    if (delivered) {
      await env.DB.prepare("UPDATE submissions SET status = 'sent', thread_id = ?, delivery_id = ? WHERE id = ?")
        .bind(threadId, messageId, id).run().catch(() => undefined);
      console.error("delivered submission needs bookkeeping or cleanup", id);
      return json({ sent: true, cleanupPending: true, submissionId: id, message: "Sent. Attachment cleanup will be retried automatically.", nextAllowedAt: now + limits.submissionCooldownMs });
    }
    const rejected = error instanceof ApiError && error.extra.deliveryRejected === true;
    if (deliveryStarted && !rejected) {
      console.error("submission delivery outcome uncertain", id);
      return json({ sent: false, pending: true, submissionId: id, message: "Delivery is awaiting confirmation. This report will not be sent again automatically." }, 202);
    }
    await env.DB.prepare("UPDATE submissions SET status = 'failed' WHERE id = ? AND status IN ('prepared','sending') AND attempt_token = ?").bind(id, attemptToken).run();
    throw error;
  } finally {
    if (upload) await env.DB.prepare("UPDATE uploads SET processing_until = NULL, processing_token = NULL WHERE id = ? AND processing_token = ?")
      .bind(upload.id, uploadToken).run().catch(() => console.error("attachment lease release deferred", upload!.id));
  }
  return json({ sent: true, submissionId: id, attachment: attachmentStatus, nextAllowedAt: now + limits.submissionCooldownMs,
    message: attachmentStatus === "held" ? "Sent. Your attachment is waiting for a manual check first." : "Sent. Thanks!",
    ...(env.environmentName === "local" && heldReviewUrl ? { reviewUrl: heldReviewUrl } : {}),
  }, 201);
}
