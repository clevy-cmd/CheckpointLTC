import { DurableObject } from "cloudflare:workers";
import type { Env } from "../env";
import type { Budget } from "./types";

interface RuntimeSocket {
  userId: number;
  runtimeId: string;
  sessionId: string;
  openedAt: number;
}

export class McpCoordinator extends DurableObject<Env> {
  private usage(specs: Budget[], now: number) {
    return specs.map((spec) => {
      const events = (this.ctx.storage.sql.exec<{ at: number; amount: number }>(
        "SELECT at, amount FROM events WHERE bucket = ? AND at > ? ORDER BY at",
        spec.key, now - spec.windowMs,
      ).toArray());
      const used = events.reduce((sum, event) => sum + event.amount, 0);
      let released = 0;
      let retryAt = now;
      for (const event of events) {
        if (used - released + spec.amount <= spec.limit) break;
        released += event.amount;
        retryAt = event.at + spec.windowMs;
      }
      return {
        key: spec.key, label: spec.label, limit: spec.limit, used,
        remaining: Math.max(0, spec.limit - used), windowMs: spec.windowMs,
        resetsAt: events[0] ? events[0].at + spec.windowMs : now,
        retryAfterMs: Math.max(0, retryAt - now),
      };
    });
  }

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS events (bucket TEXT NOT NULL, at INTEGER NOT NULL, amount INTEGER NOT NULL)");
    ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS events_bucket ON events(bucket, at)");
    ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS events_at ON events(at)");
    ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS leases (id TEXT PRIMARY KEY, connection TEXT NOT NULL, expires INTEGER NOT NULL)");
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("checkpoint:ping", "checkpoint:pong"));
  }

  // The management handler checks login before forwarding here. Pass runtime
  // IDs, not credentials, in the URL or WebSocket attachment.
  async fetch(request: Request): Promise<Response> {
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response("Upgrade required", { status: 426 });
    const userId = Number(request.headers.get("x-runtime-user"));
    const runtimeId = request.headers.get("x-runtime-id") || "";
    const sessionId = request.headers.get("x-runtime-session") || "";
    if (!Number.isSafeInteger(userId) || userId <= 0 || !this.env.MCP_COORDINATOR ||
      !this.ctx.id.equals(this.env.MCP_COORDINATOR.idFromName(String(userId)))) return new Response("Not found", { status: 404 });
    const allowed = await this.env.DB.prepare(`SELECT 1 AS ok FROM mcp_runtimes r JOIN sessions s ON s.id = r.session_id
      WHERE r.id = ? AND r.user_id = ? AND r.session_id = ? AND s.user_id = r.user_id
        AND NOT EXISTS (SELECT 1 FROM bans b WHERE b.user_id = r.user_id AND b.lifted_at IS NULL AND b.level IN ('full','illegal'))`)
      .bind(runtimeId, userId, sessionId).first();
    if (!allowed) return new Response("Not found", { status: 404 });
    await this.env.DB.prepare("UPDATE mcp_runtimes SET last_seen_at = ? WHERE id = ? AND session_id = ?")
      .bind(Date.now(), runtimeId, sessionId).run();
    for (const socket of this.ctx.getWebSockets(runtimeId)) socket.close(1000, "Reconnected");
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    server.serializeAttachment({ userId, runtimeId, sessionId, openedAt: Date.now() } satisfies RuntimeSocket);
    this.ctx.acceptWebSocket(server, [runtimeId]);
    server.send("checkpoint:work");
    return new Response(null, { status: 101, webSocket: client });
  }

  async runtimeOnline(runtimeId: string, sessionId: string): Promise<boolean> {
    return this.ctx.getWebSockets(runtimeId).some((socket) => {
      const attachment = socket.deserializeAttachment() as RuntimeSocket | null;
      const last = this.ctx.getWebSocketAutoResponseTimestamp(socket)?.getTime() ?? attachment?.openedAt ?? 0;
      return socket.readyState === WebSocket.OPEN && attachment?.sessionId === sessionId && Date.now() - last < 45_000;
    });
  }

  async liveRuntimes(): Promise<string[]> {
    const live = new Set<string>();
    for (const socket of this.ctx.getWebSockets()) {
      const attachment = socket.deserializeAttachment() as RuntimeSocket | null;
      const last = this.ctx.getWebSocketAutoResponseTimestamp(socket)?.getTime() ?? attachment?.openedAt ?? 0;
      if (attachment && socket.readyState === WebSocket.OPEN && Date.now() - last < 45_000) live.add(attachment.runtimeId);
    }
    return [...live];
  }

  async hintRuntime(runtimeId: string): Promise<void> {
    for (const socket of this.ctx.getWebSockets(runtimeId)) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      try { socket.send("checkpoint:work"); } catch { socket.close(1011, "Reconnect"); }
    }
  }

  async webSocketMessage(socket: WebSocket, _message: string | ArrayBuffer): Promise<void> {
    // Heartbeats do not wake this object. Commands and results still go
    // through the authenticated HTTP claim/finish routes.
    socket.close(1008, "Unsupported message");
  }

  async webSocketClose(socket: WebSocket, code: number, reason: string): Promise<void> {
    if (code >= 1000 && code < 5000 && ![1004, 1005, 1006, 1015].includes(code)) socket.close(code, reason);
    else socket.close();
  }

  async webSocketError(socket: WebSocket): Promise<void> {
    socket.close(1011, "Reconnect");
  }

  async inspect(specs: Budget[]) {
    return this.usage(specs, Date.now());
  }

  async inspectMany(groups: Budget[][]) {
    const unique = new Map<string, Budget>();
    const key = (spec: Budget) => `${spec.key}:${spec.windowMs}:${spec.limit}:${spec.amount}`;
    for (const specs of groups) for (const spec of specs) unique.set(key(spec), spec);
    const values = [...unique.values()];
    const sampled = this.usage(values, Date.now());
    const byKey = new Map(values.map((spec, index) => [key(spec), sampled[index]]));
    return groups.map((specs) => specs.map((spec) => byKey.get(key(spec))!));
  }

  async concurrency(connectionId?: string) {
    const rows = this.ctx.storage.sql.exec<{ total: number; mine: number }>(
      "SELECT COUNT(*) AS total, COALESCE(SUM(connection = ?), 0) AS mine FROM leases WHERE expires > ?", connectionId || "", Date.now(),
    ).one();
    return { account: { used: rows.total, limit: 8, remaining: Math.max(0, 8 - rows.total) }, ...(connectionId ? { connection: { used: rows.mine, limit: 4, remaining: Math.max(0, 4 - rows.mine) } } : {}) };
  }

  async take(specs: Budget[], connectionId?: string) {
    const now = Date.now();
    return this.ctx.storage.transactionSync(() => {
      this.ctx.storage.sql.exec("DELETE FROM events WHERE at <= ?", now - 86_400_000);
      this.ctx.storage.sql.exec("DELETE FROM leases WHERE expires <= ?", now);
      const usage = this.usage(specs, now);
      const blocked = usage.find((entry, index) => entry.used + specs[index].amount > entry.limit);
      if (blocked) return { ok: false as const, blocked, usage };
      if (connectionId) {
        const rows = this.ctx.storage.sql.exec<{ total: number; mine: number }>(
          "SELECT COUNT(*) AS total, COALESCE(SUM(connection = ?), 0) AS mine FROM leases", connectionId,
        ).one();
        if (rows.total >= 8 || rows.mine >= 4) {
          return { ok: false as const, blocked: { label: "Concurrent requests", retryAfterMs: 1000 }, usage };
        }
      }
      for (const spec of specs) {
        if (spec.amount > 0) this.ctx.storage.sql.exec("INSERT INTO events VALUES (?, ?, ?)", spec.key, now, spec.amount);
      }
      const lease = connectionId ? crypto.randomUUID() : null;
      if (lease) this.ctx.storage.sql.exec("INSERT INTO leases VALUES (?, ?, ?)", lease, connectionId!, now + 120_000);
      return { ok: true as const, lease };
    });
  }

  async release(id: string) {
    this.ctx.storage.sql.exec("DELETE FROM leases WHERE id = ?", id);
  }
}
