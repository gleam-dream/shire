-- Items due by `$1`. Those that follow an item in the queue are left out, unless
-- `$4`.
SELECT id, due, machine, command, slot, line, place, depth
FROM shire_pending p
WHERE NOT paused AND available <= $1 AND due <= $1 AND machine = ANY ($3::text[])
  AND ($4 OR place = 0 OR NOT EXISTS (SELECT FROM shire_pending b
    WHERE b.line = p.line AND b.place < p.place))
ORDER BY due, id LIMIT $2
