-- Quarantine what a copy would send a second time.
UPDATE folio_pending SET paused = true, reason = 'copied'
WHERE machine = ANY ($1::text[]) AND NOT paused
