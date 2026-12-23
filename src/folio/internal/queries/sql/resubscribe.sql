-- Write a changed subscription. `$5` holds when it ended, or nothing.
UPDATE folio_subscriptions SET listeners = $3::text[], since = $4, ended = ($5::bigint[])[1]
WHERE event = $1 AND subscriber = $2
