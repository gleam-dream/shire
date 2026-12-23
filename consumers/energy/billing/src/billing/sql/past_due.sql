-- What is past due of all bills. A paid one can have a credit.
WITH counted AS (
  SELECT month FROM billing.bills
  WHERE household = $1 AND stage IN ('overdue', 'paid')
)
SELECT (
  (SELECT coalesce(sum(cents), 0) FROM billing.lines
    WHERE household = $1 AND month IN (SELECT month FROM counted))
  - (SELECT coalesce(sum(cents), 0) FROM billing.payments
    WHERE household = $1 AND month IN (SELECT month FROM counted))
)::bigint AS cents
