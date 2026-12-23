SELECT day_kwh, night_kwh, version, stage, due_at,
  (SELECT coalesce(sum(cents), 0) FROM billing.payments p
    WHERE p.household = b.household AND p.month = b.month)::bigint AS paid
FROM billing.bills b WHERE household = $1 AND month = $2
