--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "loans".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TABLE loans.members (id text PRIMARY KEY);
CREATE TABLE loans.loans (
  book text PRIMARY KEY,
  member text NOT NULL REFERENCES loans.members (id),
  due timestamp NOT NULL,
  late boolean NOT NULL
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "loans".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE loans.loans, loans.members;
--- migration:end
