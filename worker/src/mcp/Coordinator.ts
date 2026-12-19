import { DurableObject } from "cloudflare:workers";
import type { Env } from "../env";
import type { Budget } from "./types";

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
    ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS leases (id TEXT PRIMARY KEY, connection TEXT NOT NULL, expires INTEGER NOT NULL)");
  }

  async inspect(specs: Budget[]) {
    return this.usage(specs, Date.now());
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
      return { ok: true as const, lease, usage: this.usage(specs.map((spec) => ({ ...spec, amount: 0 })), now) };
    });
  }

  async release(id: string) {
    this.ctx.storage.sql.exec("DELETE FROM leases WHERE id = ?", id);
  }
}
