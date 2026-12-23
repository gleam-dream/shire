--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "contracts".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
-- A month is counted from January of the year 0, so 24314 is March 2026.
CREATE TABLE contracts.tariffs (
  tariff text PRIMARY KEY,
  -- Thousandths of a cent for each kWh.
  day_price integer NOT NULL CHECK (day_price >= 0),
  night_price integer NOT NULL CHECK (night_price >= 0),
  monthly_fee integer NOT NULL CHECK (monthly_fee >= 0),
  on_sale boolean NOT NULL
);
-- A period lasts until the household's next one.
CREATE TABLE contracts.periods (
  household text NOT NULL,
  month integer NOT NULL CHECK (month BETWEEN 0 AND 119999),
  tariff text NOT NULL REFERENCES contracts.tariffs (tariff),
  CONSTRAINT one_tariff_a_month PRIMARY KEY (household, month)
);
-- The use that an offer may rest on. The amounts are nothing to a contract.
CREATE TABLE contracts.uses (
  household text NOT NULL,
  month integer NOT NULL CHECK (month BETWEEN 0 AND 119999),
  version integer NOT NULL CHECK (version > 0),
  PRIMARY KEY (household, month)
);
CREATE TABLE contracts.offers (
  household text NOT NULL,
  offer text NOT NULL,
  tariff text NOT NULL REFERENCES contracts.tariffs (tariff),
  -- What the offer's months cost under the present tariff and under this one,
  -- in cents.
  present integer NOT NULL CHECK (present >= 0),
  offered integer NOT NULL CHECK (offered >= 0),
  standing text NOT NULL,
  -- The number of the switch that the accepted offer starts.
  switch integer CHECK (switch > 0),
  PRIMARY KEY (household, offer),
  CONSTRAINT one_offer_a_switch UNIQUE (household, switch),
  CONSTRAINT offer_standing CHECK (CASE
    WHEN standing = 'accepted' THEN switch IS NOT NULL
    WHEN standing IN ('saved', 'discarded', 'expired', 'outdated') THEN switch IS NULL
    ELSE false
  END)
);
CREATE TABLE contracts.offer_months (
  household text NOT NULL,
  offer text NOT NULL,
  month integer NOT NULL CHECK (month BETWEEN 0 AND 119999),
  version integer NOT NULL CHECK (version > 0),
  PRIMARY KEY (household, offer, month),
  FOREIGN KEY (household, offer) REFERENCES contracts.offers (household, offer)
);
-- A household has one row, so it cannot have two switches at once.
CREATE TABLE contracts.switches (
  household text PRIMARY KEY,
  number integer NOT NULL,
  stage text NOT NULL,
  -- The debt.
  cents bigint,
  -- The month whose payment is late.
  overdue integer CHECK (overdue BETWEEN 0 AND 119999),
  -- The month that the tariff starts in.
  starts integer CHECK (starts BETWEEN 0 AND 119999),
  open boolean NOT NULL GENERATED ALWAYS AS
    (stage NOT IN ('active', 'withdrawn', 'outdated') AND stage NOT LIKE 'refused%') STORED,
  FOREIGN KEY (household, number) REFERENCES contracts.offers (household, switch),
  -- Each stage has the columns that it needs, and no other.
  CONSTRAINT switch_stage CHECK (CASE
    WHEN stage IN ('checking', 'checking debt') THEN cents IS NULL AND starts IS NULL
    WHEN stage = 'checking meter' THEN starts IS NULL
    WHEN stage IN ('review debt', 'refused debt')
      THEN cents IS NOT NULL AND overdue IS NULL AND starts IS NULL
    WHEN stage = 'review payment'
      THEN cents IS NULL AND overdue IS NOT NULL AND starts IS NULL
    WHEN stage IN ('undoing', 'undoing unclear', 'scheduled', 'fixed',
      'active')
      THEN cents IS NULL AND overdue IS NULL AND starts IS NOT NULL
    WHEN stage IN ('asking', 'asking withdrawn', 'unclear', 'unclear withdrawn',
      'refused meter', 'refused review', 'refused late', 'refused grid',
      'withdrawn', 'outdated')
      THEN cents IS NULL AND overdue IS NULL AND starts IS NULL
    ELSE false
  END)
);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "contracts".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE contracts.switches, contracts.offer_months, contracts.offers,
  contracts.uses, contracts.periods, contracts.tariffs;
--- migration:end
