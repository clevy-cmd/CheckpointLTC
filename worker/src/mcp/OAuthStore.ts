import type { Env } from "../env";

interface Entry {
  value: string | null;
  metadata: string | null;
  expires_at: number | null;
}

export function oauthStore(env: Env, options?: {dynamicRegistration?: boolean}): KVNamespace {
  const legacy = env.OAUTH_KV!;
  const store = {
    async get(key: string, options?: string | { type?: string }) {
      let row: Entry | null;
      if (key.startsWith("client:")) {
        // Update the last-use time and read together, so cleanup cannot remove
        // the registration between those steps.
        const results = await env.DB.batch<Entry>([
          env.DB.prepare("UPDATE mcp_client_registrations SET last_used_at = ? WHERE client_key = ?").bind(Date.now(),key),
          env.DB.prepare("SELECT value,metadata,expires_at FROM mcp_oauth_state WHERE key = ?").bind(key),
        ]);
        row=results[1].results[0]??null;
      } else row = await env.DB.prepare("SELECT value, metadata, expires_at FROM mcp_oauth_state WHERE key = ?").bind(key).first<Entry>();
      if (!row) {
        const value = await legacy.get(key);
        if (value === null) return null;
        let expiresAt: number | null = null;
        try {
          const data = JSON.parse(value);
          const seconds = data.expiresAt ?? data.registrationExpiresAt;
          if (typeof seconds === "number") expiresAt = seconds * 1000;
        } catch {}
        await env.DB.prepare("INSERT OR IGNORE INTO mcp_oauth_state VALUES (?, ?, NULL, ?)").bind(key, value, expiresAt).run();
        row = await env.DB.prepare("SELECT value, metadata, expires_at FROM mcp_oauth_state WHERE key = ?").bind(key).first<Entry>();
      }
      if (!row || row.value === null || row.expires_at !== null && row.expires_at <= Date.now()) return null;
      const type = typeof options === "string" ? options : options?.type;
      if (type === "json") return JSON.parse(row.value);
      if (type === "arrayBuffer") return new TextEncoder().encode(row.value).buffer;
      if (type === "stream") return new Response(row.value).body;
      return row.value;
    },
    async put(key: string, value: string, settings?: { expiration?: number; expirationTtl?: number; metadata?: unknown }) {
      if (typeof value !== "string") throw new TypeError("OAuth state must be text.");
      const now=Date.now();
      const expiresAt = settings?.expiration !== undefined ? settings.expiration * 1000 : settings?.expirationTtl !== undefined ? now + settings.expirationTtl * 1000 : null;
      const writes=[env.DB.prepare("INSERT INTO mcp_oauth_state VALUES (?, ?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, metadata = excluded.metadata, expires_at = excluded.expires_at")
        .bind(key, value, settings?.metadata === undefined ? null : JSON.stringify(settings.metadata), expiresAt)];
      if(options?.dynamicRegistration && key.startsWith("client:")) writes.push(env.DB.prepare("INSERT INTO mcp_client_registrations VALUES(?,?,?) ON CONFLICT(client_key) DO UPDATE SET last_used_at=excluded.last_used_at").bind(key,now,now));
      await env.DB.batch(writes);
    },
    async delete(key: string) {
      await env.DB.prepare("INSERT INTO mcp_oauth_state VALUES (?, NULL, NULL, NULL) ON CONFLICT(key) DO UPDATE SET value = NULL, metadata = NULL, expires_at = NULL").bind(key).run();
    },
    async list(options?: { prefix?: string; limit?: number; cursor?: string }) {
      const prefix = options?.prefix || "";
      const after = options?.cursor ? decodeURIComponent(options.cursor) : "";
      const limit = Math.min(1000, Math.max(1, options?.limit || 1000));
      const rows = await env.DB.prepare("SELECT key, metadata, expires_at FROM mcp_oauth_state WHERE value IS NOT NULL AND (expires_at IS NULL OR expires_at > ?) AND substr(key, 1, length(?)) = ? AND key > ? ORDER BY key LIMIT ?")
        .bind(Date.now(), prefix, prefix, after, limit + 1).all<{ key: string; metadata: string | null; expires_at: number | null }>();
      const page = rows.results.slice(0, limit);
      const keys = page.map((row) => ({ name: row.key, ...(row.metadata ? { metadata: JSON.parse(row.metadata) } : {}), ...(row.expires_at ? { expiration: Math.floor(row.expires_at / 1000) } : {}) }));
      return { keys, list_complete: rows.results.length <= limit, cursor: rows.results.length > limit ? encodeURIComponent(page[page.length - 1].key) : undefined, cacheStatus: null };
    },
  };
  return store as unknown as KVNamespace;
}

export async function cleanUnusedClients(env: Env): Promise<void> {
  const now=Date.now();
  const candidates=`SELECT r.client_key FROM mcp_client_registrations r WHERE r.last_used_at < ?
    AND NOT EXISTS(SELECT 1 FROM mcp_oauth_state g WHERE g.key GLOB 'grant:*' AND g.value IS NOT NULL
      AND (g.expires_at IS NULL OR g.expires_at > ?) AND CASE WHEN json_valid(g.value) THEN json_extract(g.value,'$.clientId') IS NULL ELSE 1 END)
    AND NOT EXISTS(SELECT 1 FROM mcp_oauth_state g WHERE g.key GLOB 'grant:*' AND g.value IS NOT NULL
      AND (CASE WHEN json_valid(g.value) THEN json_extract(g.value,'$.clientId') END)=substr(r.client_key,8)
      AND (g.expires_at IS NULL OR g.expires_at > ?)) ORDER BY r.last_used_at,r.client_key LIMIT 200`;
  await env.DB.batch([
    env.DB.prepare(`UPDATE mcp_oauth_state SET value=NULL,metadata=NULL,expires_at=NULL WHERE key IN (${candidates})`).bind(now-30*86_400_000,now,now),
    env.DB.prepare("DELETE FROM mcp_client_registrations WHERE client_key IN (SELECT r.client_key FROM mcp_client_registrations r JOIN mcp_oauth_state s ON s.key=r.client_key WHERE s.value IS NULL ORDER BY r.last_used_at,r.client_key LIMIT 200)"),
  ]);
  // Keep these D1 markers while older code can still read KV. Removing them
  // could make a revoked credential work again after a rollback.
}
