import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { runInNewContext } from "node:vm";
import { spawnSync } from "node:child_process";
import { DatabaseSync } from "node:sqlite";
import { webcrypto } from "node:crypto";
import ts from "typescript";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const external = createRequire(resolve(root, "package.json"));
const moderationSettings = JSON.stringify(Object.fromEntries(
  ["sexual", "minors", "violence", "gore", "hate", "selfharm", "illegal"].map((category) => [category, 0.5]),
));
let passed = 0;

function modules(overrides = {}) {
  const cache = new Map();
  function load(path) {
    path = resolve(root, path);
    if (Object.hasOwn(overrides, path)) return overrides[path];
    if (cache.has(path)) return cache.get(path).exports;
    const module = { exports: {} };
    cache.set(path, module);
    const code = ts.transpileModule(readFileSync(path, "utf8"), {
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
    }).outputText;
    runInNewContext(code, {
      module, exports: module.exports,
      require: (name) => {
        if (name.endsWith(".png")) {
          const bytes = readFileSync(resolve(dirname(path), name));
          return { default: bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) };
        }
        return name.startsWith(".") ? load(resolve(dirname(path), `${name}.ts`)) : external(name);
      },
      crypto: webcrypto, fetch, Request, Response, Headers, URL, URLSearchParams, TextEncoder, TextDecoder, atob, btoa, Blob, FormData,
      Uint8Array, ArrayBuffer, ReadableStream, AbortSignal, setTimeout, clearTimeout, console,
    }, { filename: path });
    return module.exports;
  }
  return load;
}

function fixture() {
  const db = new DatabaseSync(":memory:");
  for (const name of readdirSync(resolve(root, "migrations")).filter((name) => name.endsWith(".sql")).sort()) {
    db.exec(readFileSync(resolve(root, "migrations", name), "utf8"));
  }
  const env = {
    environmentName: "local",
    moderationThresholds: moderationSettings,
    DB: {
      prepare(sql) {
        let args = [];
        const indexes = [...sql.matchAll(/\?(\d+)/g)].map((match) => Number(match[1]) - 1);
        const normalized = indexes.length ? sql.replace(/\?\d+/g, "?") : sql;
        const values = () => indexes.length ? indexes.map((index) => args[index]) : args;
        return {
          bind(...values) { args = values; return this; },
          async first() {
            const row = db.prepare(normalized).get(...values()) ?? null;
            await env.DB.afterRead?.(sql, row);
            return row;
          },
          async all() {
            env.DB.beforeAll?.(normalized, values());
            return { results: db.prepare(normalized).all(...values()) };
          },
          async run() {
            const before = db.prepare("SELECT total_changes() n").get().n;
            db.prepare(normalized).run(...values());
            return { meta: { changes: db.prepare("SELECT total_changes() n").get().n - before } };
          },
          sql: normalized, get args() { return values(); },
        };
      },
      async batch(statements) {
        db.exec("BEGIN");
        try {
          const result = statements.map((statement) => {
            env.DB.beforeStatement?.(statement.sql, statement.args);
            const prepared = db.prepare(statement.sql);
            if (prepared.columns().length) return { results: prepared.all(...statement.args), meta: { changes: 0 } };
            const before = db.prepare("SELECT total_changes() n").get().n;
            prepared.run(...statement.args);
            return { results: [], meta: { changes: db.prepare("SELECT total_changes() n").get().n - before } };
          });
          db.exec("COMMIT");
          return result;
        } catch (error) { db.exec("ROLLBACK"); throw error; }
      },
    },
  };
  for (const id of [1, 2, 3]) db.prepare("INSERT INTO users(user_id,key_hash,created_at,last_seen_at) VALUES(?,?,0,0)").run(id, `fixture-${id}`);
  db.prepare("INSERT INTO lists(id,owner_id,title,share_code,created_at,updated_at) VALUES('fixturelist',1,'Fixture','FIXTURE',0,0)").run();
  return { db, env, close: () => db.close() };
}

async function test(name, work) {
  await work();
  console.log(`ok ${++passed}: ${name}`);
}

await test("different preference keys compose under concurrent requests", async () => {
  const f = fixture();
  try {
    const { patchPreferences, loadPreferences } = modules()("src/routes/preferences.ts");
    const request = (body) => new Request("https://fixture.invalid", { method: "PATCH", body: JSON.stringify(body) });
    await Promise.all([
      patchPreferences(request({ accent: "red" }), f.env, { userId: 1 }),
      patchPreferences(request({ notifyChanges: false }), f.env, { userId: 1 }),
    ]);
    const prefs = await loadPreferences(f.env, 1);
    assert.equal(prefs.accent, "red");
    assert.equal(prefs.notifyChanges, false);
    assert.equal(prefs.showHints, true);
  } finally { f.close(); }
});

await test("list admission rejects the 51st list without altering existing data", async () => {
  const f = fixture();
  try {
    const insert = f.db.prepare("INSERT INTO lists(id,owner_id,title,share_code,created_at,updated_at) VALUES(?,1,'Fixture',?,0,0)");
    for (let i = 1; i < 50; i++) insert.run(`list${i}`, `CODE${i}`);
    assert.throws(() => insert.run("overflow", "OVERFLOW"), /capacity:lists/);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM lists").get().n, 50);
    f.db.prepare("UPDATE lists SET title='Still editable' WHERE id='fixturelist'").run();
    assert.equal(f.db.prepare("SELECT title FROM lists WHERE id='fixturelist'").get().title, "Still editable");
  } finally { f.close(); }
});

await test("owner removal clears alternate grants, keeps tasks and prevents known-code reentry", async () => {
  const f = fixture();
  try {
    const load = modules({ [resolve(root, "src/users.ts")]: { userExists: async () => true } });
    const sharing = load("src/routes/sharing.ts");
    const access = load("src/access.ts");
    f.db.prepare("INSERT INTO members VALUES('fixturelist',2,'editor',0)").run();
    f.db.prepare("INSERT INTO visits VALUES('fixturelist',2,0)").run();
    f.db.prepare("INSERT INTO assignments VALUES('fixturelist',2,0)").run();
    f.db.prepare("INSERT INTO items(id,list_id,text,done,position,created_by,updated_by,created_at,updated_at,assignee_id,assignees) VALUES('fixtureitem','fixturelist','Keep this task',1,1,1,1,0,0,2,'[2,3]')").run();
    await sharing.deleteMember(new Request("https://fixture.invalid"), f.env, { userId: 1 }, "fixturelist", "2");
    assert.equal(await access.resolveAccess(f.env, "fixturelist", 2), null);
    const item = f.db.prepare("SELECT * FROM items WHERE id='fixtureitem'").get();
    assert.equal(item.text, "Keep this task");
    assert.equal(item.done, 1);
    assert.deepEqual(JSON.parse(item.assignees), [3]);
    assert.equal(item.assignee_id, 3);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM item_assignees WHERE user_id=2").get().n, 0);
    assert.throws(() => f.db.prepare("INSERT INTO visits VALUES('fixturelist',2,0)").run(), /access:removed/);
    await sharing.putMember(new Request("https://fixture.invalid", { method: "PUT", body: JSON.stringify({ role: "viewer" }) }), f.env, { userId: 1 }, "fixturelist", "2");
    assert.equal((await access.resolveAccess(f.env, "fixturelist", 2)).role, "viewer");
    assert.equal(f.db.prepare("SELECT done_count FROM lists").get().done_count, 1);
  } finally { f.close(); }
});


function undoFixture() {
  const f = fixture();
  f.db.prepare("INSERT INTO items(id,list_id,text,done,position,created_by,updated_by,created_at,updated_at,notes,version) VALUES('fixtureitem','fixturelist','Task',0,1,1,1,0,0,'B',2)").run();
  f.db.prepare("INSERT INTO activity(list_id,revision,actor_id,kind,item_id,data,created_at) VALUES('fixturelist',1,1,'item.edited','fixtureitem',?,?)").run(JSON.stringify({ changes: { notes: { from: 'A', to: 'B' } } }), Date.now());
  const load = modules({ [resolve(root, 'src/users.ts')]: { usersById: async () => new Map() } });
  return { ...f, undo: load('src/routes/undo.ts').undoLast };
}

await test('undo snapshots stay JSON objects and repair serialized legacy snapshots', async () => {
  const f = undoFixture();
  try {
    const read = () => JSON.parse(f.db.prepare("SELECT data FROM activity WHERE kind='item.edited'").get().data);
    const snapshot = read()._undo;
    assert.equal(typeof snapshot, 'object');
    assert.equal(snapshot.notes, 0);
    const legacy = read();
    legacy._undo = JSON.stringify(snapshot);
    f.db.prepare("UPDATE activity SET data=? WHERE kind='item.edited'").run(JSON.stringify(legacy));
    assert.equal(typeof read()._undo, 'string');
    f.db.exec(readFileSync(resolve(root, 'migrations/0024_undo_json_subtype.sql'), 'utf8'));
    assert.deepEqual(read()._undo, snapshot);
    assert.deepEqual(read().changes, legacy.changes);
    await f.undo({}, f.env, { userId: 1 }, 'fixturelist');
    assert.equal(f.db.prepare('SELECT notes FROM items').get().notes, 'A');
    f.db.prepare("INSERT INTO activity(list_id,revision,actor_id,kind,data,created_at) VALUES('fixturelist',2,1,'list.renamed',?,?)")
      .run(JSON.stringify({from:'Before',to:'Fixture'}),Date.now());
    const list = JSON.parse(f.db.prepare("SELECT data FROM activity WHERE kind='list.renamed'").get().data);
    assert.equal(typeof list._undo, 'object');
    assert.equal(list._undo.title, 0);
  } finally { f.close(); }
});

