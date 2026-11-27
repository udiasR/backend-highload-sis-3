\set i random_zipfian(1, :items, 1.1)
SELECT likes, views FROM @S@.item_counters WHERE item_id = :i;
