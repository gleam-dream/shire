-- Which item holds the reply to each of these obligations.
UPDATE shire_obligations o SET reply = r.reply
FROM unnest($1::text[], $2::text[]) AS r (id, reply) WHERE o.id = r.id
