-- How many items a batch has, counting no further than a limit.
SELECT count(*) AS "found!"
FROM (SELECT FROM adv_memory.items WHERE batch = $1 LIMIT $2) AS counted
