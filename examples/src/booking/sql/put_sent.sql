INSERT INTO booking.notices (guest, sent) VALUES ($1, $2)
ON CONFLICT (guest) DO UPDATE SET sent = excluded.sent
