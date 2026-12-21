INSERT INTO boundary.progress (key, steps) VALUES ($1, $2)
ON CONFLICT (key) DO UPDATE SET steps = excluded.steps
