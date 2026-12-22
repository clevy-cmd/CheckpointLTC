import type { Caller, Env } from "../env";
import { ApiError, json, readBody } from "../http";
import { requireRole, type ListRow } from "../access";
import { newId, newShareCode } from "../crypto";
import { labels, limits } from "../config";
import * as v from "../validate";
import { completedOperation, operationFor, recordOperation, type Operation } from "../operations";
import { getListPayload } from "./lists";
import { activityInsert, activityPrune } from "../activity";

function localId(value: unknown): string {
  if (typeof value !== "string" || !/^local-(list|task):[A-Za-z0-9:-]{6,100}$/.test(value)) {
    throw new ApiError("bad_request", "Invalid local identity.");
  }
  return value;
}

function binding(id: string): Operation {
  return { key: `local:${id}`, kind: "localBinding", fingerprint: id };
}

function object(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new ApiError("bad_request", "Expected an object.");
  return value as Record<string, unknown>;
}

async function allowed(env: Env, caller: Caller): Promise<void> {
  if (env.environmentName === "production" && env.localWorkspacesEnabled !== "true") throw new ApiError("unavailable", "Local workspaces are not available on this server yet.");
  if (caller.listScope != null) throw new ApiError("forbidden", "Use your Studio account to consolidate local work.");
}

export async function bindings(request: Request, env: Env, caller: Caller): Promise<Response> {
  await allowed(env, caller);
  const body = await readBody(request, 128 * 1024);
  if (!Array.isArray(body.ids) || body.ids.length > 1000) throw new ApiError("bad_request", "Choose up to 1000 local identities.");
  const ids = body.ids.map(localId);
  const found = await env.DB.prepare("SELECT operation_key,resource_id FROM business_operations WHERE user_id = ? AND kind = 'localBinding' AND operation_key IN (SELECT value FROM json_each(?))")
    .bind(caller.userId, JSON.stringify(ids.map((id) => binding(id).key))).all<{ operation_key: string; resource_id: string }>();
  return json({ bindings: Object.fromEntries(found.results.map((row) => [row.operation_key.slice(6), row.resource_id])) });
}

