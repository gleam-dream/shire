INSERT INTO booking.rooms (name, open) VALUES ($1, $2)
ON CONFLICT (name) DO UPDATE SET open = excluded.open