await test('undo refuses intervening same-field edits and leaves event available', async () => {
  const f = undoFixture();
  try {
    f.db.prepare("UPDATE items SET notes='C', version=3 WHERE id='fixtureitem'").run();
    await assert.rejects(() => f.undo({}, f.env, { userId: 1 }, 'fixturelist'), /mutation_allowed/);
    assert.equal(f.db.prepare("SELECT notes FROM items").get().notes, 'C');
    assert.equal(f.db.prepare("SELECT undone FROM activity WHERE kind='item.edited'").get().undone, 0);
  } finally { f.close(); }
});

await test('undo preserves unrelated teammate fields', async () => {
  const f = undoFixture();
  try {
    f.db.prepare("UPDATE items SET priority=3, version=3 WHERE id='fixtureitem'").run();
    await f.undo({}, f.env, { userId: 1 }, 'fixturelist');
    const item = f.db.prepare('SELECT notes,priority FROM items').get();
    assert.equal(item.notes, 'A');
    assert.equal(item.priority, 3);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM mutation_guards').get().n, 0);
  } finally { f.close(); }
});

await test('simultaneous undo claims apply once', async () => {
  const f = undoFixture();
  try {
    let reads = 0, release;
    const barrier = new Promise((done) => { release = done; });
    f.env.DB.afterRead = async (sql) => {
      if (sql.includes('SELECT id, kind, item_id, data, created_at FROM activity')) {
        if (++reads === 2) release();
        await barrier;
      }
    };
    const results = await Promise.allSettled([f.undo({}, f.env, { userId: 1 }, 'fixturelist'), f.undo({}, f.env, { userId: 1 }, 'fixturelist')]);
    assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM activity WHERE kind='undo'").get().n, 1);
  } finally { f.close(); }
});

await test('AI undo requires the inverse operation permission', async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO items(id,list_id,text,done,position,created_by,updated_by,created_at,updated_at) VALUES('fixtureitem','fixturelist','Task',0,1,1,1,0,0)").run();
    f.db.prepare("INSERT INTO activity(list_id,revision,actor_id,kind,item_id,data,created_at) VALUES('fixturelist',1,1,'item.added','fixtureitem','{}',?)").run(Date.now());
    const undo = modules()('src/routes/undo.ts').undoLast;
    await assert.rejects(() => undo({}, f.env, { userId: 1, connection: { scopes: '["read","tasks"]' } }, 'fixturelist'), (error) => error.code === 'forbidden');
    assert.equal(f.db.prepare('SELECT deleted_at FROM items').get().deleted_at, null);
  } finally { f.close(); }
});


await test('import is atomic and a committed retry works at full capacity', async () => {
  const f = fixture();
  try {
    const load = modules({ [resolve(root, 'src/users.ts')]: { usersById: async () => new Map() } });
    const { importList } = load('src/routes/lists.ts');
    const content = JSON.stringify({ title: 'Imported fixture', items: Array.from({ length: 120 }, (_, i) => ({ text: `Task ${i}`, notes: 'n'.repeat(2000) })) });
    const request = () => new Request('https://fixture.invalid', { method: 'POST', headers: { 'x-checkpoint-operation': 'fixture-import-1' }, body: JSON.stringify({ format: 'json', content }) });
    let writes = 0;
    f.env.DB.beforeStatement = (sql) => { if (sql.includes('INSERT INTO items') && ++writes === 25) throw Error('fixture interrupted seed'); };
    await assert.rejects(() => importList(request(), f.env, { userId: 1 }), /interrupted seed/);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM lists').get().n, 1);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM items').get().n, 0);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM business_operations').get().n, 0);
    f.env.DB.beforeStatement = undefined;
    const first = await (await importList(request(), f.env, { userId: 1 })).json();
    assert.equal(first.items.length, 120);
    const insert = f.db.prepare("INSERT INTO lists(id,owner_id,title,share_code,created_at,updated_at) VALUES(?,1,'Fixture',?,0,0)");
    for (let i = 2; i < 50; i++) insert.run(`list${i}`, `CODE${i}`);
    const replay = await (await importList(request(), f.env, { userId: 1 })).json();
    assert.equal(replay.list.id, first.list.id);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM lists').get().n, 50);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM items').get().n, 120);
  } finally { f.close(); }
});

await test('malformed import objects return validation errors', async () => {
  const f = fixture();
  try {
    const { importList } = modules()('src/routes/lists.ts');
    for (const body of ['null', JSON.stringify({ format: 'json', content: 'null' })]) {
      await assert.rejects(() => importList(new Request('https://fixture.invalid', { method: 'POST', body }), f.env, { userId: 1 }), (error) => error.code === 'bad_request');
    }
  } finally { f.close(); }
});

function storage(objects = new Map()) {
  return {
    objects,
    async put(key, bytes) { objects.set(key, new Uint8Array(bytes)); },
    async get(key) {
      const bytes = objects.get(key);
      if (!bytes) return null;
      return { arrayBuffer: async () => bytes.slice().buffer, body: new ReadableStream({ start(controller) { controller.enqueue(bytes.slice()); controller.close(); } }) };
    },
    async delete(keys) { for (const key of Array.isArray(keys) ? keys : [keys]) objects.delete(key); },
  };
}

await test("upload capacity remains reserved when deletion fails", async () => {
  const f = fixture();
  try {
    f.env.UPLOADS = storage();
    f.db.prepare("INSERT INTO preferences VALUES(?,?,0)").run(1, '{"uploadWarningAccepted":true}');
    const uploads = modules()("src/routes/uploads.ts");
    const start = () => uploads.startUpload(new Request("https://fixture.invalid", { method: "POST", body: JSON.stringify({ name: "fixture.txt", size: 10 }) }), f.env, { userId: 1, banLevel: null });
    const ids = await Promise.all(Array.from({ length: 5 }, async () => (await (await start()).json()).uploadId));
    await assert.rejects(start, (e) => e.code === "limit_reached");
    f.env.UPLOADS.delete = async () => { throw Error("fixture storage failure"); };
    await assert.rejects(() => uploads.cancelUpload({}, f.env, { userId: 1 }, ids[0]), /storage failure/);
    assert.equal(f.db.prepare("SELECT SUM(reserved) n FROM uploads").get().n, 5);
    await assert.rejects(start, (e) => e.code === "limit_reached");
  } finally { f.close(); }
});

await test("missing or invalid checker settings hold every attachment without calling providers", async () => {
  const { thresholds, moderateImage, moderateVideo, moderateText } = modules()("src/moderation.ts");
  const valid = JSON.parse(moderationSettings);
  for (const settings of [undefined, "", "{", "{}", "null", "[]", "1", JSON.stringify({ ...valid, sexual: "0.5" }),
    JSON.stringify({ ...valid, sexual: -1 }), JSON.stringify({ ...valid, sexual: 2 }),
    moderationSettings.replace('0.5', '1e999')]) {
    const env = { environmentName: "production", moderationThresholds: settings,
      AI: { run: () => { throw Error("Should not call AI"); } },
      UPLOADS: { get: () => { throw Error("Should not read storage"); } } };
    assert.equal(thresholds(env), null);
    assert.equal((await moderateImage(env, new Uint8Array())).status, "unchecked");
    assert.equal((await moderateVideo(env, "fixture")).status, "unchecked");
    assert.equal((await moderateText(env, "fixture")).status, "unchecked");
  }
  assert.notEqual(thresholds({ moderationThresholds: moderationSettings }), null);
});

await test("checker responses do not expose model output or provider errors", async () => {
  const { moderateImage } = modules()("src/moderation.ts");
  const env = { environmentName: "production", moderationThresholds: moderationSettings,
    AI: { run: async () => ({ response: "private-model-output" }) } };
  const unreadable = await moderateImage(env, new Uint8Array());
  assert.equal(unreadable.status, "unchecked");
  assert.equal(JSON.stringify(unreadable).includes("private-model-output"), false);
});

await test("MCP fixtures refuse production and unapproved remote targets before any requests", async () => {
  for (const target of ["https://checkpointltc.ltclevtec.com", "https://production.example.workers.dev",
    "https://test-staging.invalid/path", "https://user@test-staging.invalid", "http://test-staging.invalid",
    "https://test-staging.invalid?target=other"]) {
    const result = spawnSync(process.execPath, [resolve(root, "scripts/mcp-test.mjs")], {
      env: { ...process.env, mcpTestOrigin: target, MCP_TEST_STAGING_ORIGIN: target, MCP_TEST_ALLOW_STAGING: "1", MCP_TEST_KEY: "fixture" },
      encoding: "utf8", timeout: 5000, windowsHide: true,
    });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /Tests require isolated loopback data/);
  }
});

