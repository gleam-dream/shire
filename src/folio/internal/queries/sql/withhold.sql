-- Quarantine what a copy would send a second time. The replies that wait are
-- the original's to give too.
UPDATE folio_pending SET paused = true, reason = 'copied'
WHERE (machine = ANY ($1::text[]) OR starts_with(machine, 'folio_reply:'::text))
  AND NOT paused
