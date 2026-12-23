-- A new identity for a copy of this name, once.
UPDATE shire_deployment SET id = gen_random_uuid()::text, copy = $1::text
WHERE copy IS DISTINCT FROM $1::text
