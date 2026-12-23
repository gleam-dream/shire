SELECT EXISTS (SELECT FROM metering.meters WHERE household = $1) AS found
