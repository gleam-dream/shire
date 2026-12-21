SELECT EXISTS (SELECT 1 FROM loans.members WHERE id = $1) AS "found!"
