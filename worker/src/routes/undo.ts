import type { Caller, Env } from "../env";
import { ApiError } from "../http";
import { bumpRevision, requireWritable } from "../access";
import { activityInsert, activityPrune } from "../activity";
import { limits } from "../config";
import { getListPayload } from "./lists";
import { newId } from "../crypto";
import { requirePermission } from "../mcp/permissions";
import type { McpCaller } from "../mcp/types";
import { requirePeopleOnList } from "./items";

const undoable = [
  "item.added",
  "item.deleted",
  "item.edited",
  "item.checked",
  "item.unchecked",
  "item.moved",
  "item.split",
  "list.renamed",
  "list.autoassign",
];

const columnFor: Record<string, string> = {
  text: "text",
  priority: "priority",
  dueAt: "due_at",
  label: "label",
  section: "section",
  notes: "notes",
  assigneeId: "assignee_id",
  assigneeIds: "assignees",
  link: "link",
};

interface EventRow {
  id: number;
  kind: string;
  item_id: string | null;
  data: string | null;
  created_at: number;
}

export async function undoLast(_request: Request, env: Env, caller: Caller, listId: string): Promise<Response> {
  let access = await requireWritable(env, listId, caller.userId, "editor");
  const event = await env.DB.prepare(
    `SELECT id, kind, item_id, data, created_at FROM activity
      WHERE list_id = ? AND actor_id = ? AND undone = 0 AND created_at > ?
        AND kind IN (${undoable.map(() => "?").join(",")})
      ORDER BY id DESC LIMIT 1`,
  )
    .bind(listId, caller.userId, Date.now() - limits.trashMs, ...undoable)
    .first<EventRow>();
  if (!event) throw new ApiError("not_found", "There is nothing of yours to undo on this list.");

  const data = (event.data ? JSON.parse(event.data) : {}) as Record<string, unknown>;
  const now = Date.now();
  const revert: D1PreparedStatement[] = [];
  const item = event.item_id;
  const checks: D1PreparedStatement[] = [];
  const guardIds: string[] = [];
  const check = (condition: string, ...values: unknown[]) => {
    const id = newId();
    guardIds.push(id);
    const numbered = [...condition.matchAll(/\?(\d+)/g)].map((match) => Number(match[1]));
    if (numbered.length) {
      checks.push(env.DB.prepare(`INSERT INTO mutation_guards (id, ok) SELECT ?${Math.max(...numbered) + 1}, CASE WHEN ${condition} THEN 1 ELSE 0 END`).bind(...values, id));
    } else {
      checks.push(env.DB.prepare(`INSERT INTO mutation_guards (id, ok) SELECT ?, CASE WHEN ${condition} THEN 1 ELSE 0 END`).bind(id, ...values));
    }
  };
  const permission = (name: string, args?: Record<string, unknown>) => {
    if ("connection" in caller) requirePermission(name, JSON.parse((caller as McpCaller).connection.scopes), args);
  };
  const generations = data._undo as Record<string, unknown> | undefined;
  const unchanged = (keys: string[], list = false) => {
    if (!generations || keys.some((key) => !Number.isSafeInteger(generations[key]))) {
      throw new ApiError("conflict", "This older change does not contain enough information to undo safely. Edit the current value directly.");
    }
    check(`EXISTS (SELECT 1 FROM ${list ? "list" : "item"}_field_generations WHERE ${list ? "list" : "item"}_id = ? AND ${keys.map((key) => `${key} = ?`).join(" AND ")})`,
      list ? listId : item, ...keys.map((key) => generations[key]));
  };
  if (event.kind.startsWith("list.")) access = await requireWritable(env, listId, caller.userId, "admin");
  check(`EXISTS (SELECT 1 FROM lists l WHERE l.id = ?1 AND l.deleted_at IS NULL AND l.archived_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM list_removals r WHERE r.list_id = l.id AND r.user_id = ?2)
    AND (l.owner_id = ?2 OR EXISTS (SELECT 1 FROM members m WHERE m.list_id = l.id AND m.user_id = ?2 AND m.role IN ${event.kind.startsWith("list.") ? "('admin')" : "('admin','editor')"})))`, listId, caller.userId);
  if (item) check("EXISTS (SELECT 1 FROM items WHERE id = ? AND list_id = ? AND (deleted_at IS NOT NULL) = ?)", item, listId, event.kind === "item.deleted" ? 1 : 0);

  switch (event.kind) {
    case "item.added":
      permission("deleteTask");
      unchanged(["text", "notes", "priority", "dueAt", "label", "section", "assigneeIds", "link", "done", "position", "deleted"]);
      check("NOT EXISTS (SELECT 1 FROM comments WHERE item_id = ?) AND NOT EXISTS (SELECT 1 FROM activity WHERE list_id = ? AND item_id = ? AND id > ? AND actor_id <> ?)", item, listId, item, event.id, caller.userId);
      revert.push(env.DB.prepare("UPDATE items SET deleted_at = ?, version = version + 1, updated_at = ?, updated_by = ? WHERE id = ? AND deleted_at IS NULL").bind(now, now, caller.userId, item));
      break;
    case "item.deleted":
      permission("restoreTask");
      unchanged(["deleted"]);
      check("NOT EXISTS (SELECT 1 FROM activity WHERE list_id = ? AND item_id = ? AND id > ? AND kind IN ('item.restored','item.deleted'))", listId, item, event.id);
      revert.push(env.DB.prepare("UPDATE items SET deleted_at = NULL, version = version + 1, updated_at = ?, updated_by = ? WHERE id = ?").bind(now, caller.userId, item));
      break;
    case "item.checked":
    case "item.unchecked":
      permission("setTaskDone");
      unchanged(["done", "deleted"]);
      check("EXISTS (SELECT 1 FROM items WHERE id = ? AND done = ?)", item, event.kind === "item.checked" ? 1 : 0);
      revert.push(
        env.DB.prepare("UPDATE items SET done = ?, version = version + 1, updated_at = ?, updated_by = ? WHERE id = ?").bind(
          event.kind === "item.checked" ? 0 : 1,
          now,
          caller.userId,
          item,
        ),
      );
      break;
    case "item.edited": {
      const changes = (data.changes ?? {}) as Record<string, { from: unknown; to?: unknown }>;
      const keys = Object.keys(changes).filter((key) => columnFor[key]);
      permission("updateTask", { assigneeIds: keys.includes("assigneeIds") ? [] : undefined });
      unchanged([...keys, "deleted"]);
      for (const key of keys) {
        if (!("to" in changes[key])) throw new ApiError("conflict", "This older change does not contain enough information to undo safely.");
        const to = changes[key].to;
        const expected = key === "assigneeIds" ? (Array.isArray(to) && to.length ? JSON.stringify(to) : null) : key === "link" && to != null ? JSON.stringify(to) : (to ?? null);
        check(`EXISTS (SELECT 1 FROM items WHERE id = ? AND ${columnFor[key]} IS ?)`, item, expected);
      }
      if (keys.includes("assigneeId")) throw new ApiError("conflict", "This legacy assignment change must be edited directly.");
      if (keys.includes("assigneeIds")) {
        const previous = changes.assigneeIds.from;
        await requirePeopleOnList(env, access, Array.isArray(previous) ? previous as number[] : []);
      }
      if (keys.length === 0) throw new ApiError("not_found", "There is nothing of yours to undo on this list.");
      const sets = keys.map((key) => `${columnFor[key]} = ?`).join(", ");
      const values = keys.map((key) => {
        const from = changes[key].from;
        if (key === "assigneeIds") return Array.isArray(from) && from.length > 0 ? JSON.stringify(from) : null;
        return key === "link" && from !== null && from !== undefined ? JSON.stringify(from) : (from ?? null);
      });
      revert.push(
        env.DB.prepare(`UPDATE items SET ${sets}, version = version + 1, updated_at = ?, updated_by = ? WHERE id = ?`).bind(...values, now, caller.userId, item),
      );
      break;
    }
    case "item.moved": {
      const from = (data.from ?? {}) as { position?: number; section?: string | null };
      const to = data.to as { position?: number; section?: string | null } | undefined;
      permission("moveTask");
      unchanged(["position", "section", "deleted"]);
      if (!to || typeof to.position !== "number") throw new ApiError("conflict", "This older move cannot be undone safely.");
      check("EXISTS (SELECT 1 FROM items WHERE id = ? AND position IS ? AND section IS ?)", item, to.position, to.section ?? null);
      revert.push(
        env.DB.prepare("UPDATE items SET position = ?, section = ?, version = version + 1, updated_at = ?, updated_by = ? WHERE id = ?").bind(
          from.position ?? 0,
          from.section ?? null,
          now,
          caller.userId,
          item,
        ),
      );
      break;
    }
    case "item.split": {
      const added = Array.isArray(data.added) ? data.added.filter((id): id is string => typeof id === "string").slice(0, 50) : [];
      permission("splitTask");
      unchanged(["text", "deleted"]);
      if (added.length) permission("deleteTask");
      check("EXISTS (SELECT 1 FROM items WHERE id = ? AND text IS ?)", item, data.to ?? null);
      check(`(SELECT COUNT(*) FROM items WHERE list_id = ? AND id IN (SELECT value FROM json_each(?)) AND deleted_at IS NULL AND version = 1) = ?
        AND NOT EXISTS (SELECT 1 FROM comments WHERE item_id IN (SELECT value FROM json_each(?)))`, listId, JSON.stringify(added), added.length, JSON.stringify(added));
      check(`NOT EXISTS (SELECT 1 FROM item_field_generations WHERE item_id IN (SELECT value FROM json_each(?))
        AND (text + notes + priority + dueAt + label + section + assigneeIds + link + done + position + deleted) > 0)`, JSON.stringify(added));
      revert.push(
        env.DB.prepare("UPDATE items SET text = ?, version = version + 1, updated_at = ?, updated_by = ? WHERE id = ?").bind(String(data.from ?? ""), now, caller.userId, item),
      );
      if (added.length > 0) {
        const marks = added.map(() => "?").join(",");
        revert.push(
          env.DB.prepare(`UPDATE items SET deleted_at = ?, version = version + 1, updated_at = ?, updated_by = ? WHERE list_id = ? AND deleted_at IS NULL AND id IN (${marks})`).bind(now, now, caller.userId, listId, ...added),
          env.DB.prepare(`UPDATE activity SET undone = 1 WHERE list_id = ? AND kind = 'item.added' AND item_id IN (${marks})`).bind(listId, ...added),
        );
      }
      break;
    }
    case "list.autoassign": {
      const from = Array.isArray(data.from) ? data.from.filter((id): id is number => Number.isSafeInteger(id)) : [];
      permission("setAutoAssignees");
      unchanged(["autoAssignees"], true);
      await requirePeopleOnList(env, access, from);
      if (!Array.isArray(data.to)) throw new ApiError("conflict", "This older assignment change cannot be undone safely.");
      check("EXISTS (SELECT 1 FROM lists WHERE id = ? AND COALESCE(auto_assignees, '[]') = ?)", listId, JSON.stringify(data.to));
      check("NOT EXISTS (SELECT 1 FROM list_removals WHERE list_id = ? AND user_id IN (SELECT value FROM json_each(?)))", listId, JSON.stringify(from));
      revert.push(env.DB.prepare("UPDATE lists SET auto_assignees = ? WHERE id = ?").bind(from.length ? JSON.stringify(from) : null, listId));
      break;
    }
    case "list.renamed":
      permission("renameList");
      unchanged(["title"], true);
      if (typeof data.to !== "string") throw new ApiError("conflict", "This older rename cannot be undone safely.");
      check("EXISTS (SELECT 1 FROM lists WHERE id = ? AND title IS ?)", listId, data.to);
      revert.push(env.DB.prepare("UPDATE lists SET title = ? WHERE id = ?").bind(String(data.from ?? ""), listId));
      break;
  }

  await env.DB.batch([
    env.DB.prepare("UPDATE activity SET undone = 1 WHERE id = ? AND undone = 0").bind(event.id),
    env.DB.prepare("INSERT INTO mutation_guards (id, ok) VALUES (?, CASE WHEN changes() = 1 THEN 1 ELSE 0 END)").bind(`undo:${event.id}`),
    ...checks,
    ...revert,
    bumpRevision(env, listId),
    activityInsert(env, {
      listId,
      actorId: caller.userId,
      kind: "undo",
      itemId: item,
      data: { of: event.kind, text: data.text ?? data.from ?? null },
    }),
    activityPrune(env, listId),
    env.DB.prepare("DELETE FROM mutation_guards WHERE id IN (SELECT value FROM json_each(?))").bind(JSON.stringify([`undo:${event.id}`, ...guardIds])),
  ]);
  return getListPayload(env, listId, caller.userId);
}
