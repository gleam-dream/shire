INSERT INTO reminders.counts (item, count) VALUES ($1, $2)
ON CONFLICT (item) DO UPDATE SET count = excluded.count
