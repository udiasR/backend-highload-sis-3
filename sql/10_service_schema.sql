-- SIS #4: service schema = the tuned step-2 design from SIS #3 (sql/03_tuned_t2.sql), sized for k8s.
--   likes       HASH(item_id) x16, PK (item_id,user_id)
--   view_dedup  RANGE(window_day), one partition per day (expiry = DROP PARTITION)
--   item_counters: pre-aggregated, fillfactor 70 (HOT updates)
-- Usage: psql -v items=100000 -f sql/10_service_schema.sql   (idempotent)
\if :{?items} \else \set items 100000 \endif
CREATE SCHEMA IF NOT EXISTS svc;

CREATE TABLE IF NOT EXISTS svc.likes (
  item_id bigint NOT NULL, user_id bigint NOT NULL,
  status boolean NOT NULL DEFAULT true, updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (item_id, user_id)
) PARTITION BY HASH (item_id);
DO $$ BEGIN
  FOR i IN 0..15 LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS svc.likes_p%s PARTITION OF svc.likes FOR VALUES WITH (MODULUS 16, REMAINDER %s)', i, i);
  END LOOP; END $$;

CREATE TABLE IF NOT EXISTS svc.item_counters (
  item_id bigint PRIMARY KEY, likes bigint NOT NULL DEFAULT 0, views bigint NOT NULL DEFAULT 0
) WITH (fillfactor = 70, autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_cost_delay = 0);

CREATE TABLE IF NOT EXISTS svc.view_dedup (
  item_id bigint NOT NULL, user_id bigint NOT NULL, window_day date NOT NULL,
  PRIMARY KEY (item_id, user_id, window_day)
) PARTITION BY RANGE (window_day);

-- Called at init and by the CronJob: creates today-1 .. today+3, drops partitions older than 2 days.
CREATE OR REPLACE FUNCTION svc.maintain_partitions() RETURNS void LANGUAGE plpgsql AS $$
DECLARE d date; r record;
BEGIN
  FOR d IN SELECT generate_series(current_date - 1, current_date + 3, interval '1 day')::date LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS svc.view_dedup_%s PARTITION OF svc.view_dedup FOR VALUES FROM (%L) TO (%L)',
                   to_char(d, 'YYYYMMDD'), d, d + 1);
  END LOOP;
  FOR r IN SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname = 'svc' AND c.relname ~ '^view_dedup_[0-9]{8}$'
             AND to_date(substr(c.relname, 12), 'YYYYMMDD') < current_date - 2 LOOP
    EXECUTE format('DROP TABLE svc.%I', r.relname);   -- metadata-only expiry (34x faster than DELETE in SIS #3)
  END LOOP;
END $$;
SELECT svc.maintain_partitions();

INSERT INTO svc.item_counters (item_id) SELECT g FROM generate_series(1, :items) g ON CONFLICT DO NOTHING;
ANALYZE svc.item_counters;
