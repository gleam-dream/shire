INSERT INTO lanes.logs (name, last) VALUES ($1, $2)
ON CONFLICT (name) DO UPDATE SET last = excluded.last
