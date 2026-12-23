--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
CREATE SCHEMA IF NOT EXISTS "adversity_deadlines";
CREATE TABLE "adversity_deadlines".folio_journal (
  id text COLLATE "C" NOT NULL, owner text NOT NULL, machine text NOT NULL,
  command text NOT NULL, moment bigint NOT NULL, result text NOT NULL,
  detail text NOT NULL, trace json NOT NULL, sent text,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  shard smallint NOT NULL GENERATED ALWAYS AS (
    get_byte(sha256(decode(replace(id, '\'::text, '\\'::text), 'escape'::text)), 0)) STORED,
  PRIMARY KEY (shard, id));
CREATE INDEX folio_trace_age
  ON "adversity_deadlines".folio_journal (recorded_at, id) WHERE trace::text <> 'null';
CREATE TABLE "adversity_deadlines".folio_instances (
  owner text COLLATE "C" PRIMARY KEY,
  turn text COLLATE "C" NOT NULL);
CREATE FUNCTION "adversity_deadlines".folio_recorded() RETURNS trigger LANGUAGE plpgsql AS $folio$ BEGIN
  IF NOT EXISTS (SELECT FROM "adversity_deadlines".folio_journal
    WHERE shard = get_byte(sha256(decode(replace(NEW.turn, '\'::text, '\\'::text), 'escape'::text)), 0)
      AND id = NEW.turn) THEN
    RAISE EXCEPTION 'the turn has no receipt' USING ERRCODE = 'foreign_key_violation',
      CONSTRAINT = 'folio_turn_recorded', DETAIL = NEW.turn; END IF; RETURN NULL; END $folio$;
CREATE CONSTRAINT TRIGGER folio_turn_recorded AFTER INSERT OR UPDATE ON "adversity_deadlines".folio_instances
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION "adversity_deadlines".folio_recorded();
CREATE TABLE "adversity_deadlines".folio_erased (
  digest text COLLATE "C" PRIMARY KEY, recorded_at timestamptz NOT NULL);
CREATE TABLE "adversity_deadlines".folio_pending (
  id text COLLATE "C" PRIMARY KEY, due bigint NOT NULL,
  machine text COLLATE "C" NOT NULL, command text COLLATE "C" NOT NULL,
  slot text COLLATE "C" UNIQUE, available bigint NOT NULL DEFAULT 0,
  failures integer NOT NULL DEFAULT 0, paused boolean NOT NULL DEFAULT false,
  reason text NOT NULL DEFAULT '', line text COLLATE "C",
  place integer NOT NULL DEFAULT 0, depth integer NOT NULL);
CREATE INDEX folio_ready ON "adversity_deadlines".folio_pending (due, id);
CREATE INDEX folio_line ON "adversity_deadlines".folio_pending (line, place) WHERE line IS NOT NULL;
CREATE TABLE "adversity_deadlines".folio_formats (
  workflow text COLLATE "C" PRIMARY KEY, revision integer NOT NULL, shape text NOT NULL);
CREATE TABLE "adversity_deadlines".folio_obligations (
  id text COLLATE "C" PRIMARY KEY, owner text COLLATE "C" NOT NULL,
  asker text COLLATE "C", sent text, turn text COLLATE "C",
  result text, detail text, reply text COLLATE "C",
  CONSTRAINT folio_asked_whole CHECK (num_nulls(asker, sent) IN (0, 2)),
  CONSTRAINT folio_settled_whole CHECK (num_nulls(turn, result, detail) IN (0, 3)));
CREATE INDEX folio_owed ON "adversity_deadlines".folio_obligations (owner) WHERE turn IS NULL;
CREATE TABLE "adversity_deadlines".folio_deployment (
  one boolean PRIMARY KEY CHECK (one), id text NOT NULL, copy text);
CREATE TABLE "adversity_deadlines".folio_links (
  event text COLLATE "C" NOT NULL, name text COLLATE "C" NOT NULL,
  addresses text[] COLLATE "C" NOT NULL, asks boolean NOT NULL DEFAULT false,
  since bigint NOT NULL, ended bigint,
  PRIMARY KEY (event, name),
  CONSTRAINT folio_outlet_fixed CHECK (CASE event WHEN ''
    THEN cardinality(addresses) = 1 AND ended IS NULL ELSE NOT asks END));
CREATE VIEW "adversity_deadlines".folio_engine_1 AS SELECT 1 AS engine;
CREATE VIEW "adversity_deadlines".folio_revision_0 AS SELECT true AS released;
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
DROP VIEW "adversity_deadlines".folio_engine_1, "adversity_deadlines".folio_revision_0;
DO $folio$ BEGIN
  IF EXISTS (SELECT FROM "adversity_deadlines".folio_journal) OR EXISTS (SELECT FROM "adversity_deadlines".folio_erased)
    OR EXISTS (SELECT FROM "adversity_deadlines".folio_pending) OR EXISTS (SELECT FROM "adversity_deadlines".folio_links WHERE event <> '') THEN
    RAISE EXCEPTION 'the schema holds Folio receipts, pending work or subscriptions';
  END IF;
END $folio$;
DROP TABLE "adversity_deadlines".folio_instances, "adversity_deadlines".folio_pending, "adversity_deadlines".folio_journal, "adversity_deadlines".folio_formats,
  "adversity_deadlines".folio_erased, "adversity_deadlines".folio_obligations, "adversity_deadlines".folio_deployment, "adversity_deadlines".folio_links;
DROP FUNCTION "adversity_deadlines".folio_recorded();
--- migration:end
