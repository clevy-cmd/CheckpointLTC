import type { Caller, Env } from "../env";
import { ApiError, json, readBody } from "../http";
import { newId } from "../crypto";
import { limits, uploadTypes } from "../config";
import * as v from "../validate";
import { loadPreferences } from "./preferences";
import { completedOperation, operationFor, recordOperation } from "../operations";

export interface UploadRow {
  id: string;
  user_id: number;
  name: string;
  extension: string;
  size: number;
  parts: number;
  received: number;
  status: "pending" | "complete" | "clean" | "held" | "rejected" | "evidence" | "sent" | "deleting";
  verdict: string | null;
  scores: string | null;
  review_hash: string | null;
  keep: number;
  created_at: number;
  expires_at: number | null;
  processing_until: number | null;
  processing_token: string | null;
  cleanup_after: number | null;
  review_delivery: string | null;
  reserved: number;
}

export const fileKey = (id: string) => `files/${id}`;
const partKey = (id: string, part: number) => `tmp/${id}/${part}`;

export function requireUploadsAllowed(caller: Caller): void {
  if (caller.banLevel) throw new ApiError("uploads_blocked", "File uploads are disabled on this account.");
}

const sizeText = (bytes: number) => `${(bytes / 1024 / 1024).toFixed(1)} MB`;

function uploadState(upload: UploadRow) {
  return { uploadId: upload.id, name: upload.name, size: upload.size, parts: upload.parts,
    received: upload.received, status: upload.status, chunkBytes: limits.uploadChunkBytes,
    expiresAt: upload.expires_at, expired: upload.expires_at !== null && upload.expires_at <= Date.now() };
}

export async function getUpload(_request: Request, env: Env, caller: Caller, uploadId: string): Promise<Response> {
  const upload = await env.DB.prepare("SELECT * FROM uploads WHERE id = ? AND user_id = ?").bind(uploadId,caller.userId).first<UploadRow>();
  if (!upload) throw new ApiError("not_found", "This attachment is no longer available.");
  return json(uploadState(upload));
}

