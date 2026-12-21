SELECT version FROM adversity_deadlines.changes
WHERE lease = $1 ORDER BY position