await test("malformed moderation and unchecked text suffixes are held", async () => {
  const { moderateText, moderateImage } = modules()("src/moderation.ts");
  let calls = 0;
  const env = { environmentName: "production", moderationThresholds: moderationSettings, AI: { run: async () => { calls++; return {}; } } };
  assert.equal((await moderateText(env, "fixture")).status, "unchecked");
  calls = 0;
  assert.equal((await moderateText(env, "x".repeat(6001))).status, "unchecked");
  assert.equal(calls, 0);
  env.AI.run = async () => ({ response: "safe" });
  assert.equal((await moderateText(env, "fixture")).status, "clean");
  env.AI.run = async () => ({ response: { fine: true } });
  assert.equal((await moderateImage(env, new Uint8Array([1]))).status, "unchecked");
  env.AI.run = async () => ({ response: { fine: true, category: "none", confidence: 1 } });
  assert.equal((await moderateImage(env, new Uint8Array([1]))).status, "clean");
});

await test("movie duration is bounded and malformed atoms are not guessed", async () => {
  const { movieDuration } = modules()("src/video.ts");
  const bytes = Buffer.alloc(36);
  bytes.writeUInt32BE(36, 0); bytes.write("moov", 4);
  bytes.writeUInt32BE(28, 8); bytes.write("mvhd", 12);
  bytes.writeUInt32BE(1000, 28); bytes.writeUInt32BE(12500, 32);
  assert.equal(movieDuration(bytes), 12.5);
  bytes.writeUInt32BE(7, 8);
  assert.equal(movieDuration(bytes), null);
});

await test("delivered report survives cleanup failure and retry does not repost", async () => {
  const f = fixture();
  try {
    const bytes = new Uint8Array([0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]);
    f.env.UPLOADS = storage(new Map([["files/fixtureupload", bytes]]));
    const remove = f.env.UPLOADS.delete;
    let fail = true, posts = 0;
    f.env.UPLOADS.delete = async (key) => {
      if (key === "files/fixtureupload" && fail) { fail = false; throw Error("fixture cleanup failure"); }
      return remove(key);
    };
    f.db.prepare("INSERT INTO uploads(id,user_id,name,extension,size,parts,received,status,created_at,expires_at) VALUES('fixtureupload',1,'fixture.png','png',8,1,1,'complete',?,?)").run(Date.now(), Date.now()+3600000);
    const { submit, cooldowns } = modules({
      [resolve(root,"src/users.ts")]: { usersById: async () => new Map() },
      [resolve(root,"src/discord.ts")]: { discordReady: () => true, postSubmission: async () => { posts++; return { threadId: "fixture-thread", messageId: "fixture-message" }; }, reviewAlert: async () => {} },
    })("src/routes/submissions.ts");
    const request = () => new Request("https://fixture.invalid", { method:"POST", headers:{"x-checkpoint-operation":"fixture-submit-1"}, body:JSON.stringify({kind:"bug",title:"Fixture",body:"Fixture body",uploadId:"fixtureupload"}) });
    const first = await (await submit(request(), f.env, {userId:1,banLevel:null})).json();
    assert.equal(first.sent,true); assert.equal(first.cleanupPending,true);
    assert.equal(f.db.prepare("SELECT status FROM submissions").get().status,"sent");
    assert((await cooldowns(f.env,1)).bug > Date.now());
    assert.equal((await (await submit(request(),f.env,{userId:1,banLevel:null})).json()).sent,true);
    assert.equal(posts,1);
    assert.equal(f.db.prepare("SELECT reserved FROM uploads").get().reserved,1);
  } finally {f.close();}
});

await test("uncertain delivery remains pending and never blindly reposts", async () => {
  const f = fixture();
  try {
    let posts=0;
    const {submit}=modules({
      [resolve(root,"src/users.ts")]: {usersById:async()=>new Map()},
      [resolve(root,"src/discord.ts")]: {discordReady:()=>true,postSubmission:async()=>{posts++;throw Error("fixture uncertain transport");}},
    })("src/routes/submissions.ts");
    const request=()=>new Request("https://fixture.invalid",{method:"POST",headers:{"x-checkpoint-operation":"fixture-unknown-1"},body:JSON.stringify({kind:"bug",title:"Fixture",body:"Fixture body"})});
    for(let i=0;i<2;i++) assert.equal((await(await submit(request(),f.env,{userId:1})).json()).pending,true);
    assert.equal(posts,1);assert.equal(f.db.prepare("SELECT status FROM submissions").get().status,"sending");
  } finally {f.close();}
});

await test("search limits candidates to grants without broadening task-only access", async () => {
  const f = fixture();
  try {
    const { search } = modules()("src/routes/items.ts");
    const list = f.db.prepare("INSERT INTO lists(id,owner_id,title,share_code,created_at,updated_at) VALUES(?,2,'Search',?,0,0)");
    const task = f.db.prepare("INSERT INTO items(id,list_id,text,position,created_by,updated_by,created_at,updated_at,assignees) VALUES(?,?,'needle',1,2,2,0,10,?)");
    task.run("owned-item", "fixturelist", null);
    for (const name of ["member", "assigned", "visited", "taskonly", "removed", "foreign", "deleted"]) {
      list.run(name, `CODE-${name}`);
      task.run(`${name}-item`, name, name === "taskonly" ? "[1]" : null);
      task.run(`${name}-other`, name, null);
    }
    f.db.prepare("INSERT INTO members VALUES('member',1,'viewer',0)").run();
    f.db.prepare("INSERT INTO assignments VALUES('assigned',1,0)").run();
    f.db.prepare("INSERT INTO visits VALUES('visited',1,0)").run();
    f.db.prepare("INSERT INTO visits VALUES('removed',1,0)").run();
    f.db.prepare("INSERT INTO list_removals VALUES('removed',1,2,0)").run();
    f.db.prepare("INSERT INTO members VALUES('deleted',1,'viewer',0)").run();
    f.db.prepare("UPDATE lists SET deleted_at=1 WHERE id='deleted'").run();
    const request = () => new Request("https://fixture.invalid/v1/search?q=needle");
    const expected = ["assigned-item", "assigned-other", "member-item", "member-other", "owned-item", "taskonly-item", "visited-item", "visited-other"];
    const found = await (await search(request(), f.env, { userId: 1 })).json();
    assert.deepEqual(found.items.map((i) => i.id).sort(), expected);
    const scoped = await (await search(request(), f.env, { userId: 1, listScope: '["taskonly","foreign","removed"]' })).json();
    assert.deepEqual(scoped.items.map((i) => i.id), ["taskonly-item"]);
  } finally { f.close(); }
});

await test("search walks grants and list indexes rather than scanning foreign tasks", async () => {
  const f = fixture();
  try {
    const { search } = modules()("src/routes/items.ts");
    const list = f.db.prepare("INSERT INTO lists(id,owner_id,title,share_code,created_at,updated_at) VALUES(?,?,'Foreign',?,0,0)");
    const task = f.db.prepare("INSERT INTO items(id,list_id,text,position,created_by,updated_by,created_at,updated_at) VALUES(?,?,'needle',1,2,2,0,10)");
    for (let n = 0; n < 80; n++) {
      list.run(`foreign${n}`, n < 40 ? 2 : 3, `FOREIGN${n}`);
      for (let i = 0; i < 100; i++) task.run(`foreign${n}task${i}`, `foreign${n}`);
    }
    task.run("visible", "fixturelist");
    let plan;
    f.env.DB.beforeAll = (sql, args) => {
      plan = f.db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...args).map((row) => row.detail).join("\n");
    };
    const result = await (await search(new Request("https://fixture.invalid/v1/search?q=needle"), f.env, { userId: 1 })).json();
    assert.deepEqual(result.items.map((i) => i.id), ["visible"]);
    assert.match(plan, /SEARCH i USING INDEX items_list/);
    assert.doesNotMatch(plan, /\bSCAN i\b/);
    assert.match(plan, /item_assignees_user/);
  } finally { f.close(); }
});

await test("search cursor traverses tied timestamps without duplicate or missing tasks", async () => {
  const f = fixture();
  try {
    const { search } = modules()("src/routes/items.ts");
    f.db.prepare("INSERT INTO members VALUES('fixturelist',2,'editor',0)").run();
    const task = f.db.prepare("INSERT INTO items(id,list_id,text,position,created_by,updated_by,created_at,updated_at) VALUES(?,'fixturelist','needle',1,1,1,0,?)");
    for (let i = 0; i < 205; i++) task.run(`item${String(i).padStart(3, "0")}`, i < 150 ? 20 : 10);
    const page = async (query) => (await search(new Request(`https://fixture.invalid/v1/search?q=needle&${query}`), f.env, { userId: 2 })).json();
    const first = await page("");
    assert.equal(first.items.length, 100);
    assert.equal(first.nextOffset, 100);
    const second = await page(`cursor=${first.nextCursor}`);
    const legacySecond = await page("offset=100");
    assert.deepEqual(second.items.map((i) => i.id), legacySecond.items.map((i) => i.id));
    const third = await page(`cursor=${second.nextCursor}`);
    assert.equal(third.mayHaveMore, false);
    assert.equal(third.nextCursor, null);
    const all = [...first.items, ...second.items, ...third.items];
    assert.equal(all.length, 205);
    assert.equal(new Set(all.map((i) => i.id)).size, 205);
    await assert.rejects(() => page("cursor=invalid"), /cursor is invalid/);
    await assert.rejects(() => page(`cursor=${first.nextCursor}&offset=1`), /cursor is invalid/);
    f.db.prepare("INSERT INTO list_removals VALUES('fixturelist',2,1,0)").run();
    assert.equal((await page(`cursor=${first.nextCursor}`)).items.length, 0);
  } finally { f.close(); }
});

