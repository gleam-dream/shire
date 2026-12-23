--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "iso_raise".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE iso_raise.counters (
  key text PRIMARY KEY,
  bumps bigint NOT NULL CHECK (bumps > 0)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "iso_raise".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE iso_raise.counters;
--- migration:end
