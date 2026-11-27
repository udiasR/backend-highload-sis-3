-- BASELINE schema: what a first, naive implementation looks like.
-- Only surrogate primary keys; no secondary indexes, no uniqueness on (item,user),
-- counts computed on read with count(*).
SET client_min_messages = warning;
DROP SCHEMA IF EXISTS base CASCADE;
CREATE SCHEMA base;

CREATE TABLE base.items (
  item_id    bigint PRIMARY KEY,
  author_id  bigint      NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE base.likes (
  id         bigserial PRIMARY KEY,
  item_id    bigint      NOT NULL,
  user_id    bigint      NOT NULL,
  status     boolean     NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE base.views (
  id        bigserial PRIMARY KEY,
  item_id   bigint      NOT NULL,
  user_id   bigint      NOT NULL,
  viewed_at timestamptz NOT NULL DEFAULT now()
);

-- 500k items (scaled down from 50M posts to fit a 2-core / 7 GB sandbox)
INSERT INTO base.items
SELECT g, (random()*1000000)::bigint, now() - random()*interval '365 days'
FROM generate_series(1, 500000) g;

-- ~3M unique (item,user) like pairs, skewed towards low item ids (hot items)
CREATE TEMP TABLE seed_pairs (item_id bigint, user_id bigint, PRIMARY KEY (item_id, user_id));
INSERT INTO seed_pairs
SELECT 1 + floor(500000 * power(random(), 2.5))::bigint,
       1 + floor(random() * 2000000)::bigint
FROM generate_series(1, 3400000)
ON CONFLICT DO NOTHING;

INSERT INTO base.likes (item_id, user_id, status, created_at)
SELECT item_id, user_id, random() < 0.9, now() - random()*interval '90 days'
FROM seed_pairs;

-- 2.4M view events over the last 3 days (about one third inside the last 24 h)
INSERT INTO base.views (item_id, user_id, viewed_at)
SELECT 1 + floor(500000 * power(random(), 2.0))::bigint,
       1 + floor(random() * 2000000)::bigint,
       now() - random()*interval '3 days'
FROM generate_series(1, 2400000);

VACUUM ANALYZE base.items;
VACUUM ANALYZE base.likes;
VACUUM ANALYZE base.views;
SELECT 'items' t, count(*) FROM base.items
UNION ALL SELECT 'likes', count(*) FROM base.likes
UNION ALL SELECT 'views', count(*) FROM base.views;
