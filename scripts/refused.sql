-- Deliveries that the receiver refused. `chains_check` runs it, and
-- OPERATIONS.md quotes it.
SELECT machine, count(*), max(moment) FROM folio_journal
WHERE result = 'no' AND id LIKE 'work:%' GROUP BY machine ORDER BY machine;
