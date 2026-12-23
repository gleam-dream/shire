--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "links".folio_revision_0 RENAME TO folio_revision_1;
-- Add this release's changes below.
-- Deferred, so that a turn can write a link before the user it names.
CREATE TABLE links.users (id text PRIMARY KEY);
CREATE TABLE links.tags (
  name text PRIMARY KEY,
  owner text NOT NULL CONSTRAINT tags_owner
    REFERENCES links.users (id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX tags_by_owner ON links.tags (owner);
CREATE TABLE links.handles (
  name text PRIMARY KEY,
  owner text NOT NULL CONSTRAINT handles_owner
    REFERENCES links.users (id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX handles_by_owner ON links.handles (owner);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "links".folio_revision_1 RENAME TO folio_revision_0;
-- Undo them below.
DROP TABLE links.handles, links.tags, links.users;
--- migration:end
