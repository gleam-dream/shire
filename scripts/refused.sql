-- Deliveries that the receiver refused. `chains_check` runs it, and
-- OPERATIONS.md quotes it.
SELECT machine, count(*), max(moment) FROM shire_journal
WHERE result = 'no' AND id LIKE 'work:%' GROUP BY machine ORDER BY machine;
