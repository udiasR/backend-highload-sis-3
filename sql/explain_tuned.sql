-- usage: psql -v s=t1 -f explain_tuned.sql   (or s=t2)
\set ON_ERROR_STOP 1
SELECT item_id AS ei, user_id AS eu FROM t1.likes WHERE status AND item_id > 500 ORDER BY item_id LIMIT 1 \gset
\set hot 7
\set fu 1999999991
\echo
\echo '##### ' :s ' | GET /items/{id}/counts (hot item 7)'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT likes, views FROM :s.item_counters WHERE item_id = :hot;
\echo
\echo '##### ' :s ' | PUT /items/{id}/like (new pair) - upsert + counter bump'
BEGIN;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH ch AS (
  INSERT INTO :s.likes AS l (item_id, user_id, status) VALUES (:hot, :fu, true)
  ON CONFLICT (item_id, user_id) DO UPDATE SET status = true, updated_at = now() WHERE l.status = false
  RETURNING 1)
UPDATE :s.item_counters c SET likes = c.likes + 1 WHERE c.item_id = :hot AND EXISTS (SELECT 1 FROM ch);
ROLLBACK;
\echo
\echo '##### ' :s ' | DELETE /items/{id}/like (existing pair)'
BEGIN;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH ch AS (
  UPDATE :s.likes SET status = false, updated_at = now()
  WHERE item_id = :ei AND user_id = :eu AND status RETURNING 1)
UPDATE :s.item_counters c SET likes = c.likes - 1 WHERE c.item_id = :ei AND EXISTS (SELECT 1 FROM ch);
ROLLBACK;
\echo
\echo '##### ' :s ' | POST /items/{id}/views (new viewer)'
BEGIN;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH ch AS (
  INSERT INTO :s.view_dedup (item_id, user_id, window_day) VALUES (:hot, :fu, current_date)
  ON CONFLICT DO NOTHING RETURNING 1)
UPDATE :s.item_counters c SET views = c.views + 1 WHERE c.item_id = :hot AND EXISTS (SELECT 1 FROM ch);
ROLLBACK;
