-- What waits for another message of its order, and for which. `chains_check`
-- runs it, and OPERATIONS.md quotes it.
SELECT p.machine, p.id, b.machine AS before_machine, b.id AS before_id,
  b.paused, b.failures, b.reason
FROM folio_pending p CROSS JOIN LATERAL (SELECT * FROM folio_pending b
  WHERE b.line = p.line AND b.place < p.place ORDER BY b.place LIMIT 1) b
ORDER BY p.due, p.line, p.place;
