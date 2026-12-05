-- Run after a load test (SIS #3 'Correctness checks' for the service schema). Every result must be 0.
-- Run it once the aggregator has drained (consumer lag 0). Note: views equality only holds while no
-- view_dedup partition has been dropped by svc.maintain_partitions().
SELECT 'likes counter != true like rows' AS check, count(*) AS mismatches
FROM svc.item_counters c
WHERE c.likes <> (SELECT count(*) FROM svc.likes l WHERE l.item_id = c.item_id AND l.status)
UNION ALL
SELECT 'views counter != view_dedup rows', count(*)
FROM svc.item_counters c
WHERE c.views <> (SELECT count(*) FROM svc.view_dedup v WHERE v.item_id = c.item_id)
UNION ALL
SELECT 'negative counters', count(*) FROM svc.item_counters WHERE likes < 0 OR views < 0;
