-- The items that arrived after a later one of their instance.
SELECT command FROM lanes.folio_journal WHERE machine = 'log' AND result <> 'ok'
