SELECT id, machine, due, failures, reason
FROM shire_pending WHERE paused ORDER BY due, id LIMIT $1
