-- Quarantine what a copy would send a second time: everything but the work of
-- the definition's own workflows. The replies that wait are the original's to
-- give too.
UPDATE shire_pending SET paused = true, reason = 'copied'
WHERE machine <> ALL ($1::text[]) AND NOT paused
