-- The subscriptions to these events. An outlet's link has no event.
SELECT event, name, addresses, since, ended FROM folio_links
WHERE event = ANY ($1::text[]) ORDER BY event, name
