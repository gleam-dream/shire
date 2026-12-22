--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
CREATE SCHEMA IF NOT EXISTS "adversity_deadlines";
CREATE TABLE "adversity_deadlines".folio_journal (
  id text COLLATE "C" PRIMARY KEY, owner text NOT NULL, machine text NOT NULL,
  command text NOT NULL, moment bigint NOT NULL, result text NOT NULL,
  detail text NOT NULL, trace json NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp());
CREATE INDEX folio_trace_age
  ON "adversity_deadlines".folio_journal (recorded_at, id) WHERE trace::text <> 'null';
CREATE TABLE "adversity_deadlines".folio_instances (
  owner text COLLATE "C" PRIMARY KEY, revision bigint NOT NULL,
  turn text COLLATE "C" CONSTRAINT folio_turn_recorded
    REFERENCES "adversity_deadlines".folio_journal (id) DEFERRABLE INITIALLY DEFERRED);
CREATE INDEX folio_latest ON "adversity_deadlines".folio_instances (turn) WHERE turn IS NOT NULL;
CREATE TABLE "adversity_deadlines".folio_erased (
  digest text COLLATE "C" PRIMARY KEY, recorded_at timestamptz NOT NULL);
CREATE TABLE "adversity_deadlines".folio_pending (
  id text COLLATE "C" PRIMARY KEY, due bigint NOT NULL,
  machine text COLLATE "C" NOT NULL, command text COLLATE "C" NOT NULL,
  slot text COLLATE "C" UNIQUE, available bigint NOT NULL DEFAULT 0,
  failures integer NOT NULL DEFAULT 0, paused boolean NOT NULL DEFAULT false,
  reason text NOT NULL DEFAULT '');
CREATE INDEX folio_ready ON "adversity_deadlines".folio_pending (due, id);
CREATE TABLE "adversity_deadlines".folio_formats (
  workflow text COLLATE "C" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
CREATE TABLE "adversity_deadlines".folio_obligations (
  id text COLLATE "C" PRIMARY KEY, owner text COLLATE "C" NOT NULL,
  asker text COLLATE "C", turn text COLLATE "C", result text, detail text,
  reply text COLLATE "C",
  CONSTRAINT folio_settled_whole CHECK (num_nulls(turn, result, detail) IN (0, 3)));
CREATE INDEX folio_owed ON "adversity_deadlines".folio_obligations (owner) WHERE turn IS NULL;
CREATE TABLE "adversity_deadlines".folio_deployment (
  one boolean PRIMARY KEY CHECK (one), id text NOT NULL, copy text);
CREATE VIEW "adversity_deadlines".folio_engine_4 AS SELECT 4 AS engine;
CREATE VIEW "adversity_deadlines".folio_revision_0 AS SELECT true AS released;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
DROP VIEW "adversity_deadlines".folio_engine_4, "adversity_deadlines".folio_revision_0;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM "adversity_deadlines".folio_journal) OR EXISTS (SELECT FROM "adversity_deadlines".folio_erased)
    OR EXISTS (SELECT FROM "adversity_deadlines".folio_pending) THEN
    RAISE EXCEPTION 'the schema holds Folio receipts or pending work';
  END IF;
END $folio$;
DROP TABLE "adversity_deadlines".folio_instances, "adversity_deadlines".folio_pending, "adversity_deadlines".folio_journal, "adversity_deadlines".folio_formats,
  "adversity_deadlines".folio_erased, "adversity_deadlines".folio_obligations, "adversity_deadlines".folio_deployment;
--- migration:end
