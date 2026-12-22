-- Open the obligation of a turn that owes its answer. `$3` holds who is to
-- hear of its settlement, or nothing.
INSERT INTO folio_obligations (id, owner, asker) VALUES ($1, $2, ($3::text[])[1])
