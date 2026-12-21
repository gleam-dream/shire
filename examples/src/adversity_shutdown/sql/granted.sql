SELECT EXISTS (
  SELECT 1 FROM adversity_shutdown.grants WHERE subscriber = $1
) AS "found!"
