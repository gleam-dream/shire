INSERT INTO contracts.uses (household, month, version) VALUES ($1, $2, $3)
ON CONFLICT (household, month) DO UPDATE SET version = excluded.version
