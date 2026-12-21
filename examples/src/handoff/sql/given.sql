SELECT EXISTS (SELECT 1 FROM award_source.given WHERE recipient = $1) AS "given!"
