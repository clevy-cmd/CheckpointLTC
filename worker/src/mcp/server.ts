import OAuthProvider, { AuthorizationError, insufficientScope, type OAuthResourceContext } from "@cloudflare/workers-oauth-provider";
import { McpServer, WebStandardStreamableHTTPServerTransport } from "@modelcontextprotocol/server";
import type { Env } from "../env";
import { ApiError, errorResponse, json, readBody } from "../http";
import { enforceRateLimit } from "../auth";
import { hashKey, newId, randomToken } from "../crypto";
import { escapeHtml } from "../pages";
import { availableScopes, connectionCaller, keyCaller } from "./auth";
import { invoke } from "./service";
import { tools } from "./tools";
import { manage } from "./manage";
import { oauthStore } from "./OAuthStore";
import { isKnownScope, mcpScopes, missingScopes, normalizeScopes, permits, scopeLabels, type McpScope } from "./permissions";

function html(content: string, cookie?: string) {
  return new Response(`<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><meta name="theme-color" content="#060c18"><title>Connect your AI | CheckpointLTC</title><link rel="stylesheet" href="/site/site.css"><link rel="stylesheet" href="/site/ai.css"><body class="ai-page"><div class="grid" aria-hidden="true"></div><header class="top"><a class="brand" href="/"><img src="/site/icon.png" alt="" width="28" height="28"><span>CheckpointLTC</span></a><nav><a href="/guide">Guide</a></nav></header><main>${content}<footer><a href="/privacy">Privacy</a><a href="/terms">Terms</a><span>Your access. Your control.</span></footer></main></body></html>`, {
    headers: {
      "content-type": "text/html; charset=utf-8", "cache-control": "no-store", "x-content-type-options": "nosniff",
      "content-security-policy": "default-src 'none'; style-src 'self'; font-src 'self'; img-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'",
      "referrer-policy": "no-referrer", "x-frame-options": "DENY", ...(cookie ? { "set-cookie": cookie } : {}),
      "strict-transport-security": "max-age=63072000; includeSubDomains",
      "permissions-policy": "geolocation=(), camera=(), microphone=()",
      "cross-origin-opener-policy": "same-origin",
    },
  });
}

async function authorize(request: Request, env: Env) {
  const url = new URL(request.url);
  if (url.pathname === "/ai/authorize") {
    if (!env.OAUTH_PROVIDER) throw new ApiError("unavailable", "AI sign in is unavailable.");
    const parsed = await env.OAUTH_PROVIDER.parseAuthRequest(request);
    if (parsed.scope.some((scope) => !isKnownScope(scope)) || !normalizeScopes(parsed.scope).includes("read")) {
      throw new ApiError("bad_request", "Request read access and only supported permissions.");
    }
    const code = newId();
    const secret = randomToken();
    const cookieName = `checkpointMcp${code}`;
    await env.DB.prepare("INSERT INTO mcp_authorizations VALUES (?, ?, ?, ?, NULL, NULL, ?, ?)")
      .bind(code, await hashKey(secret), JSON.stringify(parsed), parsed.clientId.slice(0, 200), Date.now(), Date.now() + 600_000).run();
    return html(`<h2>Connect your AI</h2><p class="ai-lead">Approve this connection in the Studio plugin.</p><ol class="ai-steps"><li>Open <b>CheckpointLTC</b> in Studio.</li><li>Go to <b>Settings &rarr; AI connections &rarr; Approve AI sign in</b>.</li><li>Enter this code and review the requested access.</li></ol><div class="ai-code"><span>SIGN IN CODE</span><strong>${escapeHtml(code)}</strong><small>Select the code to copy it into Studio.</small></div><div class="ai-access"><h3>Requested access</h3><ul>${normalizeScopes(parsed.scope).map((scope) => `<li>${escapeHtml(scopeLabels[scope])}</li>`).join("")}</ul><p>You choose which of these to allow in Studio. Connections stay active until you revoke them. Enabled permissions authorize the matching actions. Your AI app handles any action confirmation in chat.</p></div><a class="ai-continue" href="/ai/finish?code=${code}">Continue after approving in Studio <span aria-hidden="true">&rarr;</span></a><p class="ai-hint">Only approve a connection you started. Check the client and permissions in Studio first.</p>`, `${cookieName}=${secret}; Secure; HttpOnly; SameSite=Lax; Path=/ai; Max-Age=600`);
  }
  const code = url.searchParams.get("code") || "";
  if (!/^[a-z0-9]{6,32}$/.test(code)) throw new ApiError("bad_request", "This request is invalid.");
  const secret = (request.headers.get("cookie") || "").split(";").map((part) => part.trim()).find((part) => part.startsWith(`checkpointMcp${code}=`))?.split("=")[1] || "";
  const row = await env.DB.prepare("SELECT redirect_to, connection_id FROM mcp_authorizations WHERE id = ? AND browser_hash = ? AND expires_at > ?")
    .bind(code, await hashKey(secret), Date.now()).first<{ redirect_to: string | null; connection_id: string | null }>();
  if (!row) throw new ApiError("not_found", "This sign in request is unavailable.");
  if (!row.redirect_to) return html(`<h2>Finish approval in Studio</h2><p class="ai-lead">Your connection is still waiting for approval.</p><ol class="ai-steps"><li>Return to the CheckpointLTC plugin.</li><li>Review the client, list access and permissions.</li><li>Choose Allow connection, then continue here.</li></ol><a class="ai-continue" href="/ai/finish?code=${code}">Check approval <span aria-hidden="true">&rarr;</span></a>`);
  const claim = await env.DB.prepare("DELETE FROM mcp_authorizations WHERE id = ? AND browser_hash = ? RETURNING id").bind(code, await hashKey(secret)).first();
  if (!claim) throw new ApiError("not_found", "This request was already used.");
  return new Response(null, { status: 302, headers: { location: row.redirect_to, "cache-control": "no-store", "referrer-policy": "no-referrer", "set-cookie": `checkpointMcp${code}=; Secure; HttpOnly; SameSite=Lax; Path=/ai; Max-Age=0` } });
}

