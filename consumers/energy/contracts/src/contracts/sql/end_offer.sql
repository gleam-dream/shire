-- Squirrel gives a parameter no null, so the switch is an array of one or none.
UPDATE contracts.offers SET standing = $3, switch = ($4::integer[])[1]
WHERE household = $1 AND offer = $2
