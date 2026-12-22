-- One receipt by its message ID, with the journal's key. `scripts/migrations`
-- runs it, and OPERATIONS.md quotes it.
SELECT id, machine, result, detail, recorded_at
FROM (VALUES ('input:order-7')) AS wanted (id) JOIN legacy.folio_journal USING (id)
WHERE shard = get_byte(sha256(convert_to(id, 'UTF8')), 0);
