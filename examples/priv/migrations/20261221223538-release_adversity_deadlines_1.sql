--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adversity_deadlines".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
-- Every arming of a lease's deadline, in order. Version zero cancelled it.
CREATE TABLE adversity_deadlines.changes (
  lease text,
  position bigint CHECK (position > 0),
  version bigint NOT NULL CHECK (version >= 0),
  PRIMARY KEY (lease, position)
);
-- How often each version fired. More than once is the defect the scenario
-- looks for, so no constraint hides it.
CREATE TABLE adversity_deadlines.fired (
  lease text,
  version bigint CHECK (version > 0),
  times bigint NOT NULL CHECK (times > 0),
  PRIMARY KEY (lease, version)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "adversity_deadlines".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE adversity_deadlines.fired, adversity_deadlines.changes;
--- migration:end
