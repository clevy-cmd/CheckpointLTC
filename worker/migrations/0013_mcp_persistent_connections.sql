UPDATE mcp_connections SET expires_at = 0 WHERE revoked_at IS NULL AND expires_at > unixepoch() * 1000;
