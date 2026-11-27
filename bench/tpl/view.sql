\set i random_zipfian(1, :items, 1.1)
\set u random(1, :users)
WITH ch AS (
  INSERT INTO @S@.view_dedup (item_id, user_id, window_day) VALUES (:i, :u, current_date)
  ON CONFLICT DO NOTHING
  RETURNING 1)
UPDATE @S@.item_counters c SET views = c.views + 1
WHERE c.item_id = :i AND EXISTS (SELECT 1 FROM ch);
