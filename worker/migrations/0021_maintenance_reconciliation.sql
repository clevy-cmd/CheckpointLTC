ALTER TABLE uploads ADD COLUMN cleaned_at INTEGER;
CREATE TABLE maintenance_state (
  name TEXT PRIMARY KEY,
  cursor TEXT
);
CREATE INDEX uploads_terminal_cleanup ON uploads(status, cleanup_after, created_at) WHERE keep = 0 AND reserved = 0;
