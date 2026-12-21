SELECT EXISTS (SELECT 1 FROM reminders.reviews WHERE item = $1) AS "found!"
