CREATE TABLE mcp_connections (
  id TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
  key_hash TEXT UNIQUE,
  label TEXT NOT NULL,
  scopes TEXT NOT NULL,
  list_ids TEXT,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  last_seen_at INTEGER NOT NULL,
  revoked_at INTEGER,
  paused INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX mcp_connections_user ON mcp_connections(user_id);
CREATE TABLE mcp_approvals (
  id TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
  connection_id TEXT NOT NULL REFERENCES mcp_connections(id) ON DELETE CASCADE,
  tool TEXT NOT NULL,
  arguments TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  UNIQUE(connection_id, fingerprint)
);
CREATE TABLE mcp_audit (
  id TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
  connection_id TEXT,
  tool TEXT NOT NULL,
  result TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX mcp_audit_user ON mcp_audit(user_id, created_at);
CREATE TABLE mcp_runtimes (
  id TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
  session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  place_id INTEGER NOT NULL,
  label TEXT NOT NULL,
  version TEXT NOT NULL,
  last_seen_at INTEGER NOT NULL,
  paused INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE mcp_pairings (
  connection_id TEXT NOT NULL REFERENCES mcp_connections(id) ON DELETE CASCADE,
  runtime_id TEXT NOT NULL REFERENCES mcp_runtimes(id) ON DELETE CASCADE,
  PRIMARY KEY(connection_id, runtime_id)
);
CREATE TABLE mcp_commands (
  id TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
  connection_id TEXT NOT NULL REFERENCES mcp_connections(id) ON DELETE CASCADE,
  runtime_id TEXT NOT NULL REFERENCES mcp_runtimes(id) ON DELETE CASCADE,
  place_id INTEGER NOT NULL,
  tool TEXT NOT NULL,
  arguments TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'queued',
  result TEXT,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  receipt TEXT NOT NULL,
  UNIQUE(connection_id, receipt)
);
CREATE INDEX mcp_commands_runtime ON mcp_commands(runtime_id, status);
CREATE TABLE mcp_authorizations (
  id TEXT PRIMARY KEY,
  browser_hash TEXT NOT NULL,
  auth_request TEXT NOT NULL,
  client_label TEXT NOT NULL,
  connection_id TEXT REFERENCES mcp_connections(id) ON DELETE CASCADE,
  redirect_to TEXT,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE TABLE mcp_receipts (
  connection_id TEXT NOT NULL REFERENCES mcp_connections(id) ON DELETE CASCADE,
  receipt TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  status TEXT NOT NULL,
  result TEXT,
  created_at INTEGER NOT NULL,
  PRIMARY KEY(connection_id, receipt)
);
CREATE TABLE mcp_deliveries (
  id TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
  connection_id TEXT NOT NULL REFERENCES mcp_connections(id) ON DELETE CASCADE,
  secret TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
