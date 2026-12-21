INSERT INTO roster.members (id, on_duty) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET on_duty = excluded.on_duty