async function reviewFixture(post, remove = async () => {}) {
  const f = fixture();
  const load = modules({ [resolve(root, "src/discord.ts")]: { postToThread: post, urgentAlert: async () => {} } });
  const token = "x".repeat(40);
  const hash = await load("src/crypto.ts").hashKey(token);
  f.db.prepare(`INSERT INTO uploads(id,user_id,name,extension,size,parts,status,review_hash,created_at,expires_at,reserved)
    VALUES('reviewupload',1,'fixture.png','png',8,1,'held',?,0,?,0)`).run(hash, Date.now() + 60_000);
  f.db.prepare(`INSERT INTO submissions(id,user_id,kind,title,body,attachment_id,thread_id,status,created_at)
    VALUES('reviewsubmission',1,'bug','Fixture','Fixture','reviewupload','thread','sent',0)`).run();
  f.env.REVIEW_PASSWORD = "fixture-password";
  f.env.UPLOADS = { get: async () => ({ arrayBuffer: async () => new Uint8Array(8).buffer }), delete: remove };
  const review = load("src/routes/review.ts").reviewAction;
  return { ...f, load, act: (action) => review(new Request("https://fixture.invalid/review", {
    method: "POST", body: new URLSearchParams({ password: "fixture-password", action }),
  }), f.env, token) };
}

await test("review cleanup retry never reposts an accepted attachment", async () => {
  let posts = 0, deletes = 0;
  const f = await reviewFixture(async () => { posts++; }, async () => { if (++deletes === 1) throw Error("fixture cleanup failure"); });
  try {
    assert.equal((await f.act("approve")).status, 409);
    assert.equal(f.db.prepare("SELECT review_delivery FROM uploads").get().review_delivery, "sent");
    assert.equal((await f.act("approve")).status, 200);
    assert.equal(posts, 1);
    assert.equal(f.db.prepare("SELECT status FROM uploads").get().status, "sent");
  } finally { f.close(); }
});

await test("unknown attachment delivery stays held and cannot be reposted", async () => {
  let posts = 0;
  const f = await reviewFixture(async () => { posts++; throw Error("fixture uncertain delivery"); });
  try {
    assert.equal((await f.act("approve")).status, 409);
    assert.equal((await f.act("approve")).status, 409);
    assert.equal(posts, 1);
    assert.equal(f.db.prepare("SELECT review_delivery FROM uploads").get().review_delivery, "sending");
  } finally { f.close(); }
});

await test("a definitely rejected attachment delivery remains retryable", async () => {
  let posts = 0;
  const f = await reviewFixture(async () => {
    if (++posts === 1) throw new (f.load("src/http.ts").ApiError)("unavailable", "Fixture rejected", { deliveryRejected: true });
  });
  try {
    assert.equal((await f.act("approve")).status, 409);
    assert.equal(f.db.prepare("SELECT review_delivery FROM uploads").get().review_delivery, null);
    assert.equal((await f.act("approve")).status, 200);
    assert.equal(posts, 2);
  } finally { f.close(); }
});

await test("reject cannot delete an attachment while approval owns its lease", async () => {
  let enter, release, deletes = 0;
  const entered = new Promise((done) => { enter = done; });
  const waiting = new Promise((done) => { release = done; });
  const f = await reviewFixture(async () => { enter(); await waiting; }, async () => { deletes++; });
  try {
    const approval = f.act("approve");
    await entered;
    assert.equal((await f.act("reject")).status, 409);
    assert.equal(deletes, 0);
    release();
    assert.equal((await approval).status, 200);
    assert.equal(deletes, 1);
  } finally { release(); f.close(); }
});

await test("concurrent weaker bans cannot downgrade a full ban or duplicate upload strikes", async () => {
  const f = fixture();
  try {
    const { applyBan } = modules()("src/routes/submissions.ts");
    f.db.prepare("INSERT INTO sessions(id,user_id,key_hash,label,created_at,last_seen_at) VALUES('fixture-session',1,'fixture-hash','Fixture',0,0)").run();
    await Promise.all([
      applyBan(f.env, 1, "full", "Fixture full", "fixture-upload"),
      applyBan(f.env, 1, "upload", "Fixture lower", "fixture-upload"),
      applyBan(f.env, 1, "upload", "Fixture retry", "fixture-upload"),
    ]);
    assert.equal(f.db.prepare("SELECT level FROM bans WHERE lifted_at IS NULL").get().level, "full");
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM strikes WHERE level='upload'").get().n, 1);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM sessions").get().n, 0);
  } finally { f.close(); }
});

await test("operation recovery is account-bound and never recreates a deleted result", async () => {
  const f = fixture();
  try {
    const { operationStatus } = modules()("src/routes/operations.ts");
    f.db.prepare("INSERT INTO business_operations VALUES(1,'fixture-status','createList','fingerprint','fixturelist',0)").run();
    const read = async (userId) => (await operationStatus({}, f.env, { userId }, "fixture-status")).json();
    assert.equal((await read(1)).listId, "fixturelist");
    assert.equal((await read(2)).state, "unknown");
    f.db.prepare("UPDATE lists SET deleted_at=1 WHERE id='fixturelist'").run();
    assert.equal((await read(1)).state, "unavailable");
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM lists WHERE deleted_at IS NULL").get().n, 0);
  } finally { f.close(); }
});

await test("operation recovery rechecks current removal and list scope", async () => {
  const f = fixture();
  try {
    const { operationStatus } = modules()("src/routes/operations.ts");
    f.db.prepare("INSERT INTO business_operations VALUES(2,'fixture-status','createList','fingerprint','fixturelist',0)").run();
    f.db.prepare("INSERT INTO members VALUES('fixturelist',2,'viewer',0)").run();
    const read = async (caller) => (await operationStatus({}, f.env, caller, "fixture-status")).json();
    assert.equal((await read({ userId: 2 })).state, "complete");
    assert.equal((await read({ userId: 2, listScope: '[]' })).state, "unavailable");
    f.db.prepare("INSERT INTO list_removals VALUES('fixturelist',2,1,0)").run();
    const removed = await read({ userId: 2 });
    assert.equal(removed.state, "unavailable");
    assert.equal(removed.listId, undefined);
  } finally { f.close(); }
});

await test("support operation status distinguishes uncertain delivery and safe retry", async () => {
  const f = fixture();
  try {
    const { operationStatus } = modules()("src/routes/operations.ts");
    f.db.prepare("INSERT INTO business_operations VALUES(1,'fixture-status','submitSupport','fingerprint','fixture-submission',0)").run();
    f.db.prepare("INSERT INTO submissions(id,user_id,kind,title,body,status,created_at) VALUES('fixture-submission',1,'bug','Fixture','Fixture','sending',0)").run();
    const read = async () => (await operationStatus({}, f.env, { userId: 1 }, "fixture-status")).json();
    assert.equal((await read()).state, "pending");
    f.db.prepare("UPDATE submissions SET status='failed'").run();
    assert.equal((await read()).state, "retryable");
    f.db.prepare("UPDATE submissions SET status='sent'").run();
    assert.equal((await read()).state, "complete");
    f.db.prepare("DELETE FROM submissions").run();
    assert.equal((await read()).state, "unavailable");
  } finally { f.close(); }
});

await test("cleanup preserves held/evidence/leased files and retries storage failures without releasing capacity", async () => {
  const f = fixture();
  try {
    const now = Date.now();
    const old = now - 100 * 86400_000;
    const insert = f.db.prepare(`INSERT INTO uploads(id,user_id,name,extension,size,parts,status,created_at,expires_at,keep,reserved,processing_until)
      VALUES(?,1,'fixture.txt','txt',1,1,?,?,?, ?,?,?)`);
    insert.run('expired', 'pending', old, old, 0, 1, null);
    insert.run('poison', 'pending', old, old, 0, 1, null);
    insert.run('held', 'held', old, now + 86400_000, 0, 0, null);
    insert.run('evidence', 'evidence', old, old, 1, 0, null);
    insert.run('busy', 'pending', old, old, 0, 1, now + 86400_000);
    f.env.UPLOADS = storage(new Map(['expired','poison','held','evidence','busy'].map(id => [`files/${id}`, new Uint8Array(1)])));
    f.env.UPLOADS.list = async () => ({ objects: [], truncated: false });
    const remove = f.env.UPLOADS.delete;
    f.env.UPLOADS.delete = async keys => { if (keys === 'files/poison') throw Error('fixture storage outage'); await remove(keys); };
    await modules()('src/cleanup.ts').cleanup(f.env);
    assert.equal(f.db.prepare("SELECT reserved FROM uploads WHERE id='poison'").get().reserved, 1);
    assert.equal(f.db.prepare("SELECT reserved FROM uploads WHERE id='expired'").get().reserved, 0);
    assert.ok(f.db.prepare("SELECT cleaned_at FROM uploads WHERE id='expired'").get().cleaned_at);
    assert.equal(f.env.UPLOADS.objects.has('files/expired'), false);
    for (const id of ['poison','held','evidence','busy']) assert.equal(f.env.UPLOADS.objects.has(`files/${id}`), true);
  } finally { f.close(); }
});

