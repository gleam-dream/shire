-- Whether a link of another name points at this user.
SELECT EXISTS (SELECT 1 FROM links.tags WHERE owner = $1 AND name <> $1)
  OR EXISTS (SELECT 1 FROM links.handles WHERE owner = $1 AND name <> $1)
  AS "found!"
