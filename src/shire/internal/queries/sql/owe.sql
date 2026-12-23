-- Open the obligation of a turn that owes its answer. `$3` holds who is to
-- hear of its settlement, and `$4` the digest of what they asked, or nothing.
INSERT INTO shire_obligations (id, owner, asker, sent)
VALUES ($1, $2, ($3::text[])[1], ($4::text[])[1])
