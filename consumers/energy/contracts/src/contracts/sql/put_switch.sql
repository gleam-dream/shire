-- Squirrel gives a parameter no null, so each of the last three is an array of
-- one or none.
INSERT INTO contracts.switches (household, number, stage, cents, overdue, starts)
VALUES ($1, $2, $3, ($4::bigint[])[1], ($5::integer[])[1], ($6::integer[])[1])
ON CONFLICT (household) DO UPDATE SET number = excluded.number, stage = excluded.stage,
  cents = excluded.cents, overdue = excluded.overdue, starts = excluded.starts
