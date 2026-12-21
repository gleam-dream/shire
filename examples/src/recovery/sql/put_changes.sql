INSERT INTO recovery.bookings (id, changes) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET changes = excluded.changes
