-- Where the messages of an outlet go, and whether an answer comes back.
SELECT addresses[1] AS "address!", asks FROM folio_links WHERE event = '' AND name = $1
