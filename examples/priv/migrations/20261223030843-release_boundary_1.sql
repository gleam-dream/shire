--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "boundary".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TABLE boundary.progress (
  key text PRIMARY KEY,
  steps bigint NOT NULL CHECK (steps > 0)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "boundary".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE boundary.progress;
--- migration:end
