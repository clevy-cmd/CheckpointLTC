import type { Caller, Env } from "../env";
import { ApiError, json, readBody } from "../http";
import { bumpRevision, bumpRevisionIfChanged, requireRole, type Access, type MemberRole } from "../access";
import { userExists } from "../users";
import { limits } from "../config";
import * as v from "../validate";
import { recordActivity } from "../activity";
import { notify } from "../notifications";
import { newId } from "../crypto";

type Table = "members" | "assignments";

async function requireRealOtherUser(env: Env, caller: Caller, target: number, ownerId: number): Promise<void> {
  if (target === ownerId || target === caller.userId) {
    throw new ApiError("bad_request", "The owner already has full access.");
  }
  if (!(await userExists(env, target))) throw new ApiError("bad_request", "No Roblox account has that UserId.");
}

async function requireRoom(env: Env, table: Table, listId: string, target: number, max: number): Promise<void> {
  const row = await env.DB.prepare(
    `SELECT COUNT(*) AS n, EXISTS (SELECT 1 FROM ${table} WHERE list_id = ?1 AND user_id = ?2) AS present
       FROM ${table} WHERE list_id = ?1`,
  )
    .bind(listId, target)
    .first<{ n: number; present: number }>();
  if (!row?.present && (row?.n ?? 0) >= max) throw new ApiError("limit_reached", `This list is limited to ${max} people here.`);
}

async function currentRole(env: Env, listId: string, target: number): Promise<MemberRole | null> {
  const row = await env.DB.prepare("SELECT role FROM members WHERE list_id = ? AND user_id = ?")
    .bind(listId, target)
    .first<{ role: MemberRole }>();
  return row?.role ?? null;
}

function requireCanManage(access: Access, targetRole: MemberRole | null, newRole: MemberRole | null): void {
  if (access.role === "owner") return;
  if (targetRole === "admin" || newRole === "admin") throw new ApiError("forbidden", "Only the owner can add or remove admins.");
}

function memberGuard(env: Env, caller: Caller, listId: string, target: number, newRole: MemberRole | null, self = false) {
  const id = newId();
  const statement = env.DB.prepare(`INSERT INTO mutation_guards(id,ok) VALUES (?1,CASE WHEN EXISTS (
    SELECT 1 FROM lists l WHERE l.id=?2 AND l.deleted_at IS NULL AND l.owner_id<>?4
      AND NOT EXISTS (SELECT 1 FROM list_removals r WHERE r.list_id=l.id AND r.user_id=?3)
      AND (l.owner_id=?3 OR
        (?5=1 AND ?3=?4 AND (
          EXISTS (SELECT 1 FROM members m WHERE m.list_id=l.id AND m.user_id=?3) OR
          EXISTS (SELECT 1 FROM assignments a WHERE a.list_id=l.id AND a.user_id=?3) OR
          EXISTS (SELECT 1 FROM visits v WHERE v.list_id=l.id AND v.user_id=?3) OR
          EXISTS (SELECT 1 FROM item_assignees ia JOIN items i ON i.id=ia.item_id WHERE ia.list_id=l.id AND ia.user_id=?3 AND i.deleted_at IS NULL)
        )) OR
        (?6=1 AND EXISTS (SELECT 1 FROM members actor WHERE actor.list_id=l.id AND actor.user_id=?3 AND actor.role='admin')
          AND NOT EXISTS (SELECT 1 FROM members protected WHERE protected.list_id=l.id AND protected.user_id=?4 AND protected.role='admin')))
    ) THEN 1 ELSE 0 END)`)
    .bind(id, listId, caller.userId, target, self ? 1 : 0, newRole === "admin" ? 0 : 1);
  return { statement, release: env.DB.prepare("DELETE FROM mutation_guards WHERE id=?").bind(id) };
}

export async function putMember(request: Request, env: Env, caller: Caller, listId: string, rawUser: string) {
  const access = await requireRole(env, listId, caller.userId, "admin");
  const target = v.userId(rawUser);
  const body = await readBody(request);
  const role = body.role === undefined ? "editor" : v.memberRole(body.role);
  await requireRealOtherUser(env, caller, target, access.list.owner_id);
  const before = await currentRole(env, listId, target);
  requireCanManage(access, before, role);
  await requireRoom(env, "members", listId, target, limits.membersPerList);
  const guard = memberGuard(env, caller, listId, target, role);
  const statements = [
    guard.statement,
    env.DB.prepare("DELETE FROM list_removals WHERE list_id = ? AND user_id = ?").bind(listId, target),
    env.DB.prepare(
      `INSERT INTO members (list_id, user_id, role, added_at) VALUES (?, ?, ?, ?)
       ON CONFLICT (list_id, user_id) DO UPDATE SET role = excluded.role`,
    ).bind(listId, target, role, Date.now()),
    bumpRevision(env, listId),
    ...recordActivity(env, {
      listId,
      actorId: caller.userId,
      kind: before ? "member.changed" : "member.added",
      data: { userId: target, role, from: before },
    }),
  ];
  if (!before) statements.push(notify(env, target, listId, null, caller.userId, "list.shared", { title: access.list.title, role }));
  statements.push(guard.release);
  await env.DB.batch(statements);
  return json({ userId: target, role });
}

