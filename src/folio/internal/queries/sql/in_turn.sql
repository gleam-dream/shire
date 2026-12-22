-- Whether this is still the turn's own transaction.
SELECT coalesce(current_setting('folio.turn'::text, true), '') = 'on' AS "in_turn!"
