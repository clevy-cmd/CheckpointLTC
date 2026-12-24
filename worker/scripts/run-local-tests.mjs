import { spawn } from "node:child_process";
import { once } from "node:events";
import { cp, mkdtemp, writeFile, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { randomBytes } from "node:crypto";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const wrangler = join(root, "node_modules/wrangler/bin/wrangler.js");
const selected = process.argv.slice(2);
const suites = selected.length ? selected : ["permission", "feature", "mcp"];
if (suites.some((suite) => !["permission", "feature", "mcp"].includes(suite))) throw new Error("Unknown local suite");
const delay = (ms) => new Promise((done) => setTimeout(done, ms));

async function freePort() {
  const server = createServer();
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const port = server.address().port;
  await new Promise((done) => server.close(done));
  return port;
}

async function run(args, env, quiet = false) {
  const child = spawn(process.execPath, args, { cwd: root, env, stdio: quiet ? ["ignore", "pipe", "pipe"] : "inherit", windowsHide: true });
  let output = "";
  if (quiet) {
    const capture = (data) => { output = (output + data.toString()).slice(-12_000); };
    child.stdout.on("data", capture);
    child.stderr.on("data", capture);
  }
  const [code] = await once(child, "exit");
  if (code !== 0) throw new Error(`Local command failed (${code}): ${args[0]}\n${output}`);
}

for (const suite of suites) {
  // Give each suite its own temporary storage and rate limits.
  // Do not use production or staging data.
  const folder = await mkdtemp(join(tmpdir(), "checkpointltc-tests-"));
  const configPath = join(folder, "wrangler.json");
  const state = join(folder, "state");
  const port = await freePort();
  const inspectorPort = await freePort();
  const origin = `http://127.0.0.1:${port}`;
  const env = {
    ...process.env, CI: "true", WRANGLER_SEND_METRICS: "false",
    apiUrl: origin, mcpTestOrigin: origin, persistTo: state,
    CHECKPOINT_TEST_CONFIG: configPath,
  };
  const limit = (name, namespace_id, count) => ({ name, namespace_id, simple: { limit: count, period: 60 } });
  const config = {
    name: "checkpointltc-local-tests", main: join(root, "src/index.ts"),
    compatibility_date: "2026-11-01", compatibility_flags: ["global_fetch_strictly_public"],
    rules: [{ type: "Data", globs: ["**/*.png"], fallthrough: true }],
    assets: { directory: join(folder, "public"), binding: "ASSETS", run_worker_first: ["/media/*"] },
    d1_databases: [{ binding: "DB", database_name: "checkpointltc", database_id: "00000000-0000-4000-8000-000000000001", migrations_dir: join(folder, "migrations") }],
    r2_buckets: [{ binding: "UPLOADS", bucket_name: "checkpointltc-local-tests" }],
    kv_namespaces: [{ binding: "OAUTH_KV", id: "00000000000000000000000000000001" }],
    durable_objects: { bindings: [{ name: "MCP_COORDINATOR", class_name: "McpCoordinator" }] },
    migrations: [{ tag: "mcpV1", new_sqlite_classes: ["McpCoordinator"] }],
    ratelimits: [limit("apiLimiter", "51001", 120), limit("authLimiter", "51002", 20), limit("pollLimiter", "51003", 60), limit("ipLimiter", "51004", 300), limit("gameLimiter", "51005", 60), limit("gameIpLimiter", "51006", 600), limit("bulkLimiter", "51007", 30)],
    vars: {
      environmentName: "local", requireVerification: "false", pluginAssetId: "",
      publicOrigin: origin, mcpEnabled: "true", mcpWritesEnabled: "true",
      latestPluginVersion: "1.2.3", minPluginVersion: "1.0.0",
      REVIEW_PASSWORD: "testpass", TOKEN_KEY: randomBytes(32).toString("base64"),
      discordTags: "{}", moderationThresholds: JSON.stringify(Object.fromEntries(
        ["sexual", "minors", "violence", "gore", "hate", "selfharm", "illegal"].map((category) => [category, 0.5]),
      )),
    },
  };
  let server;
  let logs = "";
  try {
    await cp(join(root,"public"),join(folder,"public"),{recursive:true});
    await cp(join(root,"migrations"),join(folder,"migrations"),{recursive:true});
    await writeFile(configPath, JSON.stringify(config));
    // Bundle once so editing files during the test does not restart
    // the Worker halfway through a WebSocket check.
    const bundle = join(folder,"bundle");
    await run([wrangler,"deploy","--dry-run","--config",configPath,"--outdir",bundle],env,true);
    config.main=join(bundle,"index.js");
    await writeFile(configPath,JSON.stringify(config));
    await run([wrangler, "d1", "migrations", "apply", "checkpointltc", "--local", "--config", configPath, "--persist-to", state], env, true);
    server = spawn(process.execPath, [wrangler, "dev", "--local", "--no-bundle", "--config", configPath,
      "--ip", "127.0.0.1", "--port", String(port), "--inspector-port", String(inspectorPort),
      "--persist-to", state, "--show-interactive-dev-session=false"], { cwd: root, env, windowsHide: true, stdio: ["pipe", "pipe", "pipe"] });
    const capture = (data) => { logs = (logs + data.toString()).slice(-24_000); };
    server.stdout.on("data", capture);
    server.stderr.on("data", capture);
    let ready = false;
    for (let i = 0; i < 120; i++) {
      if (server.exitCode !== null) throw new Error("Local Worker stopped before readiness");
      try { ready = (await fetch(`${origin}/v1/meta`, { signal: AbortSignal.timeout(1000) })).ok; } catch { /* starting */ }
      if (ready) break;
      await delay(500);
    }
    if (!ready) throw new Error("Local Worker did not become ready");
    console.log(`\nRunning ${suite} suite against fresh loopback-only state`);
    await run([join(root, `scripts/${suite}-test.mjs`)], env);
  } catch (error) {
    console.error(logs);
    throw error;
  } finally {
    if (server && server.exitCode === null) {
      const exited = once(server, "exit");
      // Let Wrangler shut down before deleting the temporary database files.
      server.stdin.end();
      const stopped = await Promise.race([exited.then(() => true), delay(5000).then(() => false)]);
      if (!stopped) { server.kill(); await exited; }
    }
    if (!resolve(folder).startsWith(resolve(tmpdir(), "checkpointltc-tests-"))) throw new Error("Unexpected temporary folder");
    await rm(folder, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  }
}
