--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "casedesk".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
-- A case is `open` until its deadline escalates it or an operator resolves it.
-- `revision` counts its changes from 1, and `due_ms` is in Unix milliseconds,
-- the clock of Folio's timers.
CREATE TABLE casedesk.cases (
  case_id text PRIMARY KEY,
  status text NOT NULL CHECK (status IN ('open', 'escalated', 'resolved')),
  revision bigint NOT NULL CHECK (revision > 0),
  due_ms bigint NOT NULL);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "casedesk".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DO $$ BEGIN
  IF EXISTS (SELECT FROM casedesk.cases) THEN
    RAISE EXCEPTION 'the case desk holds cases';
  END IF;
END $$;
DROP TABLE casedesk.cases;
--- migration:end
