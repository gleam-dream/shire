SELECT household, number, stage, cents, overdue, starts FROM contracts.switches
WHERE open
ORDER BY household COLLATE "C"
