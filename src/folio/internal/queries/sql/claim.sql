-- Raise the instance's row. That fences a waiter whose snapshot predates the
-- previous holder's commit, including on another VM. The claim names the
-- receipt this turn will write, and a trigger looks for it at commit: a port that
-- commits early, before the receipt exists, fails that commit.
INSERT INTO folio_instances (owner, revision, turn) VALUES ($1, 1, $2)
ON CONFLICT (owner) DO UPDATE
  SET revision = folio_instances.revision + 1, turn = excluded.turn
