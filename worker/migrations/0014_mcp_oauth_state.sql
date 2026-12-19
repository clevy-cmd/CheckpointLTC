CREATE TABLE mcp_oauth_state (
  key TEXT PRIMARY KEY,
  value TEXT,
  metadata TEXT,
  expires_at INTEGER
);
CREATE INDEX mcp_oauth_state_expiry ON mcp_oauth_state(expires_at);
