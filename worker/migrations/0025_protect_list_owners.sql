-- Removing a member must not remove the owner.
DELETE FROM list_removals
WHERE EXISTS (SELECT 1 FROM lists l WHERE l.id = list_removals.list_id AND l.owner_id = list_removals.user_id);

CREATE TRIGGER list_removals_owner_insert BEFORE INSERT ON list_removals
WHEN EXISTS (SELECT 1 FROM lists l WHERE l.id = NEW.list_id AND l.owner_id = NEW.user_id)
BEGIN SELECT RAISE(ABORT, 'access:owner'); END;

CREATE TRIGGER list_removals_owner_update BEFORE UPDATE OF list_id, user_id ON list_removals
WHEN EXISTS (SELECT 1 FROM lists l WHERE l.id = NEW.list_id AND l.owner_id = NEW.user_id)
BEGIN SELECT RAISE(ABORT, 'access:owner'); END;
