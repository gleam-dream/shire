--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "ledger".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TYPE ledger.invoice_status AS ENUM ('open', 'paid', 'cancelled');
CREATE TYPE ledger.collection_stage AS ENUM ('current', 'reminded', 'overdue');
CREATE TABLE ledger.accounts (
  id text PRIMARY KEY,
  limit_cents bigint NOT NULL CHECK (limit_cents >= 0),
  credit_cents bigint NOT NULL CHECK (credit_cents >= 0));
CREATE TABLE ledger.invoices (
  account_id text NOT NULL REFERENCES ledger.accounts (id),
  id text NOT NULL,
  amount_cents bigint NOT NULL CHECK (amount_cents > 0),
  paid_cents bigint NOT NULL CHECK (paid_cents BETWEEN 0 AND amount_cents),
  due_at bigint NOT NULL,
  status ledger.invoice_status NOT NULL,
  stage ledger.collection_stage NOT NULL,
  PRIMARY KEY (account_id, id),
  CHECK ((status = 'paid') = (paid_cents = amount_cents)),
  CHECK (status <> 'cancelled' OR paid_cents = 0));
-- What an account owes, without its settled history.
CREATE INDEX invoices_open ON ledger.invoices (account_id)
  INCLUDE (amount_cents, paid_cents) WHERE status = 'open';
CREATE TABLE ledger.payments (
  account_id text NOT NULL,
  id text NOT NULL,
  invoice_id text NOT NULL,
  amount_cents bigint NOT NULL,
  applied_cents bigint NOT NULL,
  PRIMARY KEY (account_id, id),
  FOREIGN KEY (account_id, invoice_id) REFERENCES ledger.invoices (account_id, id),
  CHECK (applied_cents > 0 AND applied_cents <= amount_cents));
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "ledger".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE ledger.payments, ledger.invoices, ledger.accounts;
DROP TYPE ledger.collection_stage, ledger.invoice_status;
--- migration:end
