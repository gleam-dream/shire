--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "inventory".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TABLE inventory.skus (
  sku text PRIMARY KEY,
  stock bigint NOT NULL,
  -- What the held and confirmed holds of this SKU take. A turn that changes a
  -- hold moves it, so a placement reads this row and not the holds.
  taken bigint NOT NULL DEFAULT 0,
  CONSTRAINT skus_not_oversold CHECK (taken >= 0 AND taken <= stock)
);
CREATE TABLE inventory.holds (
  sku text NOT NULL REFERENCES inventory.skus (sku),
  hold_id text NOT NULL,
  quantity bigint NOT NULL CHECK (quantity > 0),
  -- Unix milliseconds, as Folio stamps a turn.
  expires_at bigint NOT NULL,
  status text NOT NULL
    CHECK (status IN ('held', 'confirmed', 'released', 'expired')),
  PRIMARY KEY (sku, hold_id)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "inventory".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE inventory.holds, inventory.skus;
--- migration:end
