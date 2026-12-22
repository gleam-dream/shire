-- How many commands of the transaction wrote before this one, its claim among
-- them. Only a write has a number, so this writes the claim again, and as the
-- claim does it without a read that is tracked.
INSERT INTO folio_instances (owner, revision, turn) VALUES ($1, 1, $2)
ON CONFLICT (owner) DO UPDATE SET turn = excluded.turn
RETURNING cmin::text::bigint AS "commands!"
