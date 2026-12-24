import assert from "node:assert/strict";
import { randomUUID, randomBytes, createHash } from "node:crypto";
import WebSocket from "ws";

const base = process.env.mcpTestOrigin || "http://127.0.0.1:8787";
const origin = new URL(base);
const local = origin.protocol === "http:" && ["localhost", "127.0.0.1"].includes(origin.hostname) && origin.pathname === "/";
const staging = process.env.MCP_TEST_ALLOW_STAGING === "1"
  && base === process.env.MCP_TEST_STAGING_ORIGIN
  && origin.protocol === "https:"
  && origin.pathname === "/" && !origin.search && !origin.hash
  && !origin.username && !origin.password
  && origin.hostname.split(".").some((label) => label.split("-").includes("staging"));
if (!local && !staging) throw new Error("Tests require isolated loopback data or explicitly enabled staging.");
const buildKey = process.env.MCP_TEST_KEY || "";
if (staging && !buildKey) throw new Error("Staging tests need their build key supplied through the environment.");
let passed = 0;
let rpcId = 0;
const createdLists = [];
const connections = [];
const users = [];
const streams = [];
const stamp = randomUUID().slice(0, 8);
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function stream(user, runtimeId) {
  const socket = new WebSocket(`${base.replace(/^http/, "ws")}/v1/mcp/runtimes/${runtimeId}/stream`, {
    headers: { authorization: `Bearer ${user.key}`, "x-roblox-user-id": String(user.userId) },
    handshakeTimeout: 5000,
  });
  streams.push(socket);
  socket.messages = [];
  socket.on("message", (data) => socket.messages.push(data.toString()));
  await new Promise((resolve, reject) => {
    socket.once("open", resolve);
    socket.on("error", reject);
    socket.once("unexpected-response", (_request, response) => {
      response.resume();
      const error = new Error("Stream upgrade refused");
      error.status = response.statusCode;
      reject(error);
    });
  });
  return socket;
}

async function message(socket, expected) {
  for (let i = 0; i < 100; i++) {
    const index = socket.messages.indexOf(expected);
    if (index >= 0) { socket.messages.splice(index, 1); return true; }
    await delay(50);
  }
  return false;
}

function check(name, condition) {
  assert.ok(condition, name);
  passed++;
  console.log(`ok ${passed}: ${name}`);
}

async function request(path, method = "GET", user, body, extra = {}) {
  const response = await fetch(base + path, {
    method, headers: { "content-type": "application/json", ...(user ? { authorization: `Bearer ${user.key}`, "x-roblox-user-id": String(user.userId) } : {}), ...extra },
    body: body === undefined ? undefined : JSON.stringify(body), redirect: "manual",
  });
  const content = await response.text();
  let data;
  try { data = JSON.parse(content); } catch { data = { text: content }; }
  return { status: response.status, data, headers: response.headers };
}

async function register(userId) {
  const result = await request("/v1/register", "POST", null, { userId, label: "MCP test" }, { "x-build-key": buildKey });
  check("isolated fixture session created", result.status === 201 && result.data.key);
  const user = result.data;
  users.push(user);
  return user;
}

async function connection(user, scopes = ["read", "write", "sharing", "delete", "studio"], listIds = null) {
  const result = await request("/v1/mcp/connections", "POST", user, { label: `MCP test ${stamp}`, scopes, listIds, expiresDays: 1 });
  check("human can create connection", result.status === 201 && result.data.key);
  check("connection has no automatic expiry", result.data.expiresAt === null);
  connections.push({ user, id: result.data.connectionId });
  return { key: result.data.key, id: result.data.connectionId, user };
}

async function rpc(key, method, params, headers = {}) {
  const result = await request("/mcp", "POST", null, { jsonrpc: "2.0", id: ++rpcId, method, ...(params ? { params } : {}) }, { authorization: `Bearer ${key}`, accept: "application/json, text/event-stream", ...headers });
  return result;
}

