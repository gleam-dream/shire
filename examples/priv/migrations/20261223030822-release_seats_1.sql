--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "seats".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TABLE seats.taken (
  event text NOT NULL,
  guest text NOT NULL,
  place integer NOT NULL CHECK (place BETWEEN 1 AND 7),
  PRIMARY KEY (event, guest),
  UNIQUE (event, place)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "seats".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE seats.taken;
--- migration:end
