-- When a subscription ended. It cannot begin again until this transaction is
-- over, and a transaction that began before it did so fails here.
SELECT ended FROM folio_subscriptions
WHERE event = $1 AND subscriber = $2
FOR SHARE
