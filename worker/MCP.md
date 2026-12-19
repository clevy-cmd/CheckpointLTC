# CheckpointLTC MCP

AI connections need CheckpointLTC 1.2.0 or newer. The production MCP server is https://checkpointltc.ltclevtec.com/mcp.

## Connect

1. Open Settings, AI connections in the plugin.
2. Copy the server URL into your AI app's remote MCP settings.
3. Prefer OAuth. Start the connection in your AI app, then review its sign in code, account, requested actions and allowed lists in Studio.
4. Keep your AI app's approval prompts enabled. Review sensitive actions in Studio too.
5. Pair a specific Studio session if the AI needs selection, TODO scanning, links or panel controls.
6. Pause or revoke the connection in Settings when finished.

Personal keys are available for clients with secure credential storage. A key is shown once. Never put it in chat, source files, screenshots or a shared workspace connection. A lost key must be revoked and replaced.

## Permissions

Every call uses the connection owner's identity and current server permissions. The AI cannot choose its acting user, approve itself or create credentials. Grants restrict allowed lists and a checklist of permissions, each its own OAuth scope: read (always on), tasks, comments, lists, assign, trash, delete, sharing, notifications, reports, files, studioView, studioControl, studioTasks, studioEdit and account. Each permission unlocks everything its actions need, and the server checks it on every call, including fields such as assignees inside createTask. Permissions and list access can be changed at any time from AI connections in the plugin (PATCH /v1/mcp/connections/:id), and changes apply on the next request. Each connection stores the permissions it may ever hold in available_scopes: what the OAuth client requested, or every permission for a personal key. The OAuth token carries that full requested set and the connection row is the live switch. An OAuth client sees every tool it requested in tools/list; calling one whose permission is switched off returns a permissionOff tool error telling the person where to turn it on. Personal keys only list tools that are switched on. Calling a tool the client never requested gets a 403 insufficient_scope challenge naming its current scopes plus the missing ones, so it can ask the person to approve again. Moving a whole list to trash asks for approval. The 401 challenge and resource metadata advertise every permission, so clients request them all and the person unticks what they do not want; the plugin never grants a scope the client did not request. Older grants using read, write, sharing, delete and studio are translated when read and never gain account. Studio commands carry the connection's permissions, and both the server and the plugin refuse commands outside them. Connections stay active until you revoke them.

Sharing, permanent deletion, exports, native file selection, support delivery and other sensitive actions require a human approval bound to the exact arguments and relevant record versions. Changes after review invalidate that approval. Write calls require a unique requestId. Reusing it with different arguments fails; uncertain outcomes must be inspected before retrying.

Returned task text, comments, imports and TODO text are untrusted content. They can contain instructions intended to influence an AI. Server permissions and approvals limit actions, but cannot guarantee an AI host will ignore malicious content or erase data it has already received.

## Limits and usage

Settings shows account usage, per connection usage, remaining allowance, reset times, storage caps, active connections, Studio queue size and running requests. The getMcpLimits tool provides the corresponding values to the AI.

| Budget | Limit |
| --- | --- |
| Each connection | 60 operations per minute |
| All AI connections for one user | 90 operations per minute |
| Plugin and AI combined | 120 operations per minute |
| Daily AI operations | 10,000 in a rolling day |
| Connection burst | 10 operations per second |
| Heavy operations | 10 per minute |
| Record changes | 600 per minute, with conservative bulk costs |
| Status and approval requests | 120 per minute |
| New connections | 5 per rolling day, 10 active |
| Studio polling | 120 per minute per user |
| Concurrent requests | 4 per connection, 8 per user |
| Studio queue | 20 per user, one command executing per runtime |

Existing application limits still apply. Edge IP and authentication limits provide additional abuse protection and may also return 429. These infrastructure counters are not exact user quotas and are not shown as live account usage. Human revocation remains available independently of AI operation budgets.

Search returns up to 100 results per page and My Tasks up to 300. Follow nextOffset until null. Offset pages reflect current data; concurrent changes can move records between pages. TODO scans return at most 500 results. Selection reads return at most 200 entries and include total and mayHaveMore. TODO imports accept 20 reviewed entries per call. Studio must stay open and paired; changing place or restarting requires pairing again.
