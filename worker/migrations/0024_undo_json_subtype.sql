-- Newer SQLite returns text from these subqueries. Mark it as JSON
-- so _undo stays an object.
DROP TRIGGER activity_undo_generations;
CREATE TRIGGER activity_undo_generations AFTER INSERT ON activity
WHEN NEW.kind IN ('item.added','item.deleted','item.edited','item.checked','item.unchecked','item.moved','item.split','list.renamed','list.autoassign')
BEGIN
  UPDATE activity SET data = json_set(COALESCE(NEW.data,'{}'), '$._undo',
    json(CASE WHEN NEW.item_id IS NOT NULL THEN
      (SELECT json_object('text',text,'notes',notes,'priority',priority,'dueAt',dueAt,'label',label,
        'section',section,'assigneeIds',assigneeIds,'link',link,'done',done,'position',position,'deleted',deleted)
       FROM item_field_generations WHERE item_id = NEW.item_id)
    ELSE
      (SELECT json_object('title',title,'autoAssignees',autoAssignees) FROM list_field_generations WHERE list_id = NEW.list_id)
    END))
  WHERE id = NEW.id;
END;

-- Keep the edit counters when fixing snapshots saved as strings.
-- Leave older events without counters alone.
UPDATE activity SET data = json_set(data, '$._undo', json(json_extract(data, '$._undo')))
WHERE CASE WHEN json_valid(data) THEN
  CASE WHEN json_type(data, '$._undo') = 'text' AND json_valid(json_extract(data, '$._undo'))
    THEN json_type(json_extract(data, '$._undo')) = 'object'
    ELSE 0 END
  ELSE 0 END;
