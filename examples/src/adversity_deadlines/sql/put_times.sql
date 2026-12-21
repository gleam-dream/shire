INSERT INTO adversity_deadlines.fired (lease, version, times)
VALUES ($1, $2, $3)
ON CONFLICT (lease, version) DO UPDATE SET times = excluded.times
