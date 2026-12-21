INSERT INTO iso_raise.counters (key, bumps) VALUES ($1, $2)
ON CONFLICT (key) DO UPDATE SET bumps = excluded.bumps
