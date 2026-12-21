-- The SKUs whose counter is not the sum of their holds: always none. It is
-- one statement, so it sees one moment and may run beside the turns.
SELECT s.sku, s.taken, coalesce(sum(h.quantity), 0)::bigint AS "held!"
FROM inventory.skus s
LEFT JOIN inventory.holds h
  ON h.sku = s.sku AND h.status IN ('held', 'confirmed')
GROUP BY s.sku
HAVING s.taken <> coalesce(sum(h.quantity), 0)
ORDER BY s.sku
