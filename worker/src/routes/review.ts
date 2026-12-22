import type { Env } from "../env";
import { hashKey, newId } from "../crypto";
import { uploadTypes, limits } from "../config";
import { escapeHtml, messagePage, page } from "../pages";
import { fileKey, type UploadRow } from "./uploads";
import { postToThread, urgentAlert, type SubmissionKind } from "../discord";
import { banStatements } from "./submissions";
import { ApiError, readForm } from "../http";

interface HeldRow extends UploadRow {
  kind: SubmissionKind;
  title: string;
  thread_id: string | null;
}

async function findHeld(env: Env, token: string): Promise<HeldRow | null> {
  if (!/^[A-Za-z0-9_-]{30,60}$/.test(token)) return null;
  return env.DB.prepare(
    `SELECT u.*, s.kind, s.title, s.thread_id FROM uploads u JOIN submissions s ON s.attachment_id = u.id
      WHERE u.review_hash = ? AND u.status IN ('held', 'evidence')`,
  )
    .bind(await hashKey(token))
    .first<HeldRow>();
}

function sameText(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a);
  const y = new TextEncoder().encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

export async function reviewFile(_request: Request, env: Env, token: string): Promise<Response> {
  const held = await findHeld(env, token);
  if (!held) return new Response("Not found", { status: 404 });
  const object = await env.UPLOADS.get(fileKey(held.id));
  if (!object) return new Response("Not found", { status: 404 });
  return new Response(object.body, {
    headers: {
      "content-type": uploadTypes[held.extension].kind === "text" ? "text/plain; charset=utf-8" : uploadTypes[held.extension].mime,
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
      "content-security-policy": "default-src 'none'; sandbox",
      "x-robots-tag": "noindex",
    },
  });
}

export async function reviewPage(_request: Request, env: Env, token: string): Promise<Response> {
  const held = await findHeld(env, token);
  if (!held) return messagePage("Nothing to review", "This file was already reviewed or has expired.", false, 404);
  const kind = uploadTypes[held.extension].kind;
  const src = `/review/${token}/file`;
  const object = kind === "text" ? await env.UPLOADS.get(fileKey(held.id)) : null;
  const preview =
    kind === "image"
      ? `<img src="${src}" alt="Held attachment">`
      : kind === "video"
        ? `<video controls preload="metadata" src="${src}"></video>`
        : `<pre>${escapeHtml(object ? (await object.text()).slice(0, 20000) : "")}</pre>`;
  const ready = Boolean(env.REVIEW_PASSWORD);
  return page(
    "Review attachment",
    `<h1>Attachment held for review</h1>
<p><b>${escapeHtml(held.title)}</b> from UserId ${held.user_id}. File ${escapeHtml(held.name)}, ${(held.size / 1024 / 1024).toFixed(1)} MB.</p>
<p>Why it was held: ${escapeHtml(held.verdict ?? "Not checked")}.${held.status === "evidence" ? " <b>This file is preserved as evidence.</b>" : ""}</p>
<div class="preview">${preview}</div>
${kind === "text" ? `<p>The preview shows up to 20,000 characters. <a href="${src}" target="_blank" rel="noopener">Open the full file before approving it.</a></p>` : ""}
${
  ready && held.status === "held"
    ? `<form class="review" method="post">
<input type="password" name="password" placeholder="Review password" autocomplete="current-password" required>
<button name="action" value="approve">Approve and post it</button>
<button name="action" value="reject">Reject, no strike</button>
<button class="danger" name="action" value="strike">Reject and strike (upload ban)</button>
<button class="danger" name="action" value="severe">Reject and ban from CheckpointLTC</button>
<button class="danger" name="action" value="illegal">Illegal content: ban, keep evidence, alert</button>
</form>`
    : ready
      ? ""
      : `<p class="bad">Set the REVIEW_PASSWORD Worker secret to approve or reject from here.</p>`
}
<small>Held files delete on their own 7 days after upload unless kept as evidence.</small>`,
    200,
    true,
  );
}

