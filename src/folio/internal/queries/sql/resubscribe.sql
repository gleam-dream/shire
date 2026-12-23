-- Write a changed subscription. `$4` holds when it ended, or nothing.
UPDATE folio_subscriptions SET since = $3, ended = ($4::bigint[])[1]
WHERE event = $1 AND subscriber = $2
