-- Queue those copies that never were: neither waiting nor delivered, and
-- neither they nor their event (`$2`) erased since. All fall due at `$6`.
INSERT INTO shire_pending (id, due, machine, command, depth)
SELECT n.id, $6, n.machine, n.command, n.depth
FROM unnest($1::text[], $2::text[], $3::text[], $4::text[], $5::integer[])
  AS n (id, event, machine, command, depth)
WHERE NOT EXISTS (SELECT FROM shire_pending p WHERE p.id = n.id)
  AND NOT EXISTS (SELECT FROM shire_journal j
    WHERE j.shard = get_byte(sha256(decode(replace(n.id, '\'::text, '\\'::text), 'escape'::text)), 0)
      AND j.id = n.id)
  AND NOT EXISTS (SELECT FROM shire_erased e WHERE e.digest IN (
    encode(sha256(convert_to(n.id, 'UTF8'::name)), 'hex'::text),
    encode(sha256(convert_to(n.event, 'UTF8'::name)), 'hex'::text)))
ON CONFLICT (id) DO NOTHING