export async function startUpload(request: Request, env: Env, caller: Caller): Promise<Response> {
  requireUploadsAllowed(caller);
  const prefs = await loadPreferences(env, caller.userId);
  if (!prefs.uploadWarningAccepted) throw new ApiError("forbidden", "Read the upload warning and tick I understand first.");
  const body = await readBody(request);
  const name = v.text(body.name, "File name", 120).replace(/[\\/:*?"<>|]+/g, "_");
  const extension = (/\.([A-Za-z0-9]{1,5})$/.exec(name)?.[1] ?? "").toLowerCase();
  if (!uploadTypes[extension]) throw new ApiError("bad_request", "Only mp4, mov, png, jpg and txt files can be attached.");
  if (typeof body.size !== "number" || !Number.isSafeInteger(body.size) || body.size <= 0) {
    throw new ApiError("bad_request", "size must be the file size in bytes.");
  }
  if (body.size > limits.uploadMaxBytes) {
    throw new ApiError("too_large", `That file is ${sizeText(body.size)}. Files can be up to ${sizeText(limits.uploadMaxBytes)}.`);
  }

  const operation = await operationFor(request,"startUpload",{name,size:body.size});
  const replay = async (): Promise<Response | null> => {
    const earlier = await completedOperation(env,caller,operation);
    if (!earlier) return null;
    const upload = await env.DB.prepare("SELECT * FROM uploads WHERE id = ? AND user_id = ?").bind(earlier,caller.userId).first<UploadRow>();
    if (!upload || !["pending","complete"].includes(upload.status) || upload.expires_at !== null && upload.expires_at <= Date.now()) {
      throw new ApiError("conflict", "This earlier attachment is no longer uploadable. It has not been recreated. Choose the file again as a new attachment if needed.");
    }
    return json({...uploadState(upload),repeated:true});
  };
  const earlier = await replay();
  if (earlier) return earlier;

  const id = newId();
  const parts = Math.ceil(body.size / limits.uploadChunkBytes);
  const now = Date.now();
  const admitted = env.DB.prepare(`INSERT INTO uploads (id, user_id, name, extension, size, parts, status, created_at, expires_at)
    SELECT ?1, ?2, ?3, ?4, ?5, ?6, 'pending', ?7, ?8
    WHERE (SELECT COUNT(*) FROM uploads WHERE user_id = ?2 AND reserved = 1) < ?9
      AND (SELECT COALESCE(SUM(size),0) FROM uploads WHERE user_id = ?2 AND reserved = 1) + ?5 <= ?10`)
    .bind(id, caller.userId, name, extension, body.size, parts, now, now + limits.uploadPendingMs, limits.uploadOutstandingCount, limits.uploadOutstandingBytes);
  const guard = newId();
  try {
    await env.DB.batch([
      admitted,
      env.DB.prepare("INSERT INTO mutation_guards(id,ok) VALUES(?,CASE WHEN changes() = 1 THEN 1 ELSE 0 END)").bind(guard),
      ...(operation ? [recordOperation(env,caller,operation,id)] : []),
      env.DB.prepare("DELETE FROM mutation_guards WHERE id = ?").bind(guard),
    ]);
  } catch (error) {
    const recovered = await replay();
    if (recovered) return recovered;
    if (String(error).includes("mutation_allowed")) throw new ApiError("limit_reached", "You have too many outstanding attachments. Submit or cancel one, or wait for expired uploads to be removed.");
    throw error;
  }
  return json({ uploadId: id, parts, chunkBytes: limits.uploadChunkBytes, received: 0, status: "pending", name, size: body.size, expiresAt: now + limits.uploadPendingMs, expired: false }, 201);
}

function decodeBase64(text: string): Uint8Array {
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(text)) throw new ApiError("bad_request", "data must be base64.");
  let binary: string;
  try {
    binary = atob(text);
  } catch {
    throw new ApiError("bad_request", "data must be base64.");
  }
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

export async function putPart(request: Request, env: Env, caller: Caller, uploadId: string, rawPart: string): Promise<Response> {
  requireUploadsAllowed(caller);
  const part = Number(rawPart);
  const upload = await env.DB.prepare("SELECT * FROM uploads WHERE id = ? AND user_id = ?").bind(uploadId, caller.userId).first<UploadRow>();
  if (!upload || upload.status !== "pending" || (upload.expires_at !== null && upload.expires_at <= Date.now())) throw new ApiError("not_found", "That upload expired. Attach the file again.");
  if (part !== upload.received) throw new ApiError("bad_request", `Send part ${upload.received} next.`);
  const body = await readBody(request, limits.uploadChunkBodyBytes);
  if (typeof body.data !== "string") throw new ApiError("bad_request", "data is missing.");
  const bytes = decodeBase64(body.data);
  const last = part === upload.parts - 1;
  const expected = last ? upload.size - limits.uploadChunkBytes * part : limits.uploadChunkBytes;
  if (bytes.length !== expected) throw new ApiError("bad_request", "That part is the wrong size. Attach the file again.");
  const token = newId();
  const leased = await env.DB.prepare(`UPDATE uploads SET processing_token = ?, processing_until = ?
    WHERE id = ? AND status = 'pending' AND received = ? AND expires_at > ? AND (processing_until IS NULL OR processing_until < ?)`)
    .bind(token, Date.now() + limits.uploadLeaseMs, uploadId, part, Date.now(), Date.now()).run();
  if (leased.meta.changes !== 1) throw new ApiError("conflict", "This upload is busy or expired. Check its status before retrying.");
  try {
    await env.UPLOADS.put(partKey(uploadId, part), bytes);
  const done = await env.DB.prepare(
    `UPDATE uploads SET received = received + 1, status = CASE WHEN received + 1 = parts THEN 'complete' ELSE status END,
      processing_token = NULL, processing_until = NULL WHERE id = ? AND received = ? AND processing_token = ? AND status = 'pending'`,
  )
    .bind(uploadId, part, token)
    .run();
  if (done.meta.changes !== 1) throw new ApiError("conflict", "That part was already sent.");
  return json({ received: part + 1, parts: upload.parts, complete: last });
  } finally {
    await env.DB.prepare("UPDATE uploads SET processing_token = NULL, processing_until = NULL WHERE id = ? AND processing_token = ?")
      .bind(uploadId, token).run();
  }
}

export async function discardParts(env: Env, id: string, parts: number): Promise<void> {
  const keys = Array.from({ length: parts }, (_, n) => partKey(id, n));
  for (let start = 0; start < keys.length; start += 1000) await env.UPLOADS.delete(keys.slice(start, start + 1000));
}

export function headerMatches(extension: string, bytes: Uint8Array): boolean {
  const at = (offset: number, values: number[]) => values.every((value, i) => bytes[offset + i] === value);
  const ascii = (offset: number, text: string) => at(offset, [...text].map((c) => c.charCodeAt(0)));
  switch (extension) {
    case "png":
      return at(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    case "jpg":
    case "jpeg":
      return at(0, [0xff, 0xd8, 0xff]);
    case "mp4":
      return ascii(4, "ftyp");
    case "mov":
      return ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"].some((atom) => ascii(4, atom));
    case "txt": {
      if (bytes.includes(0)) return false;
      try {
        new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes);
        return true;
      } catch {
        return false;
      }
    }
    default:
      return false;
  }
}

export async function assemble(env: Env, upload: UploadRow): Promise<Uint8Array> {
  const existing = await env.UPLOADS.get(fileKey(upload.id));
  if (existing) {
    const bytes = new Uint8Array(await existing.arrayBuffer());
    if (bytes.length !== upload.size || !headerMatches(upload.extension, bytes)) throw new ApiError("bad_request", "The attachment could not be verified.");
    await discardParts(env, upload.id, upload.parts);
    return bytes;
  }
  const bytes = new Uint8Array(upload.size);
  let offset = 0;
  for (let part = 0; part < upload.parts; part++) {
    const object = await env.UPLOADS.get(partKey(upload.id, part));
    if (!object) throw new ApiError("not_found", "That upload expired. Attach the file again.");
    const chunk = new Uint8Array(await object.arrayBuffer());
    if (offset + chunk.length > bytes.length) throw new ApiError("bad_request", "That file did not upload correctly.");
    bytes.set(chunk, offset);
    offset += chunk.length;
  }
  if (offset !== upload.size) throw new ApiError("bad_request", "That file did not upload correctly. Attach it again.");
  if (!headerMatches(upload.extension, bytes)) {
    throw new ApiError("bad_request", `That file is not a real ${upload.extension} file. Only mp4, mov, png, jpg and txt files can be attached.`);
  }
  await env.UPLOADS.put(fileKey(upload.id), bytes, { httpMetadata: { contentType: uploadTypes[upload.extension].mime } });
  await discardParts(env, upload.id, upload.parts);
  return bytes;
}

export async function cancelUpload(_request: Request, env: Env, caller: Caller, uploadId: string): Promise<Response> {
  const upload = await env.DB.prepare("SELECT * FROM uploads WHERE id = ? AND user_id = ?").bind(uploadId, caller.userId).first<UploadRow>();
  if (upload && (upload.status === "pending" || upload.status === "complete")) {
    const claim = await env.DB.prepare("UPDATE uploads SET status = 'deleting', processing_until = ? WHERE id = ? AND status IN ('pending','complete') AND (processing_until IS NULL OR processing_until < ?)")
      .bind(Date.now() + limits.uploadLeaseMs, uploadId, Date.now()).run();
    if (claim.meta.changes !== 1) throw new ApiError("conflict", "The attachment is busy. Try cancelling again shortly.");
    await discardParts(env, upload.id, upload.parts);
    await env.UPLOADS.delete(fileKey(upload.id));
    await env.DB.prepare("UPDATE uploads SET status = 'rejected', reserved = 0, processing_until = NULL, expires_at = ?, cleanup_after = ? WHERE id = ?")
      .bind(Date.now() + 24 * 3_600_000, Date.now() + 24 * 3_600_000, uploadId).run();
  }
  return json({ removed: true });
}
