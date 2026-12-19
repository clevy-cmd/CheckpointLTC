ALTER TABLE mcp_connections ADD COLUMN available_scopes TEXT;
UPDATE mcp_connections SET available_scopes = scopes WHERE available_scopes IS NULL;
