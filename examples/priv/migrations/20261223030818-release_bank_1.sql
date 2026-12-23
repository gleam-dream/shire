--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "bank".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE bank.accounts (
  id text PRIMARY KEY,
  balance bigint NOT NULL CHECK (balance >= 0)
);
CREATE TABLE bank.aliases (
  alias text PRIMARY KEY,
  account text NOT NULL REFERENCES bank.accounts (id)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "bank".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE bank.aliases, bank.accounts;
--- migration:end
