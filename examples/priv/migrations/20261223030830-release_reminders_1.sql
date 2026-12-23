--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "reminders".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
-- An item whose review is scheduled.
CREATE TABLE reminders.reviews (item text PRIMARY KEY);
-- How often each item was reminded of its review.
CREATE TABLE reminders.counts (
  item text PRIMARY KEY REFERENCES reminders.reviews (item),
  count bigint NOT NULL CHECK (count >= 0)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "reminders".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE reminders.counts, reminders.reviews;
--- migration:end
