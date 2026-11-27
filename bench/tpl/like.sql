\set i random_zipfian(1, :items, 1.1)
\set u random(1, :users)
WITH ch AS (
  INSERT INTO @S@.likes AS l (item_id, user_id, status) VALUES (:i, :u, true)
  ON CONFLICT (item_id, user_id) DO UPDATE SET status = true, updated_at = now() WHERE l.status = false
  RETURNING 1)
UPDATE @S@.item_counters c SET likes = c.likes + 1
WHERE c.item_id = :i AND EXISTS (SELECT 1 FROM ch);
