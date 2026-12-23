-- They are equal unless a switch is open, or accepted and still to start.
SELECT
  coalesce((SELECT max(switch) FROM contracts.offers WHERE household = $1), 0) AS taken,
  coalesce((SELECT number FROM contracts.switches WHERE household = $1 AND NOT open), 0) AS ended
