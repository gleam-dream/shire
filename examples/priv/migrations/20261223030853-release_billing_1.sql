--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "billing".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE billing.customers (
  id text PRIMARY KEY,
  -- The cents of the customer's open invoices.
  balance_cents bigint NOT NULL CHECK (balance_cents >= 0)
);
CREATE TABLE billing.invoices (
  customer_id text NOT NULL REFERENCES billing.customers (id),
  id text NOT NULL,
  title text NOT NULL,
  cents bigint NOT NULL CHECK (cents > 0),
  paid boolean NOT NULL,
  PRIMARY KEY (customer_id, id)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "billing".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE billing.invoices, billing.customers;
--- migration:end
