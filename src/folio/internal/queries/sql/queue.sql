-- Queue work. `$5` holds the slot, or nothing: see `slot` in
-- `internal/postgres`. A slot's new deadline replaces its old one.
INSERT INTO folio_pending (id, due, machine, command, slot)
VALUES ($1, $2, $3, $4, ($5::text[])[1])
ON CONFLICT (slot) DO UPDATE
  SET id = excluded.id, due = excluded.due, machine = excluded.machine,
    command = excluded.command, available = 0, paused = false, failures = 0,
    reason = ''
