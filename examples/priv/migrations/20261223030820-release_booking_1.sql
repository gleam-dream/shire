--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "booking".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TABLE booking.rooms (
  name text PRIMARY KEY,
  open boolean NOT NULL
);
-- The key is the rule: a room has one live hold.
CREATE TABLE booking.holds (
  room text PRIMARY KEY REFERENCES booking.rooms (name),
  guest text NOT NULL
);
CREATE TABLE booking.notices (
  guest text PRIMARY KEY,
  sent bigint NOT NULL CHECK (sent >= 0)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "booking".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE booking.notices, booking.holds, booking.rooms;
--- migration:end
