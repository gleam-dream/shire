-- Whether the household has a meter, without which it has no month, and whether
-- somebody waits for an answer: about its meter until the visit, or about a month
-- until somebody has looked.
SELECT
  EXISTS (SELECT FROM metering.meters WHERE household = $1) AS "has_meter!",
  EXISTS (SELECT FROM metering.meters WHERE household = $1 AND state = 'booked')
    OR EXISTS (SELECT FROM metering.readings WHERE household = $1 AND verifying) AS "owes!"