export async function deleteMember(_request: Request, env: Env, caller: Caller, listId: string, rawUser: string) {
  const target = v.userId(rawUser);
  const self = target === caller.userId;
  const access = await requireRole(env, listId, caller.userId, self ? "viewer" : "admin");
  if (target === access.list.owner_id) throw new ApiError("forbidden", "The list owner cannot be removed.");
  if (!self) requireCanManage(access, await currentRole(env, listId, target), null);
  const guard = memberGuard(env, caller, listId, target, null, self);
  await env.DB.batch([
    guard.statement,
    ...(!self ? [
      env.DB.prepare("INSERT INTO list_removals VALUES (?, ?, ?, ?) ON CONFLICT(list_id, user_id) DO UPDATE SET removed_by = excluded.removed_by, removed_at = excluded.removed_at")
        .bind(listId, target, caller.userId, Date.now()),
      env.DB.prepare("DELETE FROM visits WHERE list_id = ? AND user_id = ?").bind(listId, target),
      env.DB.prepare("DELETE FROM assignments WHERE list_id = ? AND user_id = ?").bind(listId, target),
      env.DB.prepare("DELETE FROM presence WHERE list_id = ? AND user_id = ?").bind(listId, target),
      env.DB.prepare(`UPDATE items SET
        assignees = NULLIF((SELECT json_group_array(value) FROM json_each(COALESCE(items.assignees, json_array(items.assignee_id))) WHERE value IS NOT NULL AND value <> ?2), '[]'),
        assignee_id = (SELECT value FROM json_each(COALESCE(items.assignees, json_array(items.assignee_id))) WHERE value IS NOT NULL AND value <> ?2 LIMIT 1),
        version = version + 1, updated_by = ?4, updated_at = ?3
        WHERE list_id = ?1 AND (assignee_id = ?2 OR EXISTS (SELECT 1 FROM json_each(items.assignees) WHERE value = ?2))`)
        .bind(listId, target, Date.now(), caller.userId),
      env.DB.prepare(`UPDATE lists SET auto_assignees = NULLIF((SELECT json_group_array(value) FROM json_each(COALESCE(auto_assignees, '[]')) WHERE value <> ?2), '[]') WHERE id = ?1`)
        .bind(listId, target),
    ] : []),
    env.DB.prepare("DELETE FROM members WHERE list_id = ? AND user_id = ?").bind(listId, target),
    bumpRevision(env, listId),
    ...recordActivity(env, { listId, actorId: caller.userId, kind: "member.removed", data: { userId: target } }),
    guard.release,
  ]);
  return json({ removed: true });
}

export async function putAssignment(_request: Request, env: Env, caller: Caller, listId: string, rawUser: string) {
  const access = await requireRole(env, listId, caller.userId, "admin");
  const target = v.userId(rawUser);
  await requireRealOtherUser(env, caller, target, access.list.owner_id);
  await requireRoom(env, "assignments", listId, target, limits.assignmentsPerList);
  await env.DB.batch([
    env.DB.prepare(
      `INSERT INTO assignments (list_id, user_id, assigned_at) VALUES (?, ?, ?)
       ON CONFLICT (list_id, user_id) DO NOTHING`,
    ).bind(listId, target, Date.now()),
    bumpRevisionIfChanged(env, listId),
    ...recordActivity(env, { listId, actorId: caller.userId, kind: "assignment.added", data: { userId: target }, onlyIfChanged: true }),
  ]);
  return json({ userId: target, assigned: true });
}

export async function deleteAssignment(_request: Request, env: Env, caller: Caller, listId: string, rawUser: string) {
  const target = v.userId(rawUser);
  await requireRole(env, listId, caller.userId, target === caller.userId ? "viewer" : "admin");
  await env.DB.batch([
    env.DB.prepare("DELETE FROM assignments WHERE list_id = ? AND user_id = ?").bind(listId, target),
    bumpRevisionIfChanged(env, listId),
    ...recordActivity(env, { listId, actorId: caller.userId, kind: "assignment.removed", data: { userId: target }, onlyIfChanged: true }),
  ]);
  return json({ removed: true });
}