async function api(request: Request, env: Env, ctx: OAuthResourceContext<{ connectionId: string }>) {
  const caller = await connectionCaller(env, ctx.props.connectionId);
  const oauth = !request.headers.get("authorization")?.startsWith("Bearer ltcm_") && Boolean(ctx.auth?.scope);
  let available: string[] = JSON.parse(caller.connection.scopes);
  if (oauth) {
    const tokenScopes = normalizeScopes(ctx.auth.scope);
    caller.connection.scopes = JSON.stringify((JSON.parse(caller.connection.scopes) as string[]).filter((scope) => tokenScopes.includes(scope as McpScope)));
    available = availableScopes(caller.connection).filter((scope) => tokenScopes.includes(scope as McpScope));
  }
  const granted = JSON.parse(caller.connection.scopes) as string[];
  const envelope = await readBody(request, 8 * 1024 * 1024);
  if (typeof envelope.method !== "string") return json({ error: "Invalid MCP request." }, 400);
  const params = envelope.params as { name?: string; arguments?: unknown } | undefined;
  const argumentBytes = new TextEncoder().encode(JSON.stringify(params?.arguments || {})).byteLength;
  const max = params?.name === "importList" ? 8 * 1024 * 1024 : params?.name === "uploadPart" ? 410 * 1024 : 8 * 1024;
  if (argumentBytes > max) throw new ApiError("too_large", "Tool arguments are too large.");
  if (oauth && envelope.method === "tools/call" && typeof params?.name === "string" && tools.some((tool) => tool.name === params.name) && !permits(params.name, available)) {
    const needed = missingScopes(params.name, available);
    return insufficientScope(ctx.auth, [...granted, ...needed], `This action needs the ${needed.map((scope) => scopeLabels[scope]).join(" and ")} permission.`);
  }
  const server = new McpServer({ name: "checkpointLtc", version: "1.0.0" }, { instructions: "Enabled connection permissions authorize their matching actions within the allowed lists and user roles. Handle any action confirmation with the user in this chat. Do not send the user to Studio to approve individual actions. Studio is used for initial connection permissions, pairing and native Studio interactions. Supply a unique requestId for writes and reuse it only for an identical retry." });
  for (const tool of tools) {
    if (!permits(tool.name, available)) continue;
    server.registerTool(tool.name, {
      description: tool.description, inputSchema: tool.schema,
      annotations: { readOnlyHint: !tool.write && !tool.studio, destructiveHint: tool.destructive, openWorldHint: tool.name === "submitSupport", idempotentHint: false },
    }, async (args) => {
      const off = missingScopes(tool.name, granted, args as Record<string, unknown>);
      if (off.length) {
        const error = { code: "permissionOff", message: `The ${off.map((scope) => scopeLabels[scope]).join(" and ")} permission is turned off for this connection. Ask the user to turn it on in the CheckpointLTC plugin, under AI connections, then try again.`, missingScopes: off };
        return { isError: true, content: [{ type: "text" as const, text: JSON.stringify({ error }) }] };
      }
      try {
        const data = await invoke(env, caller, tool.name, args);
        const result = data && typeof data === "object" ? data as Record<string, unknown> : { result: data };
        return { content: [{ type: "text" as const, text: JSON.stringify(result) }], structuredContent: result };
      } catch (error) {
        const result = error instanceof ApiError ? { code: error.code, message: error.message, ...error.extra } : { code: "internal", message: "This action could not be completed. Check its status before retrying." };
        return { isError: true, content: [{ type: "text" as const, text: JSON.stringify({ error: result }) }] };
      }
    });
  }
  const transport = new WebStandardStreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true, maxRequestBodySize: 8 * 1024 * 1024 });
  await server.connect(transport);
  return transport.handleRequest(request, { parsedBody: envelope });
}

