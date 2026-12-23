--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "orders".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE orders.orders (
  order_id text PRIMARY KEY,
  customer text NOT NULL,
  -- Unix milliseconds, as Shire stamps a turn.
  expires_at bigint NOT NULL,
  status text NOT NULL
    CHECK (status IN ('pending', 'confirming', 'complete', 'failed'))
);
CREATE TABLE orders.lines (
  order_id text NOT NULL REFERENCES orders.orders (order_id),
  -- A SKU of inventory, which is another context: no foreign key.
  sku text NOT NULL CHECK (sku <> ''),
  quantity bigint NOT NULL CHECK (quantity > 0),
  status text NOT NULL CHECK (status IN (
    'requested', 'held', 'confirmed', 'refused', 'lapsed', 'releasing', 'released')),
  PRIMARY KEY (order_id, sku)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "orders".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE orders.lines, orders.orders;
--- migration:end
