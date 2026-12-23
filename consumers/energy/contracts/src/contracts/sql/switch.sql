SELECT number, stage, cents, overdue, starts FROM contracts.switches WHERE household = $1