async function tool(conn, name, args = {}, write = false) {
  await delay(130);
  const result = await rpc(conn.key, "tools/call", { name, arguments: { ...args, ...(write && !args.requestId ? { requestId: randomUUID() } : {}) } });
  if (result.data.result?.structuredContent) return result.data.result.structuredContent;
  const text = result.data.result?.content?.[0]?.text;
  if (text) { try { return JSON.parse(text); } catch { if (result.data.result?.isError) return { error: { code: "bad_request", message: text } }; } }
  return result.data;
}

async function main() {
  const allScopes = ["read", "tasks", "comments", "lists", "assign", "trash", "delete", "sharing", "notifications", "reports", "files", "studioView", "studioControl", "studioTasks", "studioEdit", "account"];
  const unauthenticated = await request("/mcp", "POST", null, {});
  check("unauthenticated MCP refused", unauthenticated.status === 401);
  const challengeScopes = /scope="([^"]*)"/.exec(unauthenticated.headers.get("www-authenticate") || "")?.[1].split(" ") || [];
  check("401 challenge asks clients for every permission", allScopes.every((scope) => challengeScopes.includes(scope)));
  const resourceMetadata = await request("/.well-known/oauth-protected-resource/mcp");
  check("resource metadata lists every permission", allScopes.every((scope) => resourceMetadata.data.scopes_supported?.includes(scope)));
  const fixtureId = 8000000000000 + Math.floor(Math.random() * 1000000) * 2;
  const a = await register(fixtureId);
  const b = await register(fixtureId + 1);
  const first = await request("/v1/lists", "POST", a, { title: `MCP A ${stamp}` });
  const second = await request("/v1/lists", "POST", b, { title: `MCP B ${stamp}` });
  check("fixture lists exist", first.status === 201 && second.status === 201);
  createdLists.push({ user: a, id: first.data.list.id }, { user: b, id: second.data.list.id });
  const listA = first.data.list.id;
  const listB = second.data.list.id;
  const ca = await connection(a);
  const cb = await connection(b, ["read"]);
  const cbWrite = await connection(b, ["read", "write", "studio"]);
  const narrow = await connection(a, ["read", "write"], [listA]);
  const panel = await request("/v1/mcp/connections", "GET", a);
  check("human usage panel loads connection metadata", panel.status === 200 && panel.data.connections.some((entry) => entry.connectionId === ca.id));
  check("human panel exposes creation polling and control usage", ["keys", "polls", "control"].every((key) => panel.data.accountUsage.some((entry) => entry.key === key && Number.isFinite(entry.remaining))));
  check("metadata discovery", (await request("/.well-known/oauth-protected-resource/mcp")).status === 200);
  const initialized = await rpc(ca.key, "initialize", { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "checkpointTest", version: "1.0.0" } });
  check("MCP initialization negotiates protocol", initialized.status === 200 && initialized.data.result?.protocolVersion);
  check("server directs action confirmation to chat", initialized.data.result.instructions?.includes("Do not send the user to Studio to approve individual actions."));
  const catalog = await rpc(ca.key, "tools/list");
  check("full camelCase tool catalog", catalog.status === 200 && catalog.data.result?.tools?.length > 90 && catalog.data.result.tools.every((entry) => /^[a-z][a-zA-Z0-9]+$/.test(entry.name)));
  check("MCP has no credential creation tool", !catalog.data.result.tools.some((entry) => entry.name === "createMcpKey"));
  const readCatalog = await rpc(cb.key, "tools/list");
  check("read grant hides write tools", !readCatalog.data.result.tools.some((entry) => entry.name === "createTask"));
  const legacy = await tool(ca, "getConnection");
  check("legacy write and studio grants translate to granular permissions", ["tasks", "comments", "lists", "assign", "trash", "notifications", "files", "reports", "sharing", "delete", "studioView", "studioControl", "studioEdit"].every((scope) => legacy.scopes?.includes(scope)));
  check("legacy grants never gain account control", !legacy.scopes.includes("account") && !catalog.data.result.tools.some((entry) => entry.name === "updatePreferences"));
  const granular = await connection(a, ["read", "tasks"]);
  const granularTools = (await rpc(granular.key, "tools/list")).data.result.tools.map((entry) => entry.name);
  check("tasks permission shows task editing tools", ["createTask", "updateTask", "setTaskDone", "moveTask"].every((name) => granularTools.includes(name)));
  check("personal key only lists what is switched on", ["addComment", "deleteTask", "setTaskAssignees", "createList", "insertReportsModule", "emptyTrash", "revokeSession"].every((name) => !granularTools.includes(name)));
  check("granular grant reports exact permissions", JSON.stringify((await tool(granular, "getConnection")).scopes) === JSON.stringify(["read", "tasks"]));
  const assignBypass = await tool(granular, "createTask", { listId: listA, text: "Assign bypass", assigneeIds: [a.userId] }, true);
  check("assigning inside createTask needs Assign people", assignBypass.error?.code === "permissionOff" && assignBypass.error.missingScopes?.includes("assign") && !assignBypass.item);
  check("hidden comment tool cannot be called", !(await tool(granular, "addComment", { itemId: "abcdefgh", body: "Hidden" }, true)).comment);
  const studioOnly = await connection(a, ["read", "studioTasks"]);
  const studioTools = (await rpc(studioOnly.key, "tools/list")).data.result.tools.map((entry) => entry.name);
  check("Studio task permission is self contained", ["getSelection", "scanTodos", "importTodos", "linkSelection", "submitTaskDraft"].every((name) => studioTools.includes(name)) && !studioTools.includes("createTask"));
  const turnedOn = await request(`/v1/mcp/connections/${granular.id}`, "PATCH", a, { scopes: ["read", "tasks", "comments"] });
  check("permissions can be changed after connecting", turnedOn.status === 200 && JSON.stringify(turnedOn.data.connection.scopes) === JSON.stringify(["read", "tasks", "comments"]));
  check("turned on permission works straight away", (await tool(granular, "getConnection")).scopes?.includes("comments") && (await rpc(granular.key, "tools/list")).data.result.tools.some((entry) => entry.name === "addComment"));
  const turnedOff = await request(`/v1/mcp/connections/${granular.id}`, "PATCH", a, { scopes: ["read"] });
  check("turned off permission stops straight away", turnedOff.status === 200 && !(await tool(granular, "createTask", { listId: listA, text: "Off again" }, true)).item);
  check("read cannot be turned off", (await request(`/v1/mcp/connections/${granular.id}`, "PATCH", a, { scopes: ["tasks"] })).status === 400);
  check("list access can be changed after connecting", (await request(`/v1/mcp/connections/${granular.id}`, "PATCH", a, { listIds: [listA] })).data?.connection?.listIds?.[0] === listA);
  check("foreign list cannot be added to a connection", (await request(`/v1/mcp/connections/${granular.id}`, "PATCH", a, { listIds: [listB] })).status !== 200);
  check("other user cannot change a connection", (await request(`/v1/mcp/connections/${granular.id}`, "PATCH", b, { scopes: ["read", "tasks"] })).status === 404);
  check("unknown permission names refused", (await request("/v1/mcp/connections", "POST", a, { label: "bad", scopes: ["read", "superuser"], listIds: null })).status === 400);
  check("hostile browser origin refused", (await rpc(ca.key, "tools/list", undefined, { origin: "https://untrusted.example" })).status === 403);
  const limits = await tool(ca, "getMcpLimits");
  check("usage exposes limit remaining and reset", limits.limits?.every((entry) => Number.isFinite(entry.limit) && Number.isFinite(entry.used) && Number.isFinite(entry.remaining) && Number.isFinite(entry.resetsAt)));
  check("usage exposes live concurrency", Number.isFinite(limits.concurrency?.account?.used) && limits.concurrency.connection.limit === 4);
  check("own list readable", (await tool(ca, "getList", { listId: listA })).list?.id === listA);
  check("other user's list unreadable", (await tool(ca, "getList", { listId: listB })).error?.code === "not_found");
  check("reverse isolation", (await tool(cb, "getList", { listId: listA })).error?.code === "not_found");
  check("selected lists grant rejects foreign list", (await tool(narrow, "getList", { listId: listB })).error?.code === "not_found");
  check("share code omitted from ordinary reads", !JSON.stringify(await tool(ca, "getList", { listId: listA })).includes("shareCode"));
  const text = `MCP task ${stamp}`;
  const made = await tool(ca, "createTask", { listId: listA, text }, true);
  check("createTask dispatches existing handler", made.item?.text === text);
  const trashList = await tool(ca, "deleteList", { listId: listA }, true);
  check("enabled trash permission moves the list immediately", trashList.deleted === true && !trashList.approvalRequired);
  check("enabled trash permission restores the list", (await tool(ca, "restoreList", { listId: listA }, true)).list?.id === listA);
  check("disabled trash permission cannot move the list", !(await tool(granular, "deleteList", { listId: listA }, true)).deleted);
  const itemId = made.item.id;
  check("search reads an allowed task", (await tool(ca, "search", { query: text })).items?.some((item) => item.id === itemId));
  check("search pagination applies offset", (await tool(ca, "search", { query: text, offset: 1 })).items?.length === 0);
  check("search applies priority filter", (await tool(ca, "search", { query: text, filters: { priority: "3" } })).items?.length === 0);
  check("foreign task modification refused", (await tool(cbWrite, "setTaskDone", { itemId, done: true }, true)).error?.code === "not_found");
  check("foreign task deletion refused", (await tool(cbWrite, "deleteTask", { itemId }, true)).error?.code === "not_found");
  check("foreign task creation refused", (await tool(cbWrite, "createTask", { listId: listA, text: "Foreign write" }, true)).error?.code === "not_found");
  const viewerAccess = await request("/v1/lists/open", "POST", b, { code: first.data.list.shareCode });
  check("fixture viewer access established", viewerAccess.status === 200);
  check("viewer cannot link selection through Studio", (await tool(cbWrite, "linkSelection", { studioSessionId: "testruntime", itemId, selectionToken: "a".repeat(32), selectionPath: "Workspace.Test" }, true)).error?.code === "forbidden");
  check("viewer cannot submit draft through Studio", (await tool(cbWrite, "submitTaskDraft", { studioSessionId: "testruntime", listId: listA, text: "Viewer draft" }, true)).error?.code === "forbidden");
  check("viewer cannot prepare tagged selection through Studio", (await tool(cbWrite, "prepareTaskFromSelection", { studioSessionId: "testruntime", listId: listA, selectionToken: "a".repeat(32), selectionPath: "Workspace.Test" }, true)).error?.code === "forbidden");
  check("viewer cannot import TODOs through Studio", (await tool(cbWrite, "importTodos", { studioSessionId: "testruntime", listId: listA, todos: [{ path: "Workspace.Test", line: 1, text: "Viewer TODO" }], days: 0 }, true)).error?.code === "forbidden");
  const requestId = randomUUID();
  const done = await tool(ca, "setTaskDone", { itemId, done: true, requestId });
  check("completion writes", done.item?.done === true);
  const replay = await tool(ca, "setTaskDone", { itemId, done: true, requestId });
  check("duplicate action returns same receipt", replay.item?.version === done.item.version);
  check("requestId substitution refused", (await tool(ca, "setTaskDone", { itemId, done: false, requestId })).error?.code === "conflict");
  check("unknown acting user argument refused", !!(await tool(ca, "getList", { listId: listA, userId: b.userId })).error);
  check("version required for text changes", (await tool(ca, "updateTask", { itemId, text: "Missing version" }, true)).error?.code === "bad_request");
  const edited = await tool(ca, "updateTask", { itemId, text: `${text} edited`, version: done.item.version }, true);
  check("versioned editing works", edited.item?.text.endsWith("edited"));
  check("stale text edit refused", (await tool(ca, "updateTask", { itemId, text: "Stale text", version: done.item.version }, true)).error?.code === "conflict");
  check("MCP key cannot manage its own grants", (await request("/v1/mcp/connections", "POST", { userId: a.userId, key: ca.key }, { label: "forbidden", scopes: ["read"], listIds: null })).status === 401);
  const shareRequestId = randomUUID();
  const code = await tool(ca, "rotateShareCode", { listId: listA, requestId: shareRequestId });
  check("enabled sharing permission works without plugin approval", typeof code.shareCode === "string" && !code.approvalRequired);
  check("sharing retry returns its original receipt", (await tool(ca, "rotateShareCode", { listId: listA, requestId: shareRequestId })).shareCode === code.shareCode);
  check("sharing still refuses a foreign target", (await tool(ca, "rotateShareCode", { listId: listB }, true)).error?.code === "not_found");
  check("disabled sharing cannot rotate a code", !(await tool(narrow, "rotateShareCode", { listId: listA }, true)).shareCode);
  check("connection panel has no action approval queue", (await request("/v1/mcp/connections", "GET", a)).data.approvals?.length === 0);
  check("catalog has no per-action approval tools", !catalog.data.result.tools.some((entry) => ["requestActionApproval", "getActionApproval"].includes(entry.name)));
  check("destructive actions are marked for the chat host", catalog.data.result.tools.find((entry) => entry.name === "deleteList").annotations.destructiveHint === true);
  const assigned = await tool(ca, "setTaskAssignees", { itemId, assigneeIds: [a.userId] }, true);
  check("enabled assignment applies without plugin approval", assigned.item?.assigneeIds?.includes(a.userId) && !assigned.approvalRequired);
  const disposable = await tool(ca, "createTask", { listId: listA, text: "Permanent deletion fixture" }, true);
  check("task trash executes without plugin approval", (await tool(ca, "deleteTask", { itemId: disposable.item.id }, true)).deleted === true);
  const erased = await tool(ca, "deleteTrash", { items: [disposable.item.id] }, true);
  check("enabled permanent deletion executes without plugin approval", !erased.error && !erased.approvalRequired && !(await tool(ca, "getTrash")).items?.some((item) => item.id === disposable.item.id));
  const runtime = await request("/v1/mcp/runtimes", "POST", a, { placeId: 123, label: "Scratch fixture", version: "1.1.3" });
  check("runtime starts paused", runtime.status === 201 && runtime.data.paused);
  const runtimeId = runtime.data.studioSessionId;
  const push = await stream(a, runtimeId);
  check("authenticated Studio stream upgrades and checks queued work", await message(push, "checkpoint:work"));
  let foreignUpgrade = 0;
  try { await stream(b, runtimeId); } catch (error) { foreignUpgrade = error.status; }
  check("foreign user cannot subscribe to runtime hints", foreignUpgrade === 404);
  push.send("checkpoint:ping");
  check("runtime heartbeat receives auto-response", await message(push, "checkpoint:pong"));
  check("other user cannot claim runtime", (await request(`/v1/mcp/runtimes/${runtimeId}/poll`, "POST", b, { placeId: 123 })).status === 404);
  await request(`/v1/mcp/runtimes/${runtimeId}/pair`, "POST", a, { connectionId: ca.id });
  const queued = await tool(ca, "setPanelMode", { studioSessionId: runtimeId, mode: "dock" }, true);
  check("paired Studio command queued", queued.status === "queued");
  check("durable command sends only a work-available hint", await message(push, "checkpoint:work"));
  check("unpaired AI cannot inspect runtime", !!(await tool(narrow, "getStudioState", { studioSessionId: runtimeId })).error);
  const claimed = await request(`/v1/mcp/runtimes/${runtimeId}/poll`, "POST", a, { placeId: 123 });
  check("paired runtime claims its command", claimed.data.command?.commandId === queued.commandId);
  check("runtime receives the connection permissions", Array.isArray(claimed.data.command?.scopes) && claimed.data.command.scopes.includes("studioControl"));
  check("runtime receives server selected list policy", claimed.data.command && Object.hasOwn(claimed.data.command, "allowedListIds") && claimed.data.command.allowedListIds === null);
  const finishedCommand = await request(`/v1/mcp/runtimes/${runtimeId}/finish`, "POST", a, { commandId: queued.commandId, succeeded: true, result: { mode: "dock", sample: "x".repeat(90 * 1024) } });
  check("Studio results above 64 KiB are accepted within bounds", finishedCommand.status === 200);
  check("finish retry is idempotent", (await request(`/v1/mcp/runtimes/${runtimeId}/finish`, "POST", a, {
    commandId: queued.commandId, succeeded: false, result: { mode: "must-not-overwrite" },
  })).status === 200);
  check("AI can read command outcome", (await tool(ca, "getStudioCommand", { commandId: queued.commandId })).status === "succeeded");
  check("other user's command reference refused", (await tool(cb, "getStudioCommand", { commandId: queued.commandId })).error?.code === "not_found");
  const beforeHeartbeat = (await request("/v1/mcp/connections", "GET", a)).data.accountUsage.find((row) => row.key === "polls").used;
  await delay(16_000);
  push.send("checkpoint:ping");
  check("idle stream still answers heartbeat", await message(push, "checkpoint:pong"));
  const afterHeartbeat = (await request("/v1/mcp/connections", "GET", a)).data;
  check("heartbeat consumes no Studio polling budget", afterHeartbeat.accountUsage.find((row) => row.key === "polls").used === beforeHeartbeat);
  check("live push runtime remains listed without idle HTTP polls", afterHeartbeat.runtimes.some((row) => row.studioSessionId === runtimeId));
  push.messages.length=0;
  await request(`/v1/mcp/connections/${ca.id}`,"PATCH",a,{paused:true});
  check("pausing a paired connection wakes its runtime",await message(push,"checkpoint:work"));
  check("last paused pairing stops idle runtime polling",(await request(`/v1/mcp/runtimes/${runtimeId}/poll`,"POST",a,{placeId:123})).data.paused===true);
  await request(`/v1/mcp/connections/${ca.id}`,"PATCH",a,{paused:false});
  check("an existing resumed pairing can claim work again",(await request(`/v1/mcp/runtimes/${runtimeId}/poll`,"POST",a,{placeId:123})).data.paused===false);
  const linked = await tool(ca, "linkSelection", { studioSessionId: runtimeId, itemId, selectionToken: "a".repeat(32), selectionPath: "Workspace.CarModel" }, true);
  check("enabled Studio task permission queues linking without approval", linked.status === "queued" && !linked.approvalRequired);
  check("place changes stop runtime", (await request(`/v1/mcp/runtimes/${runtimeId}/poll`, "POST", a, { placeId: 999 })).status === 409);
  const registered = await request("/ai/register", "POST", null, { client_name: "Checkpoint test", redirect_uris: ["http://127.0.0.1:9999/callback"], token_endpoint_auth_method: "none", grant_types: ["authorization_code", "refresh_token"], response_types: ["code"] });
  check("OAuth public client registration", registered.status === 201);
  const verifier = randomBytes(32).toString("base64url");
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  const authorization = new URLSearchParams({ client_id: registered.data.client_id, redirect_uri: "http://127.0.0.1:9999/callback", response_type: "code", scope: "read write offline_access", code_challenge: challenge, code_challenge_method: "S256", resource: base + "/mcp", state: randomUUID() });
  const consent = await request("/ai/authorize?" + authorization);
  const authCode = /<strong>([a-z0-9]+)<\/strong>/.exec(consent.data.text || "")?.[1];
  check("OAuth requires plugin consent", consent.status === 200 && authCode);
  const inspected = await request("/v1/mcp/authorizations/inspect", "POST", a, { code: "  " + authCode.toUpperCase() + "  " });
  check("human sees OAuth client and scopes", inspected.status === 200 && inspected.data.scopes.includes("read"));
  check("legacy OAuth scope requests translate for review", inspected.data.scopes.includes("tasks") && !inspected.data.scopes.includes("write"));
  check("consent page names readable permissions", (consent.data.text || "").includes("Create and edit tasks"));
  const consented = await request("/v1/mcp/authorizations/approve", "POST", a, { code: authCode, grant: { label: `OAuth ${stamp}`, scopes: ["read", "write"], listIds: [listA], expiresDays: 1 } });
  check("human OAuth consent works", consented.status === 200);
  const oauthRow = (await request("/v1/mcp/connections", "GET", a)).data.connections.find((entry) => entry.connectionId === consented.data.connectionId);
  check("OAuth connection keeps what the app asked for", oauthRow?.availableScopes.includes("trash") && !oauthRow.availableScopes.includes("sharing"));
  check("permission the app never asked for cannot be turned on", (await request(`/v1/mcp/connections/${consented.data.connectionId}`, "PATCH", a, { scopes: ["read", "sharing"] })).status === 400);
  connections.push({ user: a, id: consented.data.connectionId });
  check("missing browser cookie cannot obtain code", (await request("/ai/finish?code=" + authCode)).status === 404);
  const finished = await request("/ai/finish?code=" + authCode, "GET", null, undefined, { cookie: consent.headers.get("set-cookie").split(";")[0] });
  check("bound browser receives redirect", finished.status === 302);
  const oauthCode = new URL(finished.headers.get("location")).searchParams.get("code");
  async function token(fields) {
    const response = await fetch(base + "/ai/token", { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" }, body: new URLSearchParams(fields) });
    return { status: response.status, data: await response.json() };
  }
  const exchanged = await token({ grant_type: "authorization_code", client_id: registered.data.client_id, code: oauthCode, redirect_uri: "http://127.0.0.1:9999/callback", code_verifier: verifier, resource: base + "/mcp", scope: "read" });
  check("PKCE code exchanged", exchanged.status === 200 && exchanged.data.access_token);
  check("OAuth token authenticates correct user", (await tool({ key: exchanged.data.access_token }, "getConnection")).connectionId === consented.data.connectionId);
  check("downscoped OAuth token hides write tools", !(await rpc(exchanged.data.access_token, "tools/list")).data.result.tools.some((entry) => entry.name === "createTask"));
  const stepUp = await rpc(exchanged.data.access_token, "tools/call", { name: "createTask", arguments: { listId: listA, text: "Step up", requestId: randomUUID() } });
  const stepUpHeader = stepUp.headers.get("www-authenticate") || "";
  check("missing permission returns standard step up challenge", stepUp.status === 403 && stepUpHeader.includes('error="insufficient_scope"') && ["read", "tasks"].every((scope) => (/scope="([^"]*)"/.exec(stepUpHeader)?.[1] || "").split(" ").includes(scope)));
  check("downscoped OAuth token cannot invoke write tools", !(await tool({ key: exchanged.data.access_token }, "createTask", { listId: listA, text: "Scope bypass", requestId: randomUUID() })).item);
  let refreshed = await token({ grant_type: "refresh_token", client_id: registered.data.client_id, refresh_token: exchanged.data.refresh_token, resource: base + "/mcp" });
  check(`refresh token rotates (${refreshed.status}, ${refreshed.data.error || "ok"}, ${refreshed.data.error_description || ""})`, refreshed.status === 200 && refreshed.data.refresh_token !== exchanged.data.refresh_token);
  for (let round = 0; round < 5; round++) {
    const rotated = await token({ grant_type: "refresh_token", client_id: registered.data.client_id, refresh_token: refreshed.data.refresh_token, resource: base + "/mcp" });
    check(`immediate refresh rotation ${round + 1}`, rotated.status === 200 && rotated.data.refresh_token && rotated.data.refresh_token !== refreshed.data.refresh_token);
    refreshed = rotated;
  }
  await request(`/v1/mcp/connections/${consented.data.connectionId}`, "PATCH", a, { scopes: ["read", "tasks"] });
  const offTools = (await rpc(refreshed.data.access_token, "tools/list")).data.result?.tools?.map((entry) => entry.name) || [];
  const offCall = await tool({ key: refreshed.data.access_token }, "addComment", { itemId: "abcdefgh", body: "Off" }, true);
  check("signed in app keeps switched off tools listed", offTools.includes("addComment") && offTools.includes("createTask"));
  check("switched off permission refuses with a clear message", offCall.error?.code === "permissionOff" && offCall.error.missingScopes?.includes("comments"));
  await request(`/v1/mcp/connections/${consented.data.connectionId}`, "DELETE", a);
  check("OAuth revocation immediately blocks tool calls", (await rpc(refreshed.data.access_token, "tools/list")).status !== 200);
  check("revocation blocks refresh", (await token({ grant_type: "refresh_token", client_id: registered.data.client_id, refresh_token: refreshed.data.refresh_token })).status !== 200);
  check("authorization code is single use", (await token({ grant_type: "authorization_code", client_id: registered.data.client_id, code: oauthCode, redirect_uri: "http://127.0.0.1:9999/callback", code_verifier: verifier })).status !== 200);
  await request(`/v1/mcp/connections/${narrow.id}`, "PATCH", a, { paused: true });
  check("paused connection cannot call tools", (await rpc(narrow.key, "tools/list")).status !== 200);
  await request(`/v1/mcp/connections/${narrow.id}`, "PATCH", a, { paused: false });
  check("resumed connection keeps its existing access", (await tool(narrow, "getList", { listId: listA })).list?.id === listA);
  await request(`/v1/mcp/connections/${narrow.id}`, "DELETE", a);
  check("manual key revoked immediately", (await rpc(narrow.key, "tools/list")).status !== 200);
  await delay(1200);
  const burst = await Promise.all(Array.from({ length: 13 }, () => tool(ca, "listTemplates")));
  check("parallel burst is throttled", burst.some((entry) => entry.error?.code === "rate_limited"));
  const usage = await tool(ca, "getMcpLimits");
  check("recovery limits readable under throttling", usage.limits?.some((entry) => entry.used > 0));
  check("limits do not disclose raw credentials", !JSON.stringify(usage).includes(ca.key));
  const activity = await tool(ca, "getMcpActivity");
  check("audit omits task and credential content", !JSON.stringify(activity).includes(text) && !JSON.stringify(activity).includes(ca.key));
  await request(`/v1/mcp/runtimes/${runtimeId}/pair`,"POST",a,{connectionId:ca.id});
  push.messages.length=0;
  await request(`/v1/mcp/connections/${ca.id}`,"DELETE",a);
  check("revoking the last pairing wakes its runtime",await message(push,"checkpoint:work"));
  check("revoked pairings stop idle runtime polling",(await request(`/v1/mcp/runtimes/${runtimeId}/poll`,"POST",a,{placeId:123})).data.paused===true);
}

try {
  await main();
  console.log(`Passed ${passed} MCP checks.`);
} finally {
  for (const socket of streams) socket.terminate();
  for (const { user, id } of connections) await request(`/v1/mcp/connections/${id}`, "DELETE", user);
  for (const { user, id } of createdLists) {
    await request(`/v1/lists/${id}`, "DELETE", user);
    await request("/v1/trash/delete", "POST", user, { lists: [id], items: [] });
  }
  for (const user of users) await request("/v1/session", "DELETE", user);
}