await test("orphan reconciliation is bounded, retains recent/known/unrecognized keys and persists continuation", async () => {
  const f = fixture();
  try {
    const old = new Date(Date.now() - 2 * 86400_000), recent = new Date();
    const removed = [], calls = [];
    f.db.prepare(`INSERT INTO uploads(id,user_id,name,extension,size,parts,status,created_at,keep,reserved)
      VALUES('known',1,'fixture.txt','txt',1,1,'evidence',0,1,0)`).run();
    f.env.UPLOADS = {
      async list(options) {
        calls.push(options);
        return { truncated: true, cursor: `next-${options.prefix}`, objects: options.prefix === 'tmp/' ? [
          { key: 'tmp/missing/0', uploaded: old }, { key: 'tmp/known/0', uploaded: old },
          { key: 'tmp/recent/0', uploaded: recent }, { key: 'tmp/unrecognized/path/0', uploaded: old },
        ] : [{ key: 'files/missing', uploaded: old }] };
      },
      async delete(keys) { removed.push(...keys); },
    };
    const { cleanup } = modules()('src/cleanup.ts');
    await cleanup(f.env);
    assert.deepEqual(removed.sort(), ['files/missing','tmp/missing/0']);
    await cleanup(f.env);
    assert.equal(calls.length, 4);
    assert.ok(calls.every(options => options.limit === 200));
    assert.equal(calls[2].cursor, 'next-tmp/');
    assert.equal(calls[3].cursor, 'next-files/');
  } finally { f.close(); }
});

await test("confirmed terminal metadata expires after retention while orphan scanning recovers later writes", async () => {
  const f = fixture();
  try {
    const old = Date.now() - 100 * 86400_000;
    f.db.prepare(`INSERT INTO uploads(id,user_id,name,extension,size,parts,status,created_at,reserved,cleaned_at,cleanup_after)
      VALUES('terminal',1,'fixture.txt','txt',1,1,'sent',?,0,?,?)`).run(old,old,Date.now()+86400_000);
    f.db.prepare(`INSERT INTO submissions(id,user_id,kind,title,body,attachment_id,status,created_at)
      VALUES('oldsubmission',1,'bug','Fixture','Fixture','terminal','sent',?)`).run(old);
    f.env.UPLOADS = storage(new Map([['tmp/terminal/0',new Uint8Array(1)]]));
    f.env.UPLOADS.list = async ({prefix}) => ({ truncated: false, objects: prefix === 'tmp/' ? [{ key:'tmp/terminal/0',uploaded:new Date(old) }] : [] });
    const { cleanup } = modules()('src/cleanup.ts');
    await cleanup(f.env);
    assert.equal(f.db.prepare("SELECT id FROM uploads WHERE id='terminal'").get(), undefined);
    assert.equal(f.db.prepare("SELECT id FROM submissions WHERE id='oldsubmission'").get(), undefined);
    // Another cleanup job may have read this row before it was removed.
    // The next pass should still work, whichever job finished first.
    await cleanup(f.env);
    assert.equal(f.env.UPLOADS.objects.has('tmp/terminal/0'), false);
  } finally { f.close(); }
});

await test("orphan storage failure preserves its cursor and does not block independent row maintenance", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO maintenance_state(name,cursor) VALUES('r2-orphans:tmp/','previous-page')").run();
    f.db.prepare("INSERT INTO export_tokens(token_hash,user_id,list_id,format,expires_at) VALUES('expired',1,'fixturelist','json',0)").run();
    f.env.UPLOADS = {
      async list({prefix}) { return { truncated: true, cursor: 'next-page', objects: prefix === 'tmp/' ? [{key:'tmp/orphan/0',uploaded:new Date(0)}] : [] }; },
      async delete() { throw Error('fixture orphan deletion outage'); },
    };
    await assert.rejects(() => modules()('src/cleanup.ts').cleanup(f.env), /maintenance jobs failed/);
    assert.equal(f.db.prepare("SELECT cursor FROM maintenance_state WHERE name='r2-orphans:tmp/'").get().cursor, 'previous-page');
    assert.equal(f.db.prepare("SELECT token_hash FROM export_tokens WHERE token_hash='expired'").get(), undefined);
  } finally { f.close(); }
});

await test("undo detects same-field changes that return to the original post-value", async () => {
  const f = undoFixture();
  try {
    f.db.prepare("UPDATE items SET notes='C',version=version+1 WHERE id='fixtureitem'").run();
    f.db.prepare("UPDATE items SET notes='B',version=version+1 WHERE id='fixtureitem'").run();
    await assert.rejects(() => f.undo({},f.env,{userId:1},'fixturelist'), /mutation_allowed/);
    assert.equal(f.db.prepare("SELECT notes FROM items").get().notes, 'B');
    assert.equal(f.db.prepare("SELECT undone FROM activity WHERE kind='item.edited'").get().undone, 0);
    assert.equal(f.db.prepare("SELECT revision FROM lists").get().revision, 1);
  } finally { f.close(); }
});

await test("task patch races leave no incorrect inverse, revision or assignment notification", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO members(list_id,user_id,role,added_at) VALUES('fixturelist',2,'viewer',0)").run();
    f.db.prepare("INSERT INTO items(id,list_id,text,done,position,created_by,updated_by,created_at,updated_at) VALUES('fixtureitem','fixturelist','Task',0,1,1,1,0,0)").run();
    let injected = false;
    f.env.DB.beforeStatement = sql => {
      if (!injected && sql.includes('UPDATE items SET done')) {
        injected = true;
        f.db.prepare("UPDATE items SET priority=2,version=version+1 WHERE id='fixtureitem'").run();
      }
    };
    const { updateItem } = modules()('src/routes/items.ts');
    const result = await updateItem(new Request('https://fixture.invalid',{method:'PATCH',body:JSON.stringify({assigneeIds:[2]})}), f.env,{userId:1},'fixtureitem');
    assert.equal(result.status, 409);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM notifications").get().n,0);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM activity").get().n,0);
    assert.equal(f.db.prepare("SELECT assignees FROM items").get().assignees,null);
    assert.equal(f.db.prepare("SELECT revision FROM lists").get().revision,1);
  } finally { f.close(); }
});

await test("split undo preserves a child moved away and back even without a version change", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO items(id,list_id,text,done,position,created_by,updated_by,created_at,updated_at) VALUES('fixtureitem','fixturelist','Original',0,1,1,1,0,0)").run();
    const load = modules({ [resolve(root,'src/users.ts')]: { usersById: async () => new Map() } });
    await load('src/routes/items.ts').splitItem(new Request('https://fixture.invalid',{method:'POST',body:JSON.stringify({parts:['First','Second','Third'],version:1})}),f.env,{userId:1},'fixtureitem');
    const child = f.db.prepare("SELECT id,position FROM items WHERE id <> 'fixtureitem' LIMIT 1").get();
    f.db.prepare("UPDATE items SET position = position+10 WHERE id=?").run(child.id);
    f.db.prepare("UPDATE items SET position = ? WHERE id=?").run(child.position,child.id);
    await assert.rejects(() => load('src/routes/undo.ts').undoLast({},f.env,{userId:1},'fixturelist'),/mutation_allowed/);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM items WHERE deleted_at IS NULL").get().n,3);
    assert.equal(f.db.prepare("SELECT text FROM items WHERE id='fixtureitem'").get().text,'First');
  } finally { f.close(); }
});

await test("list rename undo detects an intervening rename back to the same title", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO activity(list_id,revision,actor_id,kind,data,created_at) VALUES('fixturelist',1,1,'list.renamed',?,?)")
      .run(JSON.stringify({from:'Before',to:'Fixture'}),Date.now());
    f.db.prepare("UPDATE lists SET title='Other' WHERE id='fixturelist'").run();
    f.db.prepare("UPDATE lists SET title='Fixture' WHERE id='fixturelist'").run();
    await assert.rejects(() => modules()('src/routes/undo.ts').undoLast({},f.env,{userId:1},'fixturelist'),/mutation_allowed/);
    assert.equal(f.db.prepare("SELECT title FROM lists").get().title,'Fixture');
  } finally { f.close(); }
});

await test("additive migrations preserve populated legacy and over-cap data", async () => {
  const db = new DatabaseSync(':memory:');
  try {
    const names = readdirSync(resolve(root,'migrations')).filter(name => name.endsWith('.sql')).sort();
    for (const name of names.filter(name => Number(name.slice(0,4)) <= 16)) db.exec(readFileSync(resolve(root,'migrations',name),'utf8'));
    db.prepare("INSERT INTO users(user_id,key_hash,created_at,last_seen_at) VALUES(1,'fixture',0,0)").run();
    const list = db.prepare("INSERT INTO lists(id,owner_id,title,share_code,created_at,updated_at) VALUES(?,1,'Legacy',?,0,0)");
    for(let n=0;n<51;n++) list.run(`legacy${n}`,`CODE${n}`);
    const item = db.prepare("INSERT INTO items(id,list_id,text,done,position,created_by,updated_by,created_at,updated_at) VALUES(?,'legacy0','Legacy task',0,?,1,1,0,0)");
    for(let n=0;n<501;n++) item.run(`olditem${n}`,n);
    for(const name of names.filter(name => Number(name.slice(0,4)) > 16)) db.exec(readFileSync(resolve(root,'migrations',name),'utf8'));
    assert.equal(db.prepare('SELECT COUNT(*) n FROM lists').get().n,51);
    assert.equal(db.prepare('SELECT COUNT(*) n FROM items').get().n,501);
    assert.equal(db.prepare('SELECT COUNT(*) n FROM item_field_generations').get().n,501);
    db.prepare("UPDATE items SET text='Still editable' WHERE id='olditem0'").run();
    assert.equal(db.prepare("SELECT text FROM item_field_generations WHERE item_id='olditem0'").get().text,1);
    assert.throws(() => list.run('newlegacy','NEWCODE'),/capacity:lists/);
    assert.throws(() => item.run('newitem',999),/capacity:tasks/);
    assert.deepEqual(db.prepare('PRAGMA foreign_key_check').all(),[]);
  } finally { db.close(); }
});

