CREATE TABLE list_removals (
  list_id TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
  user_id INTEGER NOT NULL,
  removed_by INTEGER NOT NULL,
  removed_at INTEGER NOT NULL,
  PRIMARY KEY (list_id, user_id)
);
CREATE INDEX list_removals_user ON list_removals(user_id, list_id);

CREATE TRIGGER visits_removal BEFORE INSERT ON visits
WHEN EXISTS (SELECT 1 FROM list_removals WHERE list_id = NEW.list_id AND user_id = NEW.user_id)
BEGIN SELECT RAISE(ABORT, 'access:removed'); END;
CREATE TRIGGER assignments_removal BEFORE INSERT ON assignments
WHEN EXISTS (SELECT 1 FROM list_removals WHERE list_id = NEW.list_id AND user_id = NEW.user_id)
BEGIN SELECT RAISE(ABORT, 'access:removed'); END;
CREATE TRIGGER item_assignees_removal BEFORE INSERT ON item_assignees
WHEN EXISTS (SELECT 1 FROM list_removals WHERE list_id = NEW.list_id AND user_id = NEW.user_id)
BEGIN SELECT RAISE(ABORT, 'access:removed'); END;

-- Check limits when adding work. Accounts already over a limit can still
-- edit, delete, or retry an operation that already finished.
CREATE TRIGGER lists_capacity_insert BEFORE INSERT ON lists
WHEN NEW.deleted_at IS NULL AND NOT EXISTS (SELECT 1 FROM lists WHERE id = NEW.id)
BEGIN
  SELECT CASE WHEN (SELECT COUNT(*) FROM lists WHERE owner_id = NEW.owner_id AND deleted_at IS NULL) >= 50
    THEN RAISE(ABORT, 'capacity:lists') END;
END;
CREATE TRIGGER lists_capacity_restore BEFORE UPDATE OF deleted_at ON lists
WHEN OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL
BEGIN
  SELECT CASE WHEN (SELECT COUNT(*) FROM lists WHERE owner_id = NEW.owner_id AND deleted_at IS NULL) >= 50
    THEN RAISE(ABORT, 'capacity:lists') END;
END;
CREATE TRIGGER items_capacity_insert BEFORE INSERT ON items
WHEN NEW.deleted_at IS NULL AND NOT EXISTS (SELECT 1 FROM items WHERE id = NEW.id)
BEGIN
  SELECT CASE WHEN (SELECT item_count FROM lists WHERE id = NEW.list_id) >= 500
    THEN RAISE(ABORT, 'capacity:tasks') END;
END;
CREATE TRIGGER items_capacity_restore BEFORE UPDATE OF deleted_at ON items
WHEN OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL
BEGIN
  SELECT CASE WHEN (SELECT item_count FROM lists WHERE id = NEW.list_id) >= 500
    THEN RAISE(ABORT, 'capacity:tasks') END;
END;
CREATE TRIGGER members_capacity BEFORE INSERT ON members
WHEN NOT EXISTS (SELECT 1 FROM members WHERE list_id = NEW.list_id AND user_id = NEW.user_id)
BEGIN
  SELECT CASE WHEN (SELECT COUNT(*) FROM members WHERE list_id = NEW.list_id) >= 50
    THEN RAISE(ABORT, 'capacity:members') END;
END;
CREATE TRIGGER assignments_capacity BEFORE INSERT ON assignments
WHEN NOT EXISTS (SELECT 1 FROM assignments WHERE list_id = NEW.list_id AND user_id = NEW.user_id)
BEGIN
  SELECT CASE WHEN (SELECT COUNT(*) FROM assignments WHERE list_id = NEW.list_id) >= 50
    THEN RAISE(ABORT, 'capacity:assignments') END;
END;
CREATE TRIGGER comments_capacity BEFORE INSERT ON comments
WHEN NOT EXISTS (SELECT 1 FROM comments WHERE id = NEW.id)
BEGIN
  SELECT CASE WHEN (SELECT COUNT(*) FROM comments WHERE item_id = NEW.item_id) >= 200
    THEN RAISE(ABORT, 'capacity:comments') END;
END;
CREATE TRIGGER game_keys_capacity BEFORE INSERT ON game_keys
WHEN NEW.revoked_at IS NULL AND NOT EXISTS (SELECT 1 FROM game_keys WHERE id = NEW.id)
BEGIN
  SELECT CASE WHEN (SELECT COUNT(*) FROM game_keys WHERE list_id = NEW.list_id AND revoked_at IS NULL) >= 5
    THEN RAISE(ABORT, 'capacity:game_keys') END;
END;
CREATE TRIGGER game_reports_capacity BEFORE INSERT ON game_reports
WHEN NOT EXISTS (SELECT 1 FROM game_reports WHERE id = NEW.id)
BEGIN
  SELECT CASE WHEN EXISTS (SELECT 1 FROM game_reports WHERE game_key_id = NEW.game_key_id AND player_id = NEW.player_id AND created_at > NEW.created_at - 3600000)
    THEN RAISE(ABORT, 'capacity:player_reports') END;
  SELECT CASE WHEN (SELECT COUNT(*) FROM game_reports WHERE game_key_id = NEW.game_key_id AND created_at > NEW.created_at - 3600000) >= 120
    THEN RAISE(ABORT, 'capacity:hourly_reports') END;
  SELECT CASE WHEN NEW.status = 'new' AND (SELECT COUNT(*) FROM game_reports WHERE list_id = NEW.list_id AND status = 'new') >= 300
    THEN RAISE(ABORT, 'capacity:waiting_reports') END;
END;

-- Fail the whole batch if the claim fails, including counters,
-- notifications and activity.
CREATE TABLE mutation_guards (
  id TEXT PRIMARY KEY,
  ok INTEGER NOT NULL CONSTRAINT mutation_allowed CHECK (ok = 1)
);
