\set i random_zipfian(1, :items, 1.1)
\set u random(1, :users)
UPDATE base.likes SET status = false WHERE item_id = :i AND user_id = :u AND status;
