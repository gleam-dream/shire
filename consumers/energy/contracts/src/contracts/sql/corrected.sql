SELECT u.month
FROM contracts.uses u
JOIN unnest($2::integer[], $3::integer[]) AS used (month, version) USING (month)
WHERE u.household = $1 AND u.version > used.version
ORDER BY u.month