export async function mcpFetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response | null> {
  const url = new URL(request.url);
  const relevant = url.pathname === "/mcp" || url.pathname.startsWith("/v1/mcp/") || url.pathname.startsWith("/.well-known/") || url.pathname.startsWith("/ai/");
  if (!relevant) return null;
  if (env.mcpEnabled !== "true" || !env.OAUTH_KV || !env.MCP_COORDINATOR) throw new ApiError("not_found", "Unknown endpoint.");
  if (url.origin !== env.publicOrigin) throw new ApiError("not_found", "Unknown endpoint.");
  const origin = request.headers.get("origin");
  if (origin && origin !== env.publicOrigin) throw new ApiError("forbidden", "This origin is not allowed.");
  await enforceRateLimit(env.ipLimiter, request.headers.get("cf-connecting-ip") || "unknown");
  env = { ...env, OAUTH_KV: oauthStore(env,{dynamicRegistration:url.pathname==="/ai/register" && request.method==="POST"}) };
  const provider = new OAuthProvider<Env>({
    apiRoute: "/mcp", authorizeEndpoint: "/ai/authorize", tokenEndpoint: "/ai/token",
    clientRegistrationEndpoint: "/ai/register", clientIdMetadataDocumentEnabled: true,
    scopesSupported: [...mcpScopes, "offline_access"], requiredScopes: [...mcpScopes],
    resourceMetadata: { resource: `${env.publicOrigin}/mcp`, authorization_servers: [env.publicOrigin] },
    accessTokenTTL: 900, refreshTokenTTL: undefined, clientRegistrationTTL: undefined,
    apiHandler: { fetch: (req, bindings, execution) => api(req, bindings, execution as OAuthResourceContext<{ connectionId: string }>) },
    resolveExternalToken: async ({ token, env: bindings }) => {
      const caller = await keyCaller(bindings, token);
      return caller ? { props: { connectionId: caller.connection.id }, audience: `${bindings.publicOrigin}/mcp` } : null;
    },
    tokenExchangeCallback: async ({ env: bindings, props }) => {
      const caller = await connectionCaller(bindings, props.connectionId);
      if (!caller.connection.expires_at) return { accessTokenTTL: 900 };
      const seconds = Math.floor((caller.connection.expires_at - Date.now()) / 1000);
      if (seconds < 60) throw new AuthorizationError("access_denied", { description: "This connection expired." });
      return { accessTokenTTL: Math.min(900, seconds), refreshTokenTTL: seconds };
    },
    defaultHandler: { fetch: async (req, bindings) => {
      if (new URL(req.url).pathname.startsWith("/v1/mcp/")) return manage(req, bindings);
      if (["/ai/authorize", "/ai/finish"].includes(new URL(req.url).pathname) && req.method === "GET") return authorize(req, bindings);
      throw new ApiError("not_found", "Unknown endpoint.");
    } },
  });
  try {
    if (!url.pathname.startsWith("/v1/mcp/") && url.pathname !== "/mcp") await enforceRateLimit(env.authLimiter, request.headers.get("cf-connecting-ip") || "unknown");
    const response = await provider.fetch(request, env, ctx);
    const headers = new Headers(response.headers);
    headers.set("cache-control", "no-store");
    headers.set("x-content-type-options", "nosniff");
    headers.set("strict-transport-security", "max-age=63072000; includeSubDomains");
    headers.set("x-frame-options", "DENY");
    headers.set("referrer-policy", "no-referrer");
    headers.set("permissions-policy", "geolocation=(), camera=(), microphone=()");
    headers.set("cross-origin-opener-policy", "same-origin");
    return new Response(response.body, { status: response.status, headers, ...(response.webSocket ? { webSocket: response.webSocket } : {}) });
  } catch (error) {
    if (["/ai/authorize", "/ai/finish"].includes(url.pathname)) {
      const page = html(`<h2>Connection not completed</h2><p class="ai-lead">${escapeHtml(error instanceof ApiError ? error.message : "This sign in request is no longer available.")}</p><p>Start a new connection from your AI app, then use its new code in Studio.</p><a class="ai-continue" href="/guide">Open the plugin guide</a>`);
      return new Response(page.body, { status: error instanceof ApiError ? error.status : 400, headers: page.headers });
    }
    if (error instanceof ApiError) return errorResponse(error);
    if (error instanceof AuthorizationError) return json({ error: "invalid_request", message: "This authorization request is invalid." }, 400);
    return json({ error: "internal", message: "AI connections are temporarily unavailable." }, 503);
  }
}
