-- Queue work. `$5` holds the slot and `$6` the line, or nothing: see `slot` in
-- `internal/postgres`. A slot's new deadline replaces its old one.
INSERT INTO shire_pending (id, due, machine, command, slot, line, place, depth)
VALUES ($1, $2, $3, $4, ($5::text[])[1], ($6::text[])[1], $7, $8)
ON CONFLICT (slot) DO UPDATE
  SET id = excluded.id, due = excluded.due, machine = excluded.machine,
    command = excluded.command, depth = excluded.depth, available = 0,
    paused = false, failures = 0, reason = ''
