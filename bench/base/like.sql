\set i random_zipfian(1, :items, 1.1)
\set u random(1, :users)
UPDATE base.likes SET status = true WHERE item_id = :i AND user_id = :u AND NOT status;
INSERT INTO base.likes (item_id, user_id)
SELECT :i, :u WHERE NOT EXISTS (SELECT 1 FROM base.likes WHERE item_id = :i AND user_id = :u);
