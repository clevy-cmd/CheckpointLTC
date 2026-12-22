# Local workspaces (1.3)

Version 1.3 supports local workspaces in the production plugin. Test builds use separate settings and staging. Your existing login, recovery drafts and saved requests stay where they are.

## Using the plugin

On first launch, choose **Log in with Roblox** or **Use locally**. Local mode resumes when Studio reopens and keeps the login option visible. Lists, tasks, completion, priorities, labels, sections, notes, due dates, Studio links, search, trash, undo, JSON/Markdown import and export work on this computer.

Sharing, assignments, comments, activity, reports, support delivery and attachments, account plans, device sessions, AI connections and update notices need an online account. Their controls remain visible. Selecting one offers **Log in with Roblox** or **Continue using locally**. Download Guide shows a public URL without login; opening that URL needs internet.

## Consolidation

When you sign in, the plugin compares your local lists with your account before copying anything. It remembers what it already copied, even if you rename it, so retrying won't make another copy. Exact normalized list names can share a destination; similar names and ambiguous task matches require review. Shared lists are not automatically selected as personal destinations.

Review conflicting fields and deletion/restoration choices individually. Review planned changes before continuing. Progress reaches 100% only after the selected steps and local acknowledgements are confirmed. A changed account, changed reviewed value, another window's edit, failed save or lost response pauses or refreshes review rather than silently overwriting work. If the transfer stops, you can pick up where it left off. Anything over your account limit stays local.

## Storage and recovery

Local work uses Studio plugin settings and account scopes. Saving failures show a warning and preserve rejected drafts in the current window; retry saving or copy a recovery backup before closing that window. Local event history has a 4 MB encoded limit. History compaction and recovery-backup import are not implemented. Per-list JSON import/export is available.

Studio settings do not provide transactions across processes. Concurrent changes are retained for review, but the plugin cannot promise atomic writes across Studio processes. Already-associated local work cannot be claimed by a different Roblox account.
