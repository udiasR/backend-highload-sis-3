"""SQL shared by the API (sync mode) and the worker. Statements mirror bench/t2/*.sql from SIS #3."""

GET_COUNTS = "SELECT likes, views FROM svc.item_counters WHERE item_id = $1"

# One statement applies a whole batch. Per item it produces ONE counter UPDATE however many events
# hit it, which is the 'batch increments in the aggregator' next step from the SIS #3 report.
# Inputs are disjoint by construction: ($1,$2) views, ($4,$5) likes, ($6,$7) unlikes
# (the worker collapses each (item,user) pair to its last like/unlike before calling).
APPLY_BATCH = """
WITH v AS (
  INSERT INTO svc.view_dedup (item_id, user_id, window_day)
  SELECT * FROM unnest($1::bigint[], $2::bigint[], $3::date[])
  ON CONFLICT DO NOTHING RETURNING item_id),
l AS (
  INSERT INTO svc.likes AS l (item_id, user_id, status)
  SELECT i, u, true FROM unnest($4::bigint[], $5::bigint[]) AS t(i, u)
  ON CONFLICT (item_id, user_id) DO UPDATE SET status = true, updated_at = now() WHERE l.status = false
  RETURNING item_id),
ul AS (
  UPDATE svc.likes AS l SET status = false, updated_at = now()
  FROM unnest($6::bigint[], $7::bigint[]) AS t(i, u)
  WHERE l.item_id = t.i AND l.user_id = t.u AND l.status
  RETURNING l.item_id),
d AS (
  SELECT item_id, count(*)::bigint AS dv, 0::bigint AS dl FROM v GROUP BY item_id
  UNION ALL SELECT item_id, 0, count(*) FROM l GROUP BY item_id
  UNION ALL SELECT item_id, 0, -count(*) FROM ul GROUP BY item_id),
s AS (SELECT item_id, sum(dv)::bigint AS dv, sum(dl)::bigint AS dl FROM d GROUP BY item_id)
UPDATE svc.item_counters c SET views = c.views + s.dv, likes = c.likes + s.dl
FROM s WHERE c.item_id = s.item_id
"""
