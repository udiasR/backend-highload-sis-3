-- Expiring one day of de-dup rows (~800k): DELETE on a plain table vs DROP PARTITION.
\timing on
\echo '=== t1 (unpartitioned): load 800k rows for window day = today-2'
INSERT INTO t1.view_dedup SELECT g, g, current_date - 2 FROM generate_series(1000000, 1799999) g;
SELECT pg_current_wal_lsn() AS l0 \gset
\echo '--- DELETE FROM t1.view_dedup WHERE window_day = today-2'
DELETE FROM t1.view_dedup WHERE window_day = current_date - 2;
SELECT pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), :'l0')) AS wal_written_by_delete,
       pg_size_pretty(pg_total_relation_size('t1.view_dedup')) AS size_after_delete_before_vacuum;
\echo '--- VACUUM t1.view_dedup (needed to reclaim the dead rows)'
VACUUM t1.view_dedup;
SELECT pg_size_pretty(pg_total_relation_size('t1.view_dedup')) AS size_after_vacuum_space_kept_not_returned;

\echo '=== t2 (range-partitioned by day): load the same 800k rows into the today-2 partition'
INSERT INTO t2.view_dedup SELECT g, g, current_date - 2 FROM generate_series(1000000, 1799999) g;
SELECT format('t2.view_dedup_%s', to_char(current_date - 2, 'YYYYMMDD')) AS part \gset
SELECT pg_size_pretty(pg_total_relation_size(:'part')) AS partition_size;
SELECT pg_current_wal_lsn() AS l1 \gset
\echo '--- DROP TABLE <expired partition>'
DROP TABLE :part;
SELECT pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), :'l1')) AS wal_written_by_drop;
CREATE TABLE :part PARTITION OF t2.view_dedup FOR VALUES FROM (current_date - 2) TO (current_date - 1);
