SELECT id, machine, due, failures, reason
FROM folio_pending WHERE paused ORDER BY due, id LIMIT $1
