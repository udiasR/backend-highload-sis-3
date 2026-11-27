\set i random_zipfian(1, :items, 1.1)
\set u random(1, :users)
INSERT INTO base.views (item_id, user_id)
SELECT :i, :u
WHERE NOT EXISTS (SELECT 1 FROM base.views
                  WHERE item_id = :i AND user_id = :u AND viewed_at > now() - interval '24 hours');
