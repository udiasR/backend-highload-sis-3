\set i random_zipfian(1, :items, 1.1)
SELECT (SELECT count(*) FROM base.likes WHERE item_id = :i AND status) AS likes,
       (SELECT count(*) FROM base.views WHERE item_id = :i) AS views;
