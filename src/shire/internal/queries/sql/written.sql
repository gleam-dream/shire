-- How many rows this transaction has written so far, in whatever table, by a
-- function or a cascade too, and whoever may read it. The server counts them for
-- the session, also those of a savepoint that was taken back. A lock is none.
SELECT coalesce(current_setting('shire.turn'::text, true), '') = 'on' AS "in_turn!",
  current_setting('track_counts'::text) = 'on' AS "counted!",
  (SELECT coalesce(sum(n_tup_ins + n_tup_upd + n_tup_del), 0)::bigint
    FROM pg_catalog.pg_stat_xact_all_tables) AS "rows!"
