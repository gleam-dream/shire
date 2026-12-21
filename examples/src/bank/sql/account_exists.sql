SELECT EXISTS (SELECT 1 FROM bank.accounts WHERE id = $1) AS "found!"
