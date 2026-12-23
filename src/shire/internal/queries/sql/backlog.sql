SELECT count(*) AS "pending!", count(*) FILTER (WHERE eligible) AS "due!",
  count(*) FILTER (WHERE paused) AS "paused!",
  min(due) FILTER (WHERE eligible) AS "oldest?"
FROM (
  SELECT paused, due, NOT paused AND greatest(available, due)
    <= floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint
    AND (place = 0 OR NOT EXISTS (SELECT FROM shire_pending b
      WHERE b.line = q.line AND b.place < q.place)) AS eligible
  FROM shire_pending q) p
