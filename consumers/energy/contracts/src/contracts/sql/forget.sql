WITH
  tariffs AS (DELETE FROM contracts.periods WHERE household = $1),
  versions AS (DELETE FROM contracts.uses WHERE household = $1),
  latest AS (DELETE FROM contracts.switches WHERE household = $1),
  months AS (DELETE FROM contracts.offer_months WHERE household = $1)
DELETE FROM contracts.offers WHERE household = $1
