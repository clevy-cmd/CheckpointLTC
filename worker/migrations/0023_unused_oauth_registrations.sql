-- Track new app registrations only. Do not add expiry dates to older
-- registrations or permanent clients.
CREATE TABLE mcp_client_registrations (
  client_key TEXT PRIMARY KEY REFERENCES mcp_oauth_state(key) ON DELETE CASCADE,
  registered_at INTEGER NOT NULL,
  last_used_at INTEGER NOT NULL
);
CREATE INDEX mcp_client_registrations_idle ON mcp_client_registrations(last_used_at,client_key);
CREATE INDEX mcp_oauth_grant_client ON mcp_oauth_state(
  (CASE WHEN json_valid(value) THEN json_extract(value,'$.clientId') END),expires_at
) WHERE key GLOB 'grant:*' AND value IS NOT NULL;