await test("retained creation tombstones never recreate a permanently deleted task", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO request_keys(user_id,key,item_id,created_at) VALUES(1,'oldrequest','deleteditem',0)").run();
    const {addItem} = modules()('src/routes/items.ts');
    await assert.rejects(() => addItem(new Request('https://fixture.invalid',{method:'POST',body:JSON.stringify({text:'Recovered draft',requestKey:'oldrequest'})}),f.env,{userId:1},'fixturelist'), error => error.code === 'conflict');
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM items').get().n,0);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM request_keys').get().n,1);
  } finally { f.close(); }
});

await test("upload start identity recovers progress at capacity and rejects changed input or deleted resources", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO preferences VALUES(?,?,0)").run(1,'{"uploadWarningAccepted":true}');
    const uploads = modules()('src/routes/uploads.ts');
    const request = (key,size=10) => new Request('https://fixture.invalid',{method:'POST',headers:key?{'x-checkpoint-operation':key}:{},body:JSON.stringify({name:'fixture.txt',size})});
    const first = await (await uploads.startUpload(request('fixture-upload-start'),f.env,{userId:1})).json();
    f.db.prepare("UPDATE uploads SET received=1,status='complete' WHERE id=?").run(first.uploadId);
    for(let n=0;n<4;n++) await uploads.startUpload(request(),f.env,{userId:1});
    const again = await (await uploads.startUpload(request('fixture-upload-start'),f.env,{userId:1})).json();
    assert.equal(again.uploadId,first.uploadId);
    assert.equal(again.received,1);
    assert.equal(again.status,'complete');
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM uploads').get().n,5);
    await assert.rejects(() => uploads.startUpload(request('fixture-upload-start',11),f.env,{userId:1}),error=>error.code==='conflict');
    await assert.rejects(() => uploads.getUpload({},f.env,{userId:2},first.uploadId),error=>error.code==='not_found');
    const metadata = await (await uploads.getUpload({},f.env,{userId:1},first.uploadId)).json();
    assert.equal(metadata.received,1);
    assert.equal(Object.hasOwn(metadata,'processing_token'),false);
    assert.equal(Object.hasOwn(metadata,'review_hash'),false);
    f.db.prepare('DELETE FROM uploads WHERE id=?').run(first.uploadId);
    await assert.rejects(() => uploads.startUpload(request('fixture-upload-start'),f.env,{userId:1}),error=>error.code==='conflict');
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM uploads').get().n,4);
  } finally { f.close(); }
});

await test("upload reservation and operation mapping roll back together", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO preferences VALUES(?,?,0)").run(1,'{"uploadWarningAccepted":true}');
    f.env.DB.beforeStatement = sql => { if(sql.includes('INSERT INTO business_operations')) throw Error('fixture mapping failure'); };
    const request = new Request('https://fixture.invalid',{method:'POST',headers:{'x-checkpoint-operation':'fixture-upload-atomic'},body:JSON.stringify({name:'fixture.txt',size:10})});
    await assert.rejects(() => modules()('src/routes/uploads.ts').startUpload(request,f.env,{userId:1}),/mapping failure/);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM uploads').get().n,0);
    assert.equal(f.db.prepare('SELECT COUNT(*) n FROM business_operations').get().n,0);
  } finally { f.close(); }
});

await test("expired preparation is retryable while uncertain started delivery remains pending", async () => {
  const f=fixture();
  try {
    f.db.prepare("INSERT INTO submissions(id,user_id,kind,title,body,status,created_at) VALUES('staleprepared',1,'bug','Fixture','Fixture','prepared',?)").run(Date.now()-10*60_000);
    f.db.prepare("INSERT INTO business_operations VALUES(1,'stale-report-op','submitSupport','fixture','staleprepared',0)").run();
    const {operationStatus}=modules()('src/routes/operations.ts');
    const read=async()=> (await operationStatus({},f.env,{userId:1},'stale-report-op')).json();
    assert.equal((await read()).state,'retryable');
    f.db.prepare("UPDATE submissions SET status='sending'").run();
    assert.equal((await read()).state,'pending');
    f.db.prepare("UPDATE submissions SET status='sent'").run();
    const sent=await read();
    assert.equal(sent.state,'complete');
    assert.ok(Number.isSafeInteger(sent.nextAllowedAt));
  } finally {f.close();}
});

await test("unused OAuth cleanup protects dated use, all users' grants and undated legacy/permanent clients",async()=>{
 const f=fixture();try{
  const {oauthStore,cleanUnusedClients}=modules()('src/mcp/OAuthStore.ts');
  f.env.OAUTH_KV={get:async key=>key==='client:legacy'?JSON.stringify({clientId:'legacy'}):null};
  const dcr=oauthStore(f.env,{dynamicRegistration:true}), normal=oauthStore(f.env);
  for(const id of ['unused','fresh','used','shared'])await dcr.put(`client:${id}`,JSON.stringify({clientId:id}));
  await normal.put('client:permanent',JSON.stringify({clientId:'permanent'}));
  await normal.get('client:legacy');
  f.db.prepare("UPDATE mcp_client_registrations SET last_used_at=? WHERE client_key<>'client:fresh'").run(Date.now()-31*86400000);
  await normal.get('client:used');
  await normal.put('grant:2:live',JSON.stringify({clientId:'shared'}));
  await normal.put('grant:1:expired',JSON.stringify({clientId:'shared'}),{expiration:1});
  await cleanUnusedClients(f.env);
  assert.equal(await normal.get('client:unused'),null);
  for(const id of ['fresh','used','shared','legacy','permanent'])assert.ok(await normal.get(`client:${id}`),`Lost protected ${id}`);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM mcp_client_registrations WHERE client_key IN ('client:legacy','client:permanent')").get().n,0);
  assert.equal(f.db.prepare("SELECT value FROM mcp_oauth_state WHERE key='client:unused'").get().value,null);
 }finally{f.close();}
});
await test("OAuth tombstones shadow legacy values through expiry and explicit revocation",async()=>{
 const f=fixture();try{
  const {oauthStore,cleanUnusedClients}=modules()('src/mcp/OAuthStore.ts');
  f.env.OAUTH_KV={get:async()=>JSON.stringify({clientId:'old-copy'})};
  const store=oauthStore(f.env,{dynamicRegistration:true});
  await store.put('client:unused',JSON.stringify({clientId:'unused'}));
  f.db.exec('UPDATE mcp_client_registrations SET last_used_at=0');await cleanUnusedClients(f.env);
  assert.equal(await store.get('client:unused'),null);
  await store.delete('grant:1:revoked');assert.equal(await store.get('grant:1:revoked'),null);
  await store.put('token:1:expired','{}',{expiration:1});assert.equal(await store.get('token:1:expired'),null);
 }finally{f.close();}
});
await test("unknown live grant metadata blocks destructive OAuth registration cleanup",async()=>{
 const f=fixture();try{
  const {oauthStore,cleanUnusedClients}=modules()('src/mcp/OAuthStore.ts');f.env.OAUTH_KV={get:async()=>null};
  const store=oauthStore(f.env,{dynamicRegistration:true});await store.put('client:unused','{}');
  f.db.exec('UPDATE mcp_client_registrations SET last_used_at=0');await store.put('grant:1:malformed','not-json');
  await cleanUnusedClients(f.env);assert.notEqual(f.db.prepare("SELECT value FROM mcp_oauth_state WHERE key='client:unused'").get().value,null);
  f.db.exec("UPDATE mcp_oauth_state SET expires_at=1 WHERE key='grant:1:malformed'");await cleanUnusedClients(f.env);
  assert.equal(await store.get('client:unused'),null);
 }finally{f.close();}
});
await test("OAuth registration tracking is atomic and idle retirement is bounded",async()=>{
 const f=fixture();try{
  const {oauthStore,cleanUnusedClients}=modules()('src/mcp/OAuthStore.ts');f.env.OAUTH_KV={get:async()=>null};
  f.env.DB.beforeStatement=sql=>{if(sql.includes('INSERT INTO mcp_client_registrations'))throw Error('Fixture registration failure');};
  await assert.rejects(oauthStore(f.env,{dynamicRegistration:true}).put('client:atomic','{}'));
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM mcp_oauth_state WHERE key='client:atomic'").get().n,0);
  delete f.env.DB.beforeStatement;
  for(let n=0;n<201;n++){const key=`client:bounded-${n}`;f.db.prepare('INSERT INTO mcp_oauth_state VALUES(?, ?, NULL, NULL)').run(key,'{}');f.db.prepare('INSERT INTO mcp_client_registrations VALUES(?,0,0)').run(key);}
  await cleanUnusedClients(f.env);assert.equal(f.db.prepare('SELECT COUNT(*) n FROM mcp_oauth_state WHERE value IS NULL').get().n,200);
  await cleanUnusedClients(f.env);assert.equal(f.db.prepare('SELECT COUNT(*) n FROM mcp_oauth_state WHERE value IS NULL').get().n,201);
 }finally{f.close();}
});

