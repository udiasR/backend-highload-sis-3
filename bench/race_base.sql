UPDATE base.likes SET status = true WHERE item_id = :ri AND user_id = :ru AND NOT status;
INSERT INTO base.likes (item_id, user_id)
SELECT :ri, :ru WHERE NOT EXISTS (SELECT 1 FROM base.likes WHERE item_id = :ri AND user_id = :ru);
