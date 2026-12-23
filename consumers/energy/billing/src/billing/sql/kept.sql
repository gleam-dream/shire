-- Whether the household has a tariff or a bill, and how many bills.
SELECT
  EXISTS (SELECT FROM billing.periods WHERE household = $1) OR count(*) > 0 AS "is_known!",
  count(*)::integer AS "bills!"
FROM billing.bills WHERE household = $1