await test("100 and 500 changed tasks use bounded delta bindings and preserve removals, comments and presence",async()=>{
 for(const count of [100,500]){
  const f=fixture();try{
   const {changesPayload}=modules({[resolve(root,'src/users.ts')]:{usersById:async()=>new Map()}})('src/routes/lists.ts');
   const item=f.db.prepare("INSERT INTO items(id,list_id,text,position,created_by,updated_by,created_at,updated_at) VALUES(?,'fixturelist',?, ?,1,2,0,0)");
   const event=f.db.prepare("INSERT INTO activity(list_id,revision,actor_id,kind,item_id,created_at) VALUES('fixturelist',?,2,'item.edited',?,0)");
   for(let n=0;n<count;n++){const id=`delta${String(n).padStart(4,'0')}`;item.run(id,`Task ${n}`,n);event.run(n+2,id);}
   f.db.prepare("UPDATE lists SET revision=? WHERE id='fixturelist'").run(count+1);
   f.db.prepare("UPDATE items SET deleted_at=1 WHERE id=?").run(`delta${String(count-1).padStart(4,'0')}`);
   f.db.prepare("INSERT INTO comments(id,item_id,list_id,author_id,body,created_at) VALUES('fixturecomment','delta0000','fixturelist',2,'Comment',0)").run();
   f.db.prepare("INSERT INTO presence(list_id,user_id,item_id,place_id,updated_at) VALUES('fixturelist',2,'delta0000',123,?)").run(Date.now());
   let bounded=false;
   f.env.DB.beforeAll=(sql,args)=>{if(sql.includes('i.id IN')){assert.equal(args.length,2);assert.equal(JSON.parse(args[1]).length,count);bounded=true;}};
   const result=await changesPayload(f.env,1,'fixturelist',1);
   assert.equal(result.mode,'delta');assert.equal(result.items.length,count-1);assert.equal(result.removed.length,1);
   assert.equal(result.items.find(item=>item.id==='delta0000').commentCount,1);
   assert.equal(result.presence[0].userId,2);assert.equal(result.othersChanged,true);assert.ok(bounded);
  }finally{f.close();}
 }
});
await test("repeated task events deduplicate while mixed or missing history falls back to the full list",async()=>{
 const f=fixture();try{
  const {changesPayload}=modules({[resolve(root,'src/users.ts')]:{usersById:async()=>new Map()}})('src/routes/lists.ts');
  f.db.exec("INSERT INTO items(id,list_id,text,position,created_by,updated_by,created_at,updated_at) VALUES('repeatitem','fixturelist','Repeated',1,1,1,0,0)");
  const event=f.db.prepare("INSERT INTO activity(list_id,revision,actor_id,kind,item_id,created_at) VALUES('fixturelist',?,1,'item.edited','repeatitem',0)");
  for(let n=2;n<=501;n++)event.run(n);
  f.db.exec("UPDATE lists SET revision=501 WHERE id='fixturelist'");
  const delta=await changesPayload(f.env,1,'fixturelist',1);assert.equal(delta.mode,'delta');assert.equal(delta.items.length,1);assert.equal(delta.othersChanged,false);
  f.db.exec("UPDATE activity SET kind='list.renamed' WHERE revision=501");
  const mixed=await changesPayload(f.env,1,'fixturelist',1);assert.notEqual(mixed.mode,'delta');assert.equal(mixed.list.id,'fixturelist');
  f.db.exec("UPDATE activity SET kind='item.edited' WHERE revision=501; DELETE FROM activity WHERE revision=250");
  const gap=await changesPayload(f.env,1,'fixturelist',1);assert.notEqual(gap.mode,'delta');assert.equal(gap.items.length,1);
 }finally{f.close();}
});


function consolidationFixture() {
  const f = fixture();
  const routes = modules({ [resolve(root, "src/users.ts")]: { usersById: async () => new Map() } })("src/routes/consolidation.ts");
  f.send = (body, key = "local-sync:fixture-request", userId = 1) => routes.step(new Request("https://fixture.invalid/v1/local/step", {
    method: "POST", headers: { "x-checkpoint-operation": key }, body: JSON.stringify(body),
  }), f.env, { userId });
  f.routes = routes;
  f.body = { localListId: "local-list:fixture0001", listFields: { title: "Local list" }, tasks: [
    { kind: "addItem", localItemId: "local-task:fixture0001", fields: { text: "Local task", done: true, notes: "Keep these notes", priority: 2 } },
  ] };
  return f;
}

await test("local consolidation creates list and tasks with persistent identities", async () => {
 const f=consolidationFixture();try {
  const result=await (await f.send(f.body)).json();
  assert.equal(result.committed,true);assert.equal(result.detail.items.length,1);
  assert.equal(result.detail.items[0].text,"Local task");assert.equal(result.detail.items[0].notes,"Keep these notes");
  assert.equal(result.detail.items[0].done,true);assert.equal(result.detail.list.doneCount,1);
  assert.equal(result.bindings[f.body.localListId],result.listId);
  assert.equal(result.bindings[f.body.tasks[0].localItemId],result.detail.items[0].id);
 } finally {f.close();}
});
await test("retrying a lost consolidation response creates no duplicate resources",async()=>{
 const f=consolidationFixture();try {
  const first=await(await f.send(f.body)).json();const repeated=await(await f.send(f.body)).json();
  assert.equal(first.listId,repeated.listId);assert.equal(repeated.detail.items.length,1);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM lists").get().n,2);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM items").get().n,1);
 }finally{f.close();}
});
await test("consolidation request identities cannot be reused for different content",async()=>{
 const f=consolidationFixture();try {
  await f.send(f.body);const changed=structuredClone(f.body);changed.listFields.title="Different";
  await assert.rejects(f.send(changed),/different content/);
 }finally{f.close();}
});
await test("stale list review rolls back every task mapping and retry receipt",async()=>{
 const f=consolidationFixture();try {
  const body={...f.body,remoteListId:"fixturelist",expectedRevision:0};
  await assert.rejects(f.send(body),/online work changed/);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM items").get().n,0);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM business_operations").get().n,0);
  assert.equal(f.db.prepare("SELECT revision FROM lists WHERE id='fixturelist'").get().revision,1);
 }finally{f.close();}
});
await test("stale task review rolls back the list revision and earlier writes",async()=>{
 const f=consolidationFixture();try {
  f.db.exec("INSERT INTO items(id,list_id,text,position,created_by,updated_by,created_at,updated_at) VALUES('existingtask','fixturelist','Original',1,1,1,0,0)");
  const body={localListId:f.body.localListId,remoteListId:"fixturelist",expectedRevision:1,tasks:[
   f.body.tasks[0],{kind:"updateItem",localItemId:"local-task:existingtask",remoteItemId:"existingtask",expectedVersion:0,fields:{text:"Must not overwrite"}}
  ]};
  await assert.rejects(f.send(body),/online work changed/);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM items").get().n,1);
  assert.equal(f.db.prepare("SELECT text FROM items WHERE id='existingtask'").get().text,"Original");
  assert.equal(f.db.prepare("SELECT revision FROM lists WHERE id='fixturelist'").get().revision,1);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM business_operations").get().n,0);
 }finally{f.close();}
});
await test("a local identity cannot be uploaded again under a fresh request identifier",async()=>{
 const f=consolidationFixture();try {
  const first=await(await f.send(f.body)).json();
  await assert.rejects(f.send({...f.body,expectedRevision:first.detail.revision},"local-sync:second-request"),/already consolidated/);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM items").get().n,1);
 }finally{f.close();}
});
await test("consolidation cannot write another owner's list",async()=>{
 const f=consolidationFixture();try {
  await assert.rejects(f.send({...f.body,remoteListId:"fixturelist",expectedRevision:1},"local-sync:foreign-request",2),/no longer have access/);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM items").get().n,0);
 }finally{f.close();}
});
await test("consolidation bindings are private to the authenticated account",async()=>{
 const f=consolidationFixture();try {
  await f.send(f.body);
  const read=(userId)=>f.routes.bindings(new Request("https://fixture.invalid",{method:"POST",body:JSON.stringify({ids:[f.body.localListId]})}),f.env,{userId});
  assert.equal(Object.keys((await(await read(1)).json()).bindings).length,1);
  assert.equal(Object.keys((await(await read(2)).json()).bindings).length,0);
 }finally{f.close();}
});
await test("production consolidation stays closed without its explicit release flag",async()=>{
 const f=consolidationFixture();try {
  f.env.environmentName="production";
  await assert.rejects(f.send(f.body),/not available/);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM business_operations").get().n,0);
 }finally{f.close();}
});
await test("the production release flag enables account-bound consolidation",async()=>{
 const f=consolidationFixture();try {
  f.env.environmentName="production";f.env.localWorkspacesEnabled="true";
  const result=await(await f.send(f.body)).json();
  assert.equal(result.committed,true);
  assert.equal(result.detail.items.length,1);
  assert.equal(f.db.prepare("SELECT owner_id FROM lists WHERE id=?").get(result.listId).owner_id,1);
 }finally{f.close();}
});
await test("a task from a different list cannot be changed through consolidation",async()=>{
 const f=consolidationFixture();try {
  const first=await(await f.send(f.body)).json();
  await assert.rejects(f.send({localListId:"local-list:otherlocal",remoteListId:"fixturelist",expectedRevision:1,tasks:[{kind:"deleteItem",localItemId:"local-task:otherlocal",remoteItemId:first.detail.items[0].id,expectedVersion:1}]},"local-sync:cross-list-request"),/online work changed/);
  assert.equal(f.db.prepare("SELECT deleted_at FROM items").get().deleted_at,null);
 }finally{f.close();}
});


