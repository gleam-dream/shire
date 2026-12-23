--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adversity_shutdown".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE adversity_shutdown.grants (subscriber text PRIMARY KEY);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adversity_shutdown".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE adversity_shutdown.grants;
--- migration:end