export async function step(request: Request, env: Env, caller: Caller): Promise<Response> {
  await allowed(env, caller);
  const body = await readBody(request, 96 * 1024);
  const operation = await operationFor(request, "localConsolidation", body);
  if (!operation) throw new ApiError("bad_request", "A saved consolidation request identifier is required.");
  const sourceList = localId(body.localListId);
  if (!sourceList.startsWith("local-list:")) throw new ApiError("bad_request", "Expected a local list identity.");
  const tasks = body.tasks === undefined ? [] : body.tasks;
  if (!Array.isArray(tasks) || tasks.length > 10) throw new ApiError("bad_request", "A consolidation step can contain up to 10 tasks.");
  const changesTasks = tasks.some((raw) => object(raw).kind !== "matchItem");
  const mapped = await completedOperation(env, caller, binding(sourceList));
  const replay = await completedOperation(env, caller, operation);
  const requested = body.remoteListId === undefined ? null : v.idText(body.remoteListId, "remoteListId");
  if (mapped && requested && mapped !== requested) throw new ApiError("conflict", "This local list is already associated with another online list.");
  const listId = replay ?? requested ?? mapped ?? newId();
  const result = async () => {
    const row = await env.DB.prepare("SELECT * FROM lists WHERE id = ? AND owner_id = ?").bind(listId, caller.userId).first<ListRow>();
    if (!row) throw new ApiError("conflict", "The earlier consolidation result is unavailable. Your local work has been kept.");
    const ids = tasks.map((raw) => localId(object(raw).localItemId));
    const found = await env.DB.prepare("SELECT operation_key,resource_id FROM business_operations WHERE user_id = ? AND kind = 'localBinding' AND operation_key IN (SELECT value FROM json_each(?))")
      .bind(caller.userId, JSON.stringify(ids.map((id) => binding(id).key))).all<{ operation_key: string; resource_id: string }>();
    return json({ committed: true, deleted: row.deleted_at !== null, listId, bindings: { [sourceList]: listId, ...Object.fromEntries(found.results.map((entry) => [entry.operation_key.slice(6), entry.resource_id])) }, detail: row.deleted_at === null ? await (await getListPayload(env, listId, caller.userId)).json() : null });
  };
  if (replay) return result();
  const existing = requested ?? mapped;
  const now = Date.now();
  const guardId = newId();
  const statements: D1PreparedStatement[] = [recordOperation(env, caller, operation, listId)];
  const listFields = body.listFields === undefined ? {} : object(body.listFields);
  for (const field of Object.keys(listFields)) if (!["title", "archived", "placeId"].includes(field)) throw new ApiError("bad_request", "Unknown list field.");
  const title = listFields.title === undefined ? undefined : v.text(listFields.title, "Title", limits.titleMaxLength);
  const archived = listFields.archived === undefined ? undefined : v.bool(listFields.archived, "archived");
  const place = listFields.placeId === undefined ? undefined : listFields.placeId === null ? null : v.userId(listFields.placeId, "placeId");
  if (existing) {
    const access = await requireRole(env, listId, caller.userId, "owner");
    const revision = v.positiveInt(body.expectedRevision, "expectedRevision");
    if (access.list.archived_at !== null && changesTasks && archived !== false) throw new ApiError("conflict", "This list is archived. Review unarchiving it before consolidating tasks.");
    statements.push(env.DB.prepare(`UPDATE lists SET revision=revision+1,updated_at=?1 WHERE id=?2 AND owner_id=?3 AND deleted_at IS NULL AND revision=?4 AND (?5=1 OR archived_at IS NULL OR ?6=0)`)
      .bind(now, listId, caller.userId, revision, archived === false ? 1 : 0, changesTasks ? 1 : 0));
    statements.push(env.DB.prepare("INSERT INTO mutation_guards(id,ok) VALUES(?,CASE WHEN changes()=1 THEN 1 ELSE 0 END)").bind(guardId));
  } else {
    if (!title) throw new ApiError("bad_request", "A new list needs a title.");
    statements.push(env.DB.prepare("INSERT INTO lists(id,owner_id,title,share_code,revision,created_at,updated_at) VALUES(?,?,?,?,1,?,?)")
      .bind(listId, caller.userId, title, newShareCode(), now, now));
  }
  if (!mapped) statements.push(recordOperation(env, caller, binding(sourceList), listId));
  const listSets: string[] = [];
  const listValues: (string | number | null)[] = [];
  if (title !== undefined) { listSets.push("title=?"); listValues.push(title); }
  if (archived !== undefined) { listSets.push("archived_at=?"); listValues.push(archived ? now : null); }
  if (place !== undefined) { listSets.push("place_id=?"); listValues.push(place); }
  if (body.deleteList !== undefined) {
    if (v.bool(body.deleteList, "deleteList")) {
      if (tasks.length) throw new ApiError("bad_request", "A list deletion cannot also change tasks.");
      listSets.push("deleted_at=?"); listValues.push(now);
    }
  }
  if (listSets.length) statements.push(env.DB.prepare(`UPDATE lists SET ${listSets.join(",")} WHERE id=?`).bind(...listValues, listId));
  const seen = new Set<string>();
  const targets = new Set<string>();
  const references: { id: string; version: number }[] = [];
  const taskStart = statements.length;
  for (const raw of tasks) {
    const task = object(raw);
    const source = localId(task.localItemId);
    if (!source.startsWith("local-task:") || seen.has(source)) throw new ApiError("bad_request", "Choose each local task once per step.");
    seen.add(source);
    const kind = v.oneOf(task.kind, "kind", ["addItem", "updateItem", "deleteItem", "matchItem"] as const);
    const prior = await completedOperation(env, caller, binding(source));
    const target = task.remoteItemId === undefined ? prior : v.idText(task.remoteItemId, "remoteItemId");
    if (prior && target !== prior) throw new ApiError("conflict", "This local task already has a different online identity.");
    if (kind === "addItem" && prior) throw new ApiError("conflict", "This task was already consolidated. Refresh the comparison before continuing.");
    const itemId = target ?? newId();
    if (targets.has(itemId)) throw new ApiError("bad_request", "Choose each online task once per step.");
    targets.add(itemId);
    if (kind !== "addItem" && !target) throw new ApiError("bad_request", "An existing task identity is required.");
    const fields = task.fields === undefined ? {} : object(task.fields);
    const columns: string[] = [];
    const values: (string | number | null)[] = [];
    for (const [field, input] of Object.entries(fields)) {
      let column: string;
      let value: string | number | null;
      switch (field) {
        case "text": column = "text"; value = v.text(input, "Task", limits.itemMaxLength); break;
        case "done": column = "done"; value = v.bool(input, "done") ? 1 : 0; break;
        case "priority": column = "priority"; value = v.priority(input); break;
        case "dueAt": column = "due_at"; value = v.timestamp(input, "dueAt"); break;
        case "label": column = "label"; value = input === null ? null : v.oneOf(input, "label", labels); break;
        case "section": column = "section"; value = v.optionalText(input, "Section", limits.sectionMaxLength); break;
        case "notes": column = "notes"; value = v.optionalText(input, "Notes", limits.notesMaxLength); break;
        case "link": column = "link"; value = input === null ? null : JSON.stringify(v.link(input, limits.linkMaxLength)); break;
        case "position":
          if (typeof input !== "number" || !Number.isFinite(input)) throw new ApiError("bad_request", "Invalid task position.");
          column = "position"; value = input; break;
        case "assigneeIds":
          if (!Array.isArray(input) || input.length !== 0) throw new ApiError("bad_request", "Assign people online after consolidating.");
          continue;
        default: throw new ApiError("bad_request", "Unknown task field.");
      }
      columns.push(column); values.push(value);
    }
    if (kind === "addItem") {
      if (!columns.includes("text")) throw new ApiError("bad_request", "A new task needs text.");
      if (!columns.includes("position")) { columns.push("position"); values.push(now); }
      statements.push(env.DB.prepare(`INSERT INTO items(id,list_id,created_by,updated_by,created_at,updated_at,${columns.join(",")}) VALUES(?,?,?,?,?,?,${values.map(() => "?").join(",")})`)
        .bind(itemId, listId, caller.userId, caller.userId, now, now, ...values));
    } else {
      const version = v.positiveInt(task.expectedVersion, "expectedVersion");
      references.push({ id: itemId, version });
      const sets = columns.map((column) => `${column}=?`);
      if (kind === "deleteItem") { sets.push("deleted_at=?"); values.push(now); }
      if (kind !== "matchItem") sets.push("version=version+1", "updated_by=?", "updated_at=?");
      const updateValues = kind === "matchItem" ? [] : [caller.userId, now];
      if (kind !== "matchItem") statements.push(env.DB.prepare(`UPDATE items SET ${sets.join(",")} WHERE id=? AND list_id=? AND version=? AND deleted_at IS NULL`)
        .bind(...values, ...updateValues, itemId, listId, version));
    }
    if (!prior) statements.push(recordOperation(env, caller, binding(source), itemId));
  }
  if (references.length) {
    const versionGuard = newId();
    statements.splice(taskStart, 0, env.DB.prepare(`INSERT INTO mutation_guards(id,ok) VALUES(?,CASE WHEN
      (SELECT COUNT(*) FROM items i JOIN json_each(?) r ON i.id=json_extract(r.value,'$.id')
       WHERE i.list_id=? AND i.version=json_extract(r.value,'$.version') AND i.deleted_at IS NULL)=? THEN 1 ELSE 0 END)`)
      .bind(versionGuard, JSON.stringify(references), listId, references.length));
    statements.push(env.DB.prepare("DELETE FROM mutation_guards WHERE id=?").bind(versionGuard));
  }
  statements.push(activityInsert(env, { listId, actorId: caller.userId, kind: "list.imported", data: { title: title ?? "Local workspace", items: tasks.length, source: "local" } }), activityPrune(env, listId));
  if (existing) statements.push(env.DB.prepare("DELETE FROM mutation_guards WHERE id=?").bind(guardId));
  try {
    await env.DB.batch(statements);
  } catch (error) {
    if (await completedOperation(env, caller, operation)) return result();
    if (String(error).includes("mutation_allowed") || String(error).includes("business_operations")) throw new ApiError("conflict", "The online work changed. Refresh the consolidation review; your local work has been kept.");
    throw error;
  }
  return result();
}
