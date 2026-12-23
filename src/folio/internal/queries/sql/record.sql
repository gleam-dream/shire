-- Write the receipt, unless the port has ended the turn's transaction:
-- `folio.turn` was set for that transaction only. Gives how many commands of
-- the transaction wrote before this one, the claim among them. `$9` holds the
-- digest of the message at its sender, or nothing.
INSERT INTO folio_journal (id, owner, machine, command, moment, result, detail, trace, sent)
SELECT $1, $2, $3, $4, $5, $6, $7, $8::text::json, ($9::text[])[1]
WHERE current_setting('folio.turn'::text, true) = 'on'
ON CONFLICT (shard, id) DO NOTHING
RETURNING cmin::text::bigint AS "commands!"
