\set ON_ERROR_STOP 1
SELECT item_id AS ei, user_id AS eu FROM t1.likes WHERE status AND item_id > 500 ORDER BY item_id LIMIT 1 \gset
\set hot 7
\set fu 1999999991
\echo
\echo '##### BASE | GET /items/{id}/counts (hot item 7)'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT (SELECT count(*) FROM base.likes WHERE item_id = :hot AND status) AS likes,
       (SELECT count(*) FROM base.views WHERE item_id = :hot) AS views;
\echo
\echo '##### BASE | PUT /items/{id}/like (new pair) - NOT EXISTS probe'
BEGIN;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
INSERT INTO base.likes (item_id, user_id)
SELECT :hot, :fu WHERE NOT EXISTS (SELECT 1 FROM base.likes WHERE item_id = :hot AND user_id = :fu);
ROLLBACK;
\echo
\echo '##### BASE | DELETE /items/{id}/like (existing pair)'
BEGIN;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
UPDATE base.likes SET status = false WHERE item_id = :ei AND user_id = :eu AND status;
ROLLBACK;
\echo
\echo '##### BASE | POST /items/{id}/views (new viewer)'
BEGIN;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
INSERT INTO base.views (item_id, user_id)
SELECT :hot, :fu
WHERE NOT EXISTS (SELECT 1 FROM base.views WHERE item_id = :hot AND user_id = :fu AND viewed_at > now() - interval '24 hours');
ROLLBACK;
