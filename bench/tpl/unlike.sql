\set i random_zipfian(1, :items, 1.1)
\set u random(1, :users)
WITH ch AS (
  UPDATE @S@.likes SET status = false, updated_at = now()
  WHERE item_id = :i AND user_id = :u AND status
  RETURNING 1)
UPDATE @S@.item_counters c SET likes = c.likes - 1
WHERE c.item_id = :i AND EXISTS (SELECT 1 FROM ch);
