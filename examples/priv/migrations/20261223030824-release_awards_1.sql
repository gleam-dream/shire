--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "awards".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE awards.awards (
  id text PRIMARY KEY,
  account text NOT NULL,
  amount bigint NOT NULL CHECK (amount > 0)
);
CREATE TABLE awards.settlements (
  award text PRIMARY KEY REFERENCES awards.awards (id)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "awards".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE awards.settlements, awards.awards;
--- migration:end
