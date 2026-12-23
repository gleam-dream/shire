WITH
  tariffs AS (DELETE FROM billing.periods WHERE household = $1),
  paid AS (DELETE FROM billing.payments WHERE household = $1),
  priced AS (DELETE FROM billing.lines WHERE household = $1)
DELETE FROM billing.bills WHERE household = $1
