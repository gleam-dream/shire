--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "recovery".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TABLE recovery.bookings (
  id text PRIMARY KEY,
  changes bigint NOT NULL CHECK (changes > 0)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "recovery".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE recovery.bookings;
--- migration:end
