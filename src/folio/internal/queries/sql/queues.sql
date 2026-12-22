-- What is queued under each name. An item is late from its due time on, also
-- while it is postponed. The reason is the one that the oldest of them was last
-- postponed for. `untaken` says since when the first item that a worker would
-- take now has been there to take.
SELECT machine, pending AS "pending!", late AS "late!", paused AS "paused!", oldest AS "oldest?",
  coalesce((SELECT o.reason FROM folio_pending o
    WHERE o.machine = q.machine AND NOT o.paused AND o.due <= q.tick
    ORDER BY o.due, o.id LIMIT 1), ''::text) AS "reason!",
  (SELECT greatest(o.available, o.due) FROM folio_pending o
    WHERE o.machine = q.machine AND NOT o.paused AND greatest(o.available, o.due) <= q.tick
    ORDER BY o.due, o.id LIMIT 1) AS "untaken?"
FROM (
  SELECT machine, tick, count(*) AS pending,
    count(*) FILTER (WHERE NOT p.paused AND due <= tick) AS late,
    count(*) FILTER (WHERE p.paused) AS paused,
    min(due) FILTER (WHERE NOT p.paused AND due <= tick) AS oldest
  FROM folio_pending p CROSS JOIN
    (SELECT floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint AS tick) clock
  GROUP BY machine, tick) q
ORDER BY machine
