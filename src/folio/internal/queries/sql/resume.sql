UPDATE folio_pending SET paused = false, available = 0, failures = 0, reason = ''
WHERE id = $1 AND paused
