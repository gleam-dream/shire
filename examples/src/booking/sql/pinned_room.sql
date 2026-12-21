-- The room as it is, and as it stays until the turn commits.
SELECT open FROM booking.rooms WHERE name = $1 FOR SHARE
