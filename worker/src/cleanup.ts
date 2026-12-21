import type { Env } from "./env";
import { limits } from "./config";
import { discardParts, fileKey } from "./routes/uploads";

async function cleanupUploads(env: Env): Promise<void> {
  // Limit this run to 200 files / 600 queries, including retries,
  // so the other cleanup jobs have room under the D1 query limit.
  for (let batch = 0; batch < 2; batch++) {
    const now = Date.now();
    const expired = await env.DB.prepare(
      `SELECT id, parts, status FROM uploads WHERE keep = 0
       AND (expires_at < ? OR (reserved = 0 AND status IN ('sent','rejected','deleting') AND created_at < ?))
       AND COALESCE(cleanup_after, 0) <= ?
       AND COALESCE(processing_until, 0) < ? ORDER BY expires_at, id LIMIT 100`
    ).bind(now, now - 24 * 3_600_000, now, now).all<{ id: string; parts: number; status: string }>();
    for (const upload of expired.results) {
      try {
        const claim = await env.DB.prepare(`UPDATE uploads SET status = 'deleting', processing_until = ?
          WHERE id = ? AND keep = 0 AND status = ?
          AND (expires_at < ? OR (reserved = 0 AND status IN ('sent','rejected','deleting') AND created_at < ?))
          AND COALESCE(processing_until, 0) < ?`)
          .bind(now + limits.uploadLeaseMs, upload.id, upload.status, now, now - 24 * 3_600_000, now).run();
        if (claim.meta.changes !== 1) continue;
        await discardParts(env, upload.id, upload.parts);
        await env.UPLOADS.delete(fileKey(upload.id));
        // A later sweep can catch files written late. Leave evidence alone
        // and free the storage allowance only after deletion succeeds.
        await env.DB.prepare(`UPDATE uploads SET status = ?, reserved = 0, review_hash = NULL,
          processing_until = NULL, processing_token = NULL, cleaned_at = COALESCE(cleaned_at, ?),
          expires_at = ?, cleanup_after = ? WHERE id = ? AND keep = 0 AND status = 'deleting'`)
          .bind(upload.status === "sent" ? "sent" : "rejected", now, now + 24 * 3_600_000, now + 24 * 3_600_000, upload.id).run();
      } catch (error) {
        console.error("upload cleanup failed", upload.id, String(error));
        await env.DB.prepare("UPDATE uploads SET processing_until = NULL, cleanup_after = ? WHERE id = ? AND keep = 0")
          .bind(now + 3_600_000, upload.id).run().catch((failure) => console.error("cleanup retry could not be scheduled", String(failure)));
      }
    }
    if (expired.results.length < 100) break;
  }
}

async function reconcileOrphans(env: Env, prefix: "tmp/" | "files/"): Promise<void> {
  const name = `r2-orphans:${prefix}`;
  const state = await env.DB.prepare("SELECT cursor FROM maintenance_state WHERE name = ?").bind(name).first<{ cursor: string | null }>();
  const page = await env.UPLOADS.list({ prefix, cursor: state?.cursor ?? undefined, limit: 200 });
  const cutoff = Date.now() - 24 * 3_600_000;
  const candidates = page.objects.flatMap((object) => {
    const match = (prefix === "tmp/" ? /^tmp\/([A-Za-z0-9_-]+)\/\d+$/ : /^files\/([A-Za-z0-9_-]+)$/).exec(object.key);
    return match && object.uploaded.getTime() < cutoff ? [{ key: object.key, id: match[1] }] : [];
  });
  if (candidates.length) {
    const rows = await env.DB.prepare("SELECT id FROM uploads WHERE id IN (SELECT value FROM json_each(?))")
      .bind(JSON.stringify([...new Set(candidates.map((entry) => entry.id))])).all<{ id: string }>();
    const existing = new Set(rows.results.map((row) => row.id));
    // The leased cleanup above handles files with database rows. IDs are
    // not reused, so a missing row cannot belong to a new valid upload.
    const keys = candidates.filter((entry) => !existing.has(entry.id)).map((entry) => entry.key);
    if (keys.length) await env.UPLOADS.delete(keys);
  }
  // Save progress only after this page finishes, so failures retry it.
  await env.DB.prepare("INSERT INTO maintenance_state(name,cursor) VALUES(?,?) ON CONFLICT(name) DO UPDATE SET cursor=excluded.cursor")
    .bind(name, page.truncated ? page.cursor : null).run();
}

async function cleanupRows(env: Env): Promise<void> {
  const now = Date.now();
  const trashCutoff = now - limits.trashMs;
  const terminal = `SELECT id FROM uploads WHERE keep = 0 AND reserved = 0 AND status IN ('sent','rejected')
    AND cleaned_at < ? AND COALESCE(processing_until,0) < ? ORDER BY cleaned_at,id LIMIT 200`;
  await env.DB.batch([
    env.DB.prepare(`UPDATE submissions SET attachment_id = NULL WHERE attachment_id IN (${terminal})`)
      .bind(now - limits.activityMaxAgeMs, now),
    env.DB.prepare(`DELETE FROM uploads WHERE id IN (${terminal})`).bind(now - limits.activityMaxAgeMs, now),
    env.DB.prepare("DELETE FROM items WHERE deleted_at IS NOT NULL AND deleted_at < ?").bind(trashCutoff),
    env.DB.prepare("DELETE FROM lists WHERE deleted_at IS NOT NULL AND deleted_at < ?").bind(trashCutoff),
    env.DB.prepare("DELETE FROM presence WHERE updated_at < ?").bind(now - limits.presenceTtlMs * 10),
    env.DB.prepare("DELETE FROM export_tokens WHERE expires_at < ?").bind(now),
    env.DB.prepare("DELETE FROM game_report_attempts WHERE created_at < ?").bind(now - limits.gameAttemptsKeptMs),
    env.DB.prepare("DELETE FROM game_keys WHERE revoked_at IS NOT NULL AND revoked_at < ?").bind(now - limits.activityMaxAgeMs),
    env.DB.prepare("DELETE FROM login_sessions WHERE expires_at < ?").bind(now),
    env.DB.prepare("DELETE FROM activity WHERE created_at < ?").bind(now - limits.activityMaxAgeMs),
    env.DB.prepare("DELETE FROM game_reports WHERE status <> 'new' AND created_at < ?").bind(now - limits.activityMaxAgeMs),
    env.DB.prepare("DELETE FROM notifications WHERE created_at < ?").bind(now - limits.notificationMaxAgeMs),
    env.DB.prepare("DELETE FROM submissions WHERE created_at < ? AND attachment_id IS NULL").bind(now - limits.activityMaxAgeMs),
  ]);
}


export async function cleanup(env: Env): Promise<void> {
  const jobs = await Promise.allSettled([cleanupUploads(env), cleanupRows(env), reconcileOrphans(env, "tmp/"), reconcileOrphans(env, "files/")]);
  const errors = jobs.filter((job): job is PromiseRejectedResult => job.status === "rejected");
  for (const error of errors) console.error("maintenance job failed", String(error.reason));
  if (errors.length) throw new Error("One or more maintenance jobs failed; independent jobs still ran.");
}
