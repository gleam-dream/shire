SELECT event, subscriber, names, listener, since, ended FROM folio_subscriptions
WHERE event = ANY ($1::text[]) ORDER BY event, subscriber
