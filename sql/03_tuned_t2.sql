-- STEP 2 - partitioning on top of step 1.
--   likes       : HASH(item_id), 16 partitions  (spreads index/heap, parallel vacuum, shard-ready)
--   view_dedup  : RANGE(window_day), one partition per day (expiry = DROP PARTITION, no mass DELETE)
--   item_counters stays unpartitioned: point lookups only, fits in cache, partitioning would
--   only add planning cost at this size.
SET client_min_messages = warning;
DROP SCHEMA IF EXISTS t2 CASCADE;
CREATE SCHEMA t2;

CREATE TABLE t2.likes (
  item_id    bigint      NOT NULL,
  user_id    bigint      NOT NULL,
  status     boolean     NOT NULL DEFAULT true,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (item_id, user_id)
) PARTITION BY HASH (item_id);
DO $$
BEGIN
  FOR i IN 0..15 LOOP
    EXECUTE format('CREATE TABLE t2.likes_p%s PARTITION OF t2.likes FOR VALUES WITH (MODULUS 16, REMAINDER %s)', i, i);
  END LOOP;
END $$;
INSERT INTO t2.likes SELECT * FROM t1.likes;

CREATE TABLE t2.item_counters (
  item_id bigint PRIMARY KEY,
  likes   bigint NOT NULL DEFAULT 0,
  views   bigint NOT NULL DEFAULT 0
) WITH (fillfactor = 70, autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_cost_delay = 0);
INSERT INTO t2.item_counters SELECT * FROM t1.item_counters ORDER BY item_id;

CREATE TABLE t2.view_dedup (
  item_id    bigint NOT NULL,
  user_id    bigint NOT NULL,
  window_day date   NOT NULL,
  PRIMARY KEY (item_id, user_id, window_day)
) PARTITION BY RANGE (window_day);
DO $$
DECLARE d date;
BEGIN
  FOR d IN SELECT generate_series(current_date - 2, current_date + 3, interval '1 day')::date LOOP
    EXECUTE format('CREATE TABLE t2.view_dedup_%s PARTITION OF t2.view_dedup FOR VALUES FROM (%L) TO (%L)',
                   to_char(d, 'YYYYMMDD'), d, d + 1);
  END LOOP;
END $$;
INSERT INTO t2.view_dedup SELECT * FROM t1.view_dedup;

VACUUM ANALYZE t2.likes;
VACUUM ANALYZE t2.item_counters;
VACUUM ANALYZE t2.view_dedup;
SELECT 'likes' t, count(*) FROM t2.likes
UNION ALL SELECT 'counters', count(*) FROM t2.item_counters
UNION ALL SELECT 'view_dedup', count(*) FROM t2.view_dedup;
