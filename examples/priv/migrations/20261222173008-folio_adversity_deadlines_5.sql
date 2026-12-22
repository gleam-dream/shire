--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adversity_deadlines".folio_engine_4 RENAME TO folio_engine_5;
CREATE TABLE "adversity_deadlines".folio_subscriptions (
  event text COLLATE "C" NOT NULL, subscriber text COLLATE "C" NOT NULL,
  names text[] COLLATE "C" NOT NULL, listener text COLLATE "C" NOT NULL,
  since bigint NOT NULL, ended bigint,
  PRIMARY KEY (event, subscriber));
ALTER TABLE "adversity_deadlines".folio_pending
  ADD COLUMN line text COLLATE "C", ADD COLUMN place integer NOT NULL DEFAULT 0,
  ADD COLUMN depth integer NOT NULL DEFAULT 0;
CREATE INDEX folio_line ON "adversity_deadlines".folio_pending (line, place) WHERE line IS NOT NULL;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adversity_deadlines".folio_engine_5 RENAME TO folio_engine_4;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM "adversity_deadlines".folio_subscriptions) THEN
    RAISE EXCEPTION 'the schema holds subscriptions to its events';
  END IF;
  IF EXISTS (SELECT FROM "adversity_deadlines".folio_pending WHERE place > 0) THEN
    RAISE EXCEPTION 'the queue holds messages that keep their order';
  END IF;
END $folio$;
DROP TABLE "adversity_deadlines".folio_subscriptions;
DROP INDEX "adversity_deadlines".folio_line;
ALTER TABLE "adversity_deadlines".folio_pending DROP COLUMN line, DROP COLUMN place, DROP COLUMN depth;
--- migration:end
