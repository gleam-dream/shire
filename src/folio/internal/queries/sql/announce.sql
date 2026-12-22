-- Queue an event under the ID that its key gives. The same event may wait there
-- already; with another text no row is written.
INSERT INTO folio_pending (id, due, machine, command, depth)
VALUES ($1, $2, $3, $4, $5)
ON CONFLICT (id) DO UPDATE SET command = excluded.command
  WHERE folio_pending.machine = excluded.machine AND folio_pending.command = excluded.command
