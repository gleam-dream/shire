WITH months AS (DELETE FROM metering.readings WHERE household = $1)
DELETE FROM metering.meters WHERE household = $1
