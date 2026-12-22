import { limits } from "./config";

export type ErrorCode =
  | "bad_request"
  | "unauthorized"
  | "forbidden"
  | "not_found"
  | "conflict"
  | "already_registered"
  | "verification_required"
  | "verification_failed"
  | "login_expired"
  | "licence_required"
  | "banned"
  | "limit_reached"
  | "rate_limited"
  | "cooldown"
  | "uploads_blocked"
  | "too_large"
  | "upgrade_required"
  | "unavailable"
  | "internal";

const statusFor: Record<ErrorCode, number> = {
  bad_request: 400,
  unauthorized: 401,
  forbidden: 403,
  not_found: 404,
  conflict: 409,
  already_registered: 409,
  verification_required: 403,
  verification_failed: 403,
  login_expired: 410,
  licence_required: 403,
  banned: 403,
  limit_reached: 422,
  rate_limited: 429,
  cooldown: 429,
  uploads_blocked: 403,
  too_large: 413,
  upgrade_required: 426,
  unavailable: 503,
  internal: 500,
};

export class ApiError extends Error {
  constructor(
    readonly code: ErrorCode,
    message: string,
    readonly extra: Record<string, unknown> = {},
  ) {
    super(message);
  }
  get status(): number {
    return statusFor[this.code];
  }
}

export function databaseError(error: unknown): ApiError | null {
  if (error instanceof ApiError) return error;
  const message = String(error);
  if (message.includes("mutation_allowed")) return new ApiError("conflict", "This change can no longer be applied safely. Refresh and review the current version.");
  if (message.includes("access:owner")) return new ApiError("forbidden", "The list owner cannot be removed.");
  if (message.includes("access:removed")) return new ApiError("not_found", "This list is unavailable. Ask its owner to invite you again.");
  const capacity = /capacity:([a-z_]+)/.exec(message)?.[1];
  if (!capacity) return null;
  if (capacity === "player_reports") return new ApiError("cooldown", "One report per player per hour.");
  if (capacity === "hourly_reports" || capacity === "waiting_reports") return new ApiError("rate_limited", "The report limit was reached. Try again later.");
  return new ApiError("limit_reached", `The ${capacity.replace(/_/g, " ")} limit was reached. Make room before adding more.`);
}

const baseHeaders = {
  "content-type": "application/json; charset=utf-8",
  "cache-control": "no-store",
  "x-content-type-options": "nosniff",
  "strict-transport-security": "max-age=63072000; includeSubDomains",
  "x-frame-options": "DENY",
  "referrer-policy": "no-referrer",
  "permissions-policy": "geolocation=(), camera=(), microphone=()",
  "cross-origin-opener-policy": "same-origin",
};

export function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: baseHeaders });
}

export function errorResponse(err: ApiError): Response {
  return json({ error: { code: err.code, message: err.message, ...err.extra } }, err.status);
}

async function readBytes(request: Request, maxBytes: number): Promise<Uint8Array> {
  const declared = Number(request.headers.get("content-length") ?? "0");
  if (declared > maxBytes) throw new ApiError("too_large", "Request body is too large.");
  const reader = request.body?.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  if (reader) {
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > maxBytes) {
          await reader.cancel();
          throw new ApiError("too_large", "Request body is too large.");
        }
        chunks.push(value);
      }
    } finally {
      reader.releaseLock();
    }
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes;
}

export async function readForm(request: Request, maxBytes: number = limits.maxBodyBytes): Promise<URLSearchParams> {
  const contentType = request.headers.get("content-type")?.split(";")[0].trim().toLowerCase();
  if (contentType !== "application/x-www-form-urlencoded") throw new ApiError("bad_request", "Use a URL-encoded form.");
  return new URLSearchParams(new TextDecoder().decode(await readBytes(request, maxBytes)));
}

export async function readBody(request: Request, maxBytes: number = limits.maxBodyBytes): Promise<Record<string, unknown>> {
  const raw = new TextDecoder().decode(await readBytes(request, maxBytes));
  if (raw.length === 0) return {};
  if (raw.length > maxBytes) throw new ApiError("bad_request", "Request body is too large.");
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new ApiError("bad_request", "Request body is not valid JSON.");
  }
  if (Array.isArray(parsed) && parsed.length === 0) return {};
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new ApiError("bad_request", "Request body must be a JSON object.");
  }
  return parsed as Record<string, unknown>;
}
