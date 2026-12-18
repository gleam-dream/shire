CREATE TABLE "recorded_schema".shire_partitions (
  state_machine text NOT NULL,
  partition text NOT NULL,
  written bigint NOT NULL,
  turns bigint NOT NULL DEFAULT 0,
  PRIMARY KEY (state_machine, partition)
);
CREATE TABLE "recorded_schema".shire_records (
  state_machine text NOT NULL,
  partition text NOT NULL,
  id text NOT NULL,
  command text,
  answer text,
  refusal text,
  origin text,
  root text,
  depth integer,
  at timestamptz NOT NULL,
  CHECK (answer IS NULL OR refusal IS NULL),
  CHECK (command IS NOT NULL OR (answer IS NULL AND refusal IS NULL
    AND origin IS NULL)),
  CHECK ((origin IS NULL) <> (root IS NULL)),
  CHECK ((root IS NULL) = (depth IS NULL)),
  PRIMARY KEY (state_machine, partition, id)
);
CREATE TABLE "recorded_schema".shire_outbox (
  state_machine text NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  cause text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('fact', 'tell', 'ask', 'answer', 'call')),
  addressee text,
  name text,
  topic text,
  to_partition text,
  ask_seq bigint,
  outside text,
  reply text CHECK (reply IN ('answered', 'refused', 'passed-over')),
  body text NOT NULL,
  root text NOT NULL,
  depth integer NOT NULL,
  tx bigint NOT NULL DEFAULT (pg_current_xact_id()::text::bigint),
  at timestamptz NOT NULL,
  PRIMARY KEY (state_machine, partition, seq)
);
CREATE INDEX shire_outbox_commits ON "recorded_schema".shire_outbox (state_machine, tx, partition, seq);
CREATE TABLE "recorded_schema".shire_timers (
  state_machine text NOT NULL,
  partition text NOT NULL,
  signal text NOT NULL,
  due timestamptz NOT NULL,
  generation bigint NOT NULL,
  status text NOT NULL CHECK (status IN ('armed', 'disarmed', 'fired')),
  root text NOT NULL,
  depth integer NOT NULL,
  schedule text NOT NULL DEFAULT 'free' CHECK (schedule IN ('free', 'paused', 'parked', 'held')),
  ends timestamptz,
  holder text,
  CHECK ((ends IS NOT NULL) = (schedule IN ('paused', 'held'))),
  CHECK ((holder IS NOT NULL) = (schedule = 'held')),
  PRIMARY KEY (state_machine, partition, signal)
);
CREATE INDEX shire_timers_armed ON "recorded_schema".shire_timers (state_machine, due) WHERE status = 'armed' AND schedule <> 'parked';
CREATE INDEX shire_timers_ends ON "recorded_schema".shire_timers (state_machine, ends) WHERE ends IS NOT NULL;
CREATE INDEX shire_timers_parked ON "recorded_schema".shire_timers (state_machine, partition) WHERE schedule = 'parked';
CREATE TABLE "recorded_schema".shire_places (
  state_machine text NOT NULL,
  source text NOT NULL,
  partition text NOT NULL,
  next bigint NOT NULL,
  upto bigint NOT NULL,
  since timestamptz NOT NULL,
  head bigint,
  schedule text NOT NULL DEFAULT 'free' CHECK (schedule IN ('free', 'paused', 'parked', 'held')),
  ends timestamptz,
  holder text,
  CHECK ((ends IS NOT NULL) = (schedule IN ('paused', 'held'))),
  CHECK ((holder IS NOT NULL) = (schedule = 'held')),
  PRIMARY KEY (state_machine, source, partition)
);
CREATE INDEX shire_places_behind ON "recorded_schema".shire_places (state_machine, source, since, partition)
  WHERE next <= upto AND schedule <> 'parked';
CREATE INDEX shire_places_ends ON "recorded_schema".shire_places (state_machine, ends) WHERE ends IS NOT NULL;
CREATE INDEX shire_places_parked ON "recorded_schema".shire_places (state_machine, source) WHERE schedule = 'parked';
CREATE TABLE "recorded_schema".shire_marks (
  state_machine text NOT NULL,
  source text NOT NULL,
  tx bigint NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  PRIMARY KEY (state_machine, source)
);
CREATE TABLE "recorded_schema".shire_edges (
  state_machine text NOT NULL,
  source text NOT NULL,
  kind text NOT NULL,
  tx bigint NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  PRIMARY KEY (state_machine, source, kind)
);
CREATE SEQUENCE "recorded_schema".shire_track_order;
CREATE TABLE "recorded_schema".shire_tracks (
  state_machine text NOT NULL,
  work text NOT NULL,
  tries integer NOT NULL,
  counted integer NOT NULL,
  retry_at timestamptz,
  last text,
  status text NOT NULL CHECK (status IN ('open', 'parked', 'skipped')),
  detail text NOT NULL,
  recorded_at timestamptz NOT NULL,
  recorded bigint NOT NULL,
  PRIMARY KEY (state_machine, work)
);
CREATE INDEX shire_tracks_set_aside ON "recorded_schema".shire_tracks (state_machine, recorded_at, recorded) WHERE status <> 'open';
CREATE TABLE "recorded_schema".shire_documents (
  state_machine text NOT NULL,
  partition text NOT NULL,
  body text NOT NULL,
  PRIMARY KEY (state_machine, partition)
);
CREATE TABLE "recorded_schema".shire_calls (
  state_machine text NOT NULL,
  partition text NOT NULL,
  seq bigint NOT NULL,
  at timestamptz NOT NULL,
  schedule text NOT NULL DEFAULT 'free' CHECK (schedule IN ('free', 'paused', 'parked', 'held')),
  ends timestamptz,
  holder text,
  CHECK ((ends IS NOT NULL) = (schedule IN ('paused', 'held'))),
  CHECK ((holder IS NOT NULL) = (schedule = 'held')),
  begun timestamptz,
  PRIMARY KEY (state_machine, partition, seq)
);
CREATE INDEX shire_calls_pending ON "recorded_schema".shire_calls (state_machine, at, partition, seq);
CREATE INDEX shire_calls_ends ON "recorded_schema".shire_calls (state_machine, ends) WHERE ends IS NOT NULL;
CREATE INDEX shire_calls_begun ON "recorded_schema".shire_calls (state_machine, begun) WHERE begun IS NOT NULL;
CREATE INDEX shire_calls_parked ON "recorded_schema".shire_calls (state_machine, partition) WHERE schedule = 'parked';
CREATE SEQUENCE "recorded_schema".shire_owed_order;
CREATE TABLE "recorded_schema".shire_owed (
  state_machine text NOT NULL,
  partition text NOT NULL,
  id text NOT NULL,
  n bigint NOT NULL,
  command text NOT NULL,
  asked text,
  since timestamptz NOT NULL,
  PRIMARY KEY (state_machine, partition, id)
);
CREATE INDEX shire_owed_in_order ON "recorded_schema".shire_owed (state_machine, partition, n);
CREATE TABLE "recorded_schema".shire_version (
  one boolean PRIMARY KEY DEFAULT true CHECK (one),
  version integer NOT NULL
);
INSERT INTO "recorded_schema".shire_version (version) VALUES (13);
