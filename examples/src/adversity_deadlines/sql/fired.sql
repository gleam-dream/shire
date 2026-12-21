-- Every version of a lease that fired, for a reader outside any turn.
SELECT version, times FROM adversity_deadlines.fired
WHERE lease = $1 ORDER BY version
