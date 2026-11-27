WITH ch AS (
  INSERT INTO t2.likes AS l (item_id, user_id, status) VALUES (:ri, :ru, true)
  ON CONFLICT (item_id, user_id) DO UPDATE SET status = true, updated_at = now() WHERE l.status = false
  RETURNING 1)
UPDATE t2.item_counters c SET likes = c.likes + 1
WHERE c.item_id = :ri AND EXISTS (SELECT 1 FROM ch);
