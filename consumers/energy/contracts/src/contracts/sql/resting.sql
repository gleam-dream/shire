-- What rests on an older version of this month: saved offers, and the open
-- switch, which has a number.
SELECT o.offer, o.switch
FROM contracts.offers o
JOIN contracts.offer_months m USING (household, offer)
LEFT JOIN contracts.switches s ON s.household = o.household AND s.number = o.switch
WHERE o.household = $1 AND m.month = $2 AND m.version < $3
  AND (o.standing = 'saved' OR s.open)
ORDER BY o.offer COLLATE "C"
