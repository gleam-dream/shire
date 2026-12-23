--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adv_poison".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TYPE adv_poison.status AS ENUM ('open', 'frozen');
CREATE TABLE adv_poison.accounts (
  id text PRIMARY KEY,
  status adv_poison.status NOT NULL,
  total bigint NOT NULL CHECK (total >= 0)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adv_poison".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE adv_poison.accounts;
DROP TYPE adv_poison.status;
--- migration:end
