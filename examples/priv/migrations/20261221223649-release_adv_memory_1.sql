--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adv_memory".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
CREATE TABLE adv_memory.chains (
  id text PRIMARY KEY,
  hops bigint NOT NULL CHECK (hops > 0)
);
CREATE TABLE adv_memory.items (
  batch text NOT NULL,
  item text COLLATE "C" NOT NULL,
  amount bigint NOT NULL,
  PRIMARY KEY (batch, item)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adv_memory".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE adv_memory.items, adv_memory.chains;
--- migration:end
