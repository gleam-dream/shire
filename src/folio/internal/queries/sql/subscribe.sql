INSERT INTO folio_subscriptions (event, subscriber, names, listener, since)
VALUES ($1, $2, $3::text[], $4, $5)