await test("list owner cannot be removed by an admin or by self", async () => {
 const f=fixture(); try {
  f.db.prepare("INSERT INTO members VALUES('fixturelist',2,'admin',0)").run();
  const load=modules(); const sharing=load('src/routes/sharing.ts');
  for(const actor of [1,2]) {
   await assert.rejects(sharing.deleteMember(new Request('https://fixture.invalid',{method:'DELETE'}),f.env,{userId:actor},'fixturelist','1'), /owner cannot be removed/);
   assert.equal((await load('src/access.ts').resolveAccess(f.env,'fixturelist',1)).role,'owner');
   assert.equal(f.db.prepare('SELECT COUNT(*) n FROM list_removals').get().n,0);
  }
 } finally {f.close();}
});
await test("database rejects owner removal records and owner access ignores legacy records", async () => {
 const f=fixture();try {
  assert.throws(()=>f.db.prepare("INSERT INTO list_removals VALUES('fixturelist',1,2,0)").run(), /access:owner/);
  f.db.prepare("INSERT INTO list_removals VALUES('fixturelist',3,2,0)").run();
  assert.throws(()=>f.db.prepare("UPDATE list_removals SET user_id=1 WHERE user_id=3").run(), /access:owner/);
  f.db.exec('DROP TRIGGER list_removals_owner_insert');
  f.db.prepare("INSERT INTO list_removals VALUES('fixturelist',1,2,0)").run();
  assert.equal((await modules()('src/access.ts').resolveAccess(f.env,'fixturelist',1)).role,'owner');
 }finally{f.close();}
});
for (const action of ['putMember','deleteMember']) {
 await test(`a new admin promotion blocks an older ${action} transaction without side effects`,async()=>{
  const f=fixture();try {
   f.db.prepare("INSERT INTO members VALUES('fixturelist',2,'admin',0)").run();
   f.db.prepare("INSERT INTO members VALUES('fixturelist',3,'editor',0)").run();
   const revision=f.db.prepare("SELECT revision FROM lists WHERE id='fixturelist'").get().revision;
   let promoted=false;
   f.env.DB.afterRead=async(sql)=>{
    if(!promoted && sql.includes('SELECT role FROM members')) {promoted=true;f.db.prepare("UPDATE members SET role='admin' WHERE list_id='fixturelist' AND user_id=3").run();}
   };
   const sharing=modules({[resolve(root,'src/users.ts')]:{userExists:async()=>true}})('src/routes/sharing.ts');
   await assert.rejects(sharing[action](new Request('https://fixture.invalid',{method:action==='putMember'?'PUT':'DELETE',...(action==='putMember'?{body:JSON.stringify({role:'viewer'})}:{})}),f.env,{userId:2},'fixturelist','3'), /mutation_allowed/);
   assert.equal(f.db.prepare("SELECT role FROM members WHERE user_id=3").get().role,'admin');
   assert.equal(f.db.prepare('SELECT COUNT(*) n FROM list_removals').get().n,0);
   assert.equal(f.db.prepare('SELECT COUNT(*) n FROM notifications').get().n,0);
   assert.equal(f.db.prepare('SELECT COUNT(*) n FROM mutation_guards').get().n,0);
   assert.equal(f.db.prepare("SELECT revision FROM lists WHERE id='fixturelist'").get().revision,revision);
  }finally{f.close();}
 });
}
await test("a revoked admin cannot finish a previously authorized membership write",async()=>{
 const f=fixture();try {
  f.db.prepare("INSERT INTO members VALUES('fixturelist',2,'admin',0)").run();
  let revoked=false;
  f.env.DB.afterRead=async(sql)=>{if(!revoked&&sql.includes('SELECT role FROM members')){revoked=true;f.db.prepare("DELETE FROM members WHERE list_id='fixturelist' AND user_id=2").run();}};
  const sharing=modules({[resolve(root,'src/users.ts')]:{userExists:async()=>true}})('src/routes/sharing.ts');
  await assert.rejects(sharing.putMember(new Request('https://fixture.invalid',{method:'PUT',body:JSON.stringify({role:'editor'})}),f.env,{userId:2},'fixturelist','3'),/mutation_allowed/);
  assert.equal(f.db.prepare('SELECT COUNT(*) n FROM members WHERE user_id=3').get().n,0);
 }finally{f.close();}
});
await test("owner can manage admins and an admin can leave voluntarily",async()=>{
 const f=fixture();try {
  f.db.prepare("INSERT INTO members VALUES('fixturelist',2,'admin',0)").run();
  const sharing=modules({[resolve(root,'src/users.ts')]:{userExists:async()=>true}})('src/routes/sharing.ts');
  await sharing.putMember(new Request('https://fixture.invalid',{method:'PUT',body:JSON.stringify({role:'admin'})}),f.env,{userId:1},'fixturelist','3');
  await sharing.deleteMember(new Request('https://fixture.invalid',{method:'DELETE'}),f.env,{userId:3},'fixturelist','3');
  assert.equal(f.db.prepare('SELECT COUNT(*) n FROM members WHERE user_id=3').get().n,0);
  await sharing.deleteMember(new Request('https://fixture.invalid',{method:'DELETE'}),f.env,{userId:1},'fixturelist','2');
  assert.equal(f.db.prepare('SELECT COUNT(*) n FROM members').get().n,0);
 }finally{f.close();}
});

await test("review forms reject oversized streamed bodies before any review side effect", async () => {
  let removed = 0, cancelled = false;
  const f = await reviewFixture(async () => {}, async () => { removed++; });
  try {
    const stream = new ReadableStream({
      start(controller) { controller.enqueue(new TextEncoder().encode("padding=" + "x".repeat(9000))); },
      cancel() { cancelled = true; },
    });
    const request = new Request("https://fixture.invalid/review", {
      method: "POST", headers: { "content-type": "application/x-www-form-urlencoded", "content-length": "1" },
      body: stream, duplex: "half",
    });
    await assert.rejects(() => f.load("src/routes/review.ts").reviewAction(request, f.env, "x".repeat(40)), (error) => error.code === "too_large");
    assert.equal(cancelled, true);
    assert.equal(removed, 0);
    assert.equal(f.db.prepare("SELECT status FROM uploads").get().status, "held");
  } finally { f.close(); }
});

await test("bounded form reader accepts browser forms and refuses unsupported or declared oversized bodies", async () => {
  const { readForm } = modules()("src/http.ts");
  const fields = await readForm(new Request("https://fixture.invalid", { method: "POST", body: new URLSearchParams({ password: "a+b & c", action: "reject" }) }));
  assert.equal(fields.get("password"), "a+b & c");
  await assert.rejects(() => readForm(new Request("https://fixture.invalid", { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded", "content-length": "9000" }, body: "x" })), (error) => error.code === "too_large");
  await assert.rejects(() => readForm(new Request("https://fixture.invalid", { method: "POST", body: "password=x" })), (error) => error.code === "bad_request");
});

await test("foreign and missing comment deletions have identical refusals and preserve the comment", async () => {
  const f = fixture();
  try {
    f.db.prepare("INSERT INTO items(id,list_id,text,position,created_by,updated_by,created_at,updated_at) VALUES('fixturetask','fixturelist','Private task',1,1,1,0,0)").run();
    f.db.prepare("INSERT INTO comments(id,item_id,list_id,author_id,body,created_at) VALUES('fixturecomment','fixturetask','fixturelist',1,'Private comment',0)").run();
    const load = modules();
    const { deleteComment } = load("src/routes/comments.ts");
    const { errorResponse } = load("src/http.ts");
    const refusal = async (id) => {
      try { return await deleteComment({}, f.env, { userId: 2 }, id); }
      catch (error) { return errorResponse(error); }
    };
    const hidden = await refusal("fixturecomment"), missing = await refusal("missingcomment");
    assert.equal(hidden.status, 404);
    assert.equal(missing.status, 404);
    assert.equal(await hidden.text(), await missing.text());
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM comments").get().n, 1);
    assert.equal((await deleteComment({}, f.env, { userId: 1 }, "fixturecomment")).status, 200);
    assert.equal(f.db.prepare("SELECT COUNT(*) n FROM comments").get().n, 0);
  } finally { f.close(); }
});

console.log(`Passed ${passed} isolated regression checks.`);
