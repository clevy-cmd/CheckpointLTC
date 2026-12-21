-- Count each saved field change, including restore, delete and undo.
-- Changing a value back still counts as another edit. Other fields
-- can still be undone separately.
CREATE TABLE item_field_generations (
  item_id TEXT PRIMARY KEY REFERENCES items(id) ON DELETE CASCADE,
  text INTEGER NOT NULL DEFAULT 0,
  notes INTEGER NOT NULL DEFAULT 0,
  priority INTEGER NOT NULL DEFAULT 0,
  dueAt INTEGER NOT NULL DEFAULT 0,
  label INTEGER NOT NULL DEFAULT 0,
  section INTEGER NOT NULL DEFAULT 0,
  assigneeIds INTEGER NOT NULL DEFAULT 0,
  link INTEGER NOT NULL DEFAULT 0,
  done INTEGER NOT NULL DEFAULT 0,
  position INTEGER NOT NULL DEFAULT 0,
  deleted INTEGER NOT NULL DEFAULT 0
);
INSERT INTO item_field_generations(item_id) SELECT id FROM items;
CREATE TRIGGER item_generations_insert AFTER INSERT ON items BEGIN
  INSERT INTO item_field_generations(item_id) VALUES(NEW.id);
END;
CREATE TRIGGER item_generations_update AFTER UPDATE ON items
WHEN OLD.text IS NOT NEW.text OR OLD.notes IS NOT NEW.notes OR OLD.priority IS NOT NEW.priority
  OR OLD.due_at IS NOT NEW.due_at OR OLD.label IS NOT NEW.label OR OLD.section IS NOT NEW.section
  OR OLD.assignees IS NOT NEW.assignees OR OLD.assignee_id IS NOT NEW.assignee_id OR OLD.link IS NOT NEW.link
  OR OLD.done IS NOT NEW.done OR OLD.position IS NOT NEW.position OR OLD.deleted_at IS NOT NEW.deleted_at
BEGIN
  UPDATE item_field_generations SET
    text = text + (OLD.text IS NOT NEW.text),
    notes = notes + (OLD.notes IS NOT NEW.notes),
    priority = priority + (OLD.priority IS NOT NEW.priority),
    dueAt = dueAt + (OLD.due_at IS NOT NEW.due_at),
    label = label + (OLD.label IS NOT NEW.label),
    section = section + (OLD.section IS NOT NEW.section),
    assigneeIds = assigneeIds + (OLD.assignees IS NOT NEW.assignees OR OLD.assignee_id IS NOT NEW.assignee_id),
    link = link + (OLD.link IS NOT NEW.link),
    done = done + (OLD.done IS NOT NEW.done),
    position = position + (OLD.position IS NOT NEW.position),
    deleted = deleted + (OLD.deleted_at IS NOT NEW.deleted_at)
  WHERE item_id = NEW.id;
END;
CREATE TABLE list_field_generations (
  list_id TEXT PRIMARY KEY REFERENCES lists(id) ON DELETE CASCADE,
  title INTEGER NOT NULL DEFAULT 0,
  autoAssignees INTEGER NOT NULL DEFAULT 0
);
INSERT INTO list_field_generations(list_id) SELECT id FROM lists;
CREATE TRIGGER list_generations_insert AFTER INSERT ON lists BEGIN
  INSERT INTO list_field_generations(list_id) VALUES(NEW.id);
END;
CREATE TRIGGER list_generations_update AFTER UPDATE ON lists
WHEN OLD.title IS NOT NEW.title OR OLD.auto_assignees IS NOT NEW.auto_assignees
BEGIN
  UPDATE list_field_generations SET title = title + (OLD.title IS NOT NEW.title),
    autoAssignees = autoAssignees + (OLD.auto_assignees IS NOT NEW.auto_assignees)
  WHERE list_id = NEW.id;
END;
CREATE TRIGGER activity_undo_generations AFTER INSERT ON activity
WHEN NEW.kind IN ('item.added','item.deleted','item.edited','item.checked','item.unchecked','item.moved','item.split','list.renamed','list.autoassign')
BEGIN
  UPDATE activity SET data = json_set(COALESCE(NEW.data,'{}'), '$._undo',
    CASE WHEN NEW.item_id IS NOT NULL THEN
      (SELECT json_object('text',text,'notes',notes,'priority',priority,'dueAt',dueAt,'label',label,
        'section',section,'assigneeIds',assigneeIds,'link',link,'done',done,'position',position,'deleted',deleted)
       FROM item_field_generations WHERE item_id = NEW.item_id)
    ELSE
      (SELECT json_object('title',title,'autoAssignees',autoAssignees) FROM list_field_generations WHERE list_id = NEW.list_id)
    END)
  WHERE id = NEW.id;
END;
