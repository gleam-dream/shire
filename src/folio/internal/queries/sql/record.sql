-- Write the receipt, unless the port has ended the turn's transaction:
-- `folio.turn` was set for that transaction only.
INSERT INTO folio_journal (id, owner, machine, command, moment, result, detail, trace)
SELECT $1, $2, $3, $4, $5, $6, $7, $8::text::json
WHERE current_setting('folio.turn'::text, true) = 'on'
ON CONFLICT (shard, id) DO NOTHING
