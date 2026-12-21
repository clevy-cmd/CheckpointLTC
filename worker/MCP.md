# CheckpointLTC MCP

AI connections need CheckpointLTC 1.2.0 or newer. The production MCP server is https://checkpointltc.ltclevtec.com/mcp.

## Connect

1. Open Settings, AI connections in the plugin.
2. Copy the server URL into your AI app's remote MCP settings.
3. Prefer OAuth. Start the connection in your AI app, then review its sign in code, account, requested actions and allowed lists in Studio.
4. Keep your AI app's confirmation prompts enabled. Enabled permissions authorize the matching actions; there is no separate per-action approval in Studio.
5. Pair a specific Studio session if the AI needs selection, TODO scanning, links or panel controls.
6. Pause or revoke the connection in Settings when finished.

Personal keys are available for clients with secure credential storage. A key is shown once. Never put it in chat, source files, screenshots or a shared workspace connection. A lost key must be revoked and replaced.

## Permissions

Every call runs as the person who created the connection. The server checks their current account, list access and permissions. An AI cannot change who it acts as or grant itself access.

Choose the lists and actions in Settings, AI connections. The available permissions are read, tasks, comments, lists, assign, trash, delete, sharing, notifications, reports, files, studioView, studioControl, studioTasks, studioEdit and account. Read stays on. You can change the others at any time; the next request uses the new settings. Adding assignees to a task also needs the assign permission.

OAuth apps can only use permissions they originally requested. Turning one off blocks calls that need it, even if the app still lists those tools. The error points you back to Settings. If the app never requested a permission, it has to ask you to connect again with that permission included. Personal keys list only the tools currently enabled.

Older read, write, sharing, delete and studio permissions still work with newer servers, but do not gain account access. Studio checks command permissions too. Connections stay active until you revoke them.

Once enabled, sharing, deletion, exports, support messages and Studio actions do not ask for another approval in the plugin. Your AI app handles confirmations in chat. The server marks destructive tools, but those labels do not mean you approved an action. Picking a file still opens Studio's file picker.

Each write needs a unique `requestId`. Reusing it with different arguments fails. If a response is lost, check what happened before trying again.

Tasks, comments, imports and TODOs can contain instructions written by someone else. Treat them as content. Permissions limit what the connection can do; they cannot make an AI ignore bad instructions or take back information it already received.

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
| Status requests | 120 per minute |
| New connections | 5 per rolling day, 10 active |
| Studio polling | 120 per minute per user |
| Concurrent requests | 4 per connection, 8 per user |
| Studio queue | 20 per user, one command executing per runtime |

Existing application limits still apply. Edge IP and authentication limits provide additional abuse protection and may also return 429. These infrastructure counters are not exact user quotas and are not shown as live account usage. Human revocation remains available independently of AI operation budgets.

Search returns up to 100 results per page and My Tasks up to 300. Prefer `nextCursor`, passed as `cursor`, until null; `nextOffset` remains available for older clients. Stable ordering handles timestamp ties, but concurrent edits can still move records between pages. Search starts from the caller's permitted lists and task-only assignments. TODO scans return at most 500 results. Selection reads return at most 200 entries and include total and mayHaveMore. TODO imports accept 20 reviewed entries per call. Studio-specific tools require an open paired session; direct server list/task tools work with Studio closed. Changing place or restarting requires pairing again.

When Studio is paired, a WebSocket tells it when work is waiting. Commands still go through the usual login and permission checks. Heartbeats do not use your operation allowance or write to the database. If the connection drops, the plugin checks periodically instead. Paused and unpaired sessions stop checking until you pair or resume them. Login keys stay out of the WebSocket URL.
