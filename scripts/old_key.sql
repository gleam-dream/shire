-- The slow part of the way back from this version, ahead of the down of the
-- `adopt` file and without its limit: the key that the older one has.
-- OPERATIONS.md says when; `scripts/migrations` runs it.
SET statement_timeout = 0;
CREATE UNIQUE INDEX folio_journal_key ON legacy.folio_journal (id);
