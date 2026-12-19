import type { Env } from "../env";

interface Entry {
  value: string | null;
  metadata: string | null;
  expires_at: number | null;
}

export function oauthStore(env: Env): KVNamespace {
  const legacy = env.OAUTH_KV!;
  const store = {
    async get(key: string, options?: string | { type?: string }) {
      let row = await env.DB.prepare("SELECT value, metadata, expires_at FROM mcp_oauth_state WHERE key = ?").bind(key).first<Entry>();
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
    async put(key: string, value: string, options?: { expiration?: number; expirationTtl?: number; metadata?: unknown }) {
      if (typeof value !== "string") throw new TypeError("OAuth state must be text.");
      const expiresAt = options?.expiration !== undefined ? options.expiration * 1000 : options?.expirationTtl !== undefined ? Date.now() + options.expirationTtl * 1000 : null;
      await env.DB.prepare("INSERT INTO mcp_oauth_state VALUES (?, ?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, metadata = excluded.metadata, expires_at = excluded.expires_at")
        .bind(key, value, options?.metadata === undefined ? null : JSON.stringify(options.metadata), expiresAt).run();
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
