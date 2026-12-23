-- Whether the household has any row, and how many offers.
SELECT
  EXISTS (SELECT FROM contracts.periods WHERE household = $1)
    OR EXISTS (SELECT FROM contracts.uses WHERE household = $1)
    OR count(*) > 0 AS "is_known!",
  count(*)::integer AS "offers!"
FROM contracts.offers WHERE household = $1