export async function reviewAction(request: Request, env: Env, token: string): Promise<Response> {
  const held = await findHeld(env, token);
  if (!held || held.status !== "held") return messagePage("Nothing to review", "This file was already reviewed or has expired.", false, 404);
  const form = await readForm(request);
  const password = String(form.get("password") ?? "");
  const action = String(form.get("action") ?? "");
  if (!env.REVIEW_PASSWORD || !sameText(password, env.REVIEW_PASSWORD)) {
    return messagePage("Wrong password", "Go back and try again.", true, 403);
  }

  if (!["approve", "reject", "strike", "severe", "illegal"].includes(action)) {
    return messagePage("Unknown action", "Go back and pick one of the buttons.", true, 400);
  }
  if (action === "approve" && !held.thread_id) return messagePage("Delivery not confirmed", "Confirm the report delivery before posting its attachment. The file has been kept.", false, 409);
  if (held.review_delivery === "sending" && action !== "illegal") return messagePage("Delivery needs confirmation", "An attachment delivery was already started. Check its outcome before reviewing again. The file has been kept.", false, 409);
  const key = fileKey(held.id);
  const owner = newId();
  const now = Date.now();
  const claim = await env.DB.prepare(`UPDATE uploads SET processing_token = ?, processing_until = ?
    WHERE id = ? AND status = 'held' AND COALESCE(processing_until, 0) < ?
      AND COALESCE(review_delivery, '') = ?`)
    .bind(owner, now + limits.uploadLeaseMs, held.id, now, held.review_delivery ?? "").run();
  if (claim.meta.changes !== 1) return messagePage("Review in progress", "This file is already being processed. Please check again shortly.", false, 409);
  const finish = async (set: string, values: unknown[], extra: D1PreparedStatement[] = []) => {
    const guard = newId();
    await env.DB.batch([
      env.DB.prepare(`UPDATE uploads SET ${set}, processing_token = NULL, processing_until = NULL WHERE id = ? AND status = 'held' AND processing_token = ?`).bind(...values, held.id, owner),
      env.DB.prepare("INSERT INTO mutation_guards(id,ok) VALUES(?,CASE WHEN changes() = 1 THEN 1 ELSE 0 END)").bind(guard),
      ...extra,
      env.DB.prepare("DELETE FROM mutation_guards WHERE id = ?").bind(guard),
    ]);
  };
  let deliveryStarted = false;
  let delivered = held.review_delivery === "sent";
  let deliveryRecorded = delivered;
  try {
    if (action === "approve") {
      if (!delivered) {
        const object = await env.UPLOADS.get(key);
        if (!object) return messagePage("File unavailable", "The attachment could not be read. No new delivery was attempted.", false, 409);
        const bytes = new Uint8Array(await object.arrayBuffer());
        const sending = await env.DB.prepare("UPDATE uploads SET review_delivery = 'sending' WHERE id = ? AND status = 'held' AND processing_token = ?")
          .bind(held.id, owner).run();
        if (sending.meta.changes !== 1) throw new Error("Review lease changed before delivery");
        deliveryStarted = true;
        await postToThread(env, held.kind, held.thread_id!, "Attachment approved after review.", {
          name: held.name, bytes, mime: uploadTypes[held.extension].mime,
        });
        delivered = true;
        // Save the delivery result before cleanup. Submitting the form again
        // must not send a second copy when the first result is uncertain.
        const recorded = await env.DB.prepare("UPDATE uploads SET review_delivery = 'sent' WHERE id = ? AND processing_token = ?").bind(held.id, owner).run();
        if (recorded.meta.changes !== 1) throw new Error("Delivery accepted, but its review lease changed");
        deliveryRecorded = true;
      }
      await env.UPLOADS.delete(key);
      await finish("status = 'sent', reserved = 0, review_delivery = 'sent', review_hash = NULL, expires_at = NULL", []);
      return messagePage("Approved", "The attachment was posted to the report.", false);
    }
    if (action === "illegal") {
      await finish("status = 'evidence', keep = 1, expires_at = NULL", [],
        banStatements(env, held.user_id, "illegal", "Illegal content in an upload", held.id));
      await urgentAlert(env,
        `UserId ${held.user_id} uploaded content marked illegal (upload ${held.id}, ${held.name}). The file is preserved in R2 at ${key}. ` +
        "Report it to the authorities (NCMEC CyberTipline for child sexual abuse material: https://report.cybertip.org).");
      if (held.thread_id) await postToThread(env, held.kind, held.thread_id, "Attachment removed after review.", null).catch(() => undefined);
      return messagePage("Banned and preserved", "The account is banned, the file is kept privately as evidence, and an urgent alert was requested.", false);
    }
    await env.UPLOADS.delete(key);
    const ban = action === "strike" ? banStatements(env, held.user_id, "upload", "Inappropriate upload", held.id)
      : action === "severe" ? banStatements(env, held.user_id, "full", "Severe violation in an upload", held.id) : [];
    await finish("status = 'rejected', reserved = 0, review_hash = NULL, expires_at = NULL", [], ban);
    if (held.thread_id) await postToThread(env, held.kind, held.thread_id, "Attachment removed after review.", null).catch(() => undefined);
    const note = action === "strike" ? " The account got a strike and can no longer upload." : action === "severe" ? " The account is banned." : "";
    return messagePage("Rejected", `The file was deleted.${note}`, false);
  } catch (error) {
    const rejected = error instanceof ApiError && error.extra.deliveryRejected === true;
    if (delivered) {
      const recorded = await env.DB.prepare("UPDATE uploads SET review_delivery = 'sent' WHERE id = ? AND processing_token = ?")
        .bind(held.id, owner).run().catch(() => undefined);
      deliveryRecorded = deliveryRecorded || recorded?.meta.changes === 1;
    } else if (deliveryStarted && rejected) {
      await env.DB.prepare("UPDATE uploads SET review_delivery = NULL WHERE id = ? AND processing_token = ?")
        .bind(held.id, owner).run().catch(() => undefined);
    }
    console.error("review processing needs recovery", held.id, String(error));
    return messagePage(deliveryStarted && !rejected ? "Delivery needs confirmation" : "Review not completed",
      delivered && deliveryRecorded ? "The attachment was posted. Cleanup still needs to finish; approving again will only retry cleanup."
      : delivered ? "The attachment was posted, but its delivery record could not be confirmed. The file has been kept; confirm the delivery record before reviewing again."
      : deliveryStarted && !rejected ? "The delivery outcome is uncertain. The file has been kept. Check Discord before taking further action."
      : "The review could not finish. The file record has been kept; please try again.", false, 409);
  } finally {
    await env.DB.prepare("UPDATE uploads SET processing_token = NULL, processing_until = NULL WHERE id = ? AND processing_token = ?")
      .bind(held.id, owner).run().catch((error) => console.error("review lease release failed", held.id, String(error)));
  }
}
