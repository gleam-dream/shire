INSERT INTO folio_subscriptions (event, subscriber, listeners, since)
VALUES ($1, $2, $3::text[], $4)
