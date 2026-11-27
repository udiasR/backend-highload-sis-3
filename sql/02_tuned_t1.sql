-- STEP 1 - schema redesign + indexes (no partitioning yet).
-- Migrates the same logical data out of the baseline schema.
SET client_min_messages = warning;
DROP SCHEMA IF EXISTS t1 CASCADE;
CREATE SCHEMA t1;

-- Likes DB: one row per (item,user). The composite PK is both the uniqueness rule
-- (a user can like an item once) and the only index the workload needs.
CREATE TABLE t1.likes (
  item_id    bigint      NOT NULL,
  user_id    bigint      NOT NULL,
  status     boolean     NOT NULL DEFAULT true,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (item_id, user_id)
);
INSERT INTO t1.likes
SELECT item_id, user_id, status, created_at FROM base.likes ORDER BY item_id, user_id;

-- Counts DB: pre-aggregated counters -> GET /counts is one PK lookup instead of two count(*).
-- fillfactor 70 + unindexed counter columns => updates are HOT (no index maintenance).
CREATE TABLE t1.item_counters (
  item_id bigint PRIMARY KEY,
  likes   bigint NOT NULL DEFAULT 0,
  views   bigint NOT NULL DEFAULT 0
) WITH (fillfactor = 70, autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_cost_delay = 0);
INSERT INTO t1.item_counters
SELECT i.item_id, coalesce(l.c, 0), coalesce(v.c, 0)
FROM base.items i
LEFT JOIN (SELECT item_id, count(*) c FROM base.likes WHERE status GROUP BY 1) l USING (item_id)
LEFT JOIN (SELECT item_id, count(*) c FROM base.views GROUP BY 1) v USING (item_id)
ORDER BY i.item_id;

-- 24 h de-duplication window: one row per (item,user,window day).
CREATE TABLE t1.view_dedup (
  item_id    bigint NOT NULL,
  user_id    bigint NOT NULL,
  window_day date   NOT NULL,
  PRIMARY KEY (item_id, user_id, window_day)
);
INSERT INTO t1.view_dedup
SELECT DISTINCT item_id, user_id, current_date
FROM base.views WHERE viewed_at > now() - interval '24 hours';

VACUUM ANALYZE t1.likes;
VACUUM ANALYZE t1.item_counters;
VACUUM ANALYZE t1.view_dedup;
SELECT 'likes' t, count(*) FROM t1.likes
UNION ALL SELECT 'counters', count(*) FROM t1.item_counters
UNION ALL SELECT 'view_dedup', count(*) FROM t1.view_dedup;
