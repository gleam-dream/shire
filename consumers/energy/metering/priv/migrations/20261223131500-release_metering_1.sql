--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "metering".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
CREATE TYPE metering.meter_state AS ENUM ('basic', 'booked', 'ready', 'unable');
CREATE TABLE metering.meters (
  household text PRIMARY KEY,
  state metering.meter_state NOT NULL,
  visit_at timestamp,
  missed_before boolean NOT NULL,
  CONSTRAINT meters_visit_if_booked CHECK ((state = 'booked') = (visit_at IS NOT NULL)),
  CONSTRAINT meters_missed_if_booked CHECK (state = 'booked' OR NOT missed_before)
);
CREATE TYPE metering.reading_kind AS ENUM ('measured', 'estimated', 'corrected');
CREATE TABLE metering.readings (
  household text NOT NULL REFERENCES metering.meters (household),
  -- Counted from January of the year 0, so 24314 is March 2026.
  month integer NOT NULL CHECK (month BETWEEN 0 AND 119999),
  -- The four are empty until the meter is read or the use is estimated.
  day_kwh integer CHECK (day_kwh >= 0),
  night_kwh integer CHECK (night_kwh >= 0),
  kind metering.reading_kind,
  -- 1 at first, and one more with each correction.
  version integer CHECK (version > 0),
  verifying boolean NOT NULL DEFAULT false,
  PRIMARY KEY (household, month),
  CONSTRAINT readings_whole CHECK (num_nulls(day_kwh, night_kwh, kind, version) IN (0, 4)),
  CONSTRAINT readings_corrected_later CHECK ((version > 1) = (kind = 'corrected')),
  CONSTRAINT readings_known_if_verifying CHECK (version IS NOT NULL OR NOT verifying)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "metering".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE metering.readings, metering.meters;
DROP TYPE metering.meter_state, metering.reading_kind;
--- migration:end
