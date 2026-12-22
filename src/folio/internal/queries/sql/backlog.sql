SELECT count(*) AS "pending!", count(*) FILTER (WHERE eligible) AS "due!",
  count(*) FILTER (WHERE paused) AS "paused!",
  min(due) FILTER (WHERE eligible) AS "oldest?"
FROM (
  SELECT paused, due, NOT paused AND greatest(available, due)
    <= floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint AS eligible
  FROM folio_pending) p
