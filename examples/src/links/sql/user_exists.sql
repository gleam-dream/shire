SELECT EXISTS (SELECT 1 FROM links.users WHERE id = $1) AS "found!"
