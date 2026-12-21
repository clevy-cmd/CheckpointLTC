-- Keep the saved ID after deletion so retrying cannot bring back
-- something the user removed.
CREATE TABLE business_operations (
  user_id INTEGER NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
  operation_key TEXT NOT NULL,
  kind TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  resource_id TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (user_id, operation_key)
);
