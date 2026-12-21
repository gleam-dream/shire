SELECT
  EXISTS (SELECT 1 FROM awards.awards WHERE id = $1) AS "awarded!",
  EXISTS (SELECT 1 FROM awards.settlements WHERE award = $1) AS "settled!"
