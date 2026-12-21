-- What a name holds.
SELECT EXISTS (SELECT 1 FROM links.users WHERE id = $1) AS "user!",
  (SELECT owner FROM links.tags WHERE name = $1) AS "tag?",
  (SELECT owner FROM links.handles WHERE name = $1) AS "handle?"
