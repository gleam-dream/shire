--- migration:up
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "billing".shire_revision_0 RENAME TO shire_revision_1;
-- Add this release's changes below.
-- Months are counted from January of the year 0, so 24314 is March 2026.
-- A household has a tariff from its first month until the next one starts.
CREATE TABLE billing.periods (
  household text NOT NULL,
  from_month integer NOT NULL CHECK (from_month BETWEEN 0 AND 119999),
  tariff text NOT NULL,
  -- Thousandths of a cent for each kWh.
  day_price integer NOT NULL CHECK (day_price >= 0),
  night_price integer NOT NULL CHECK (night_price >= 0),
  -- Cents, as all amounts below.
  monthly_fee integer NOT NULL CHECK (monthly_fee >= 0),
  CONSTRAINT periods_one_a_month PRIMARY KEY (household, from_month)
);
CREATE TYPE billing.bill_stage AS ENUM ('waiting', 'issued', 'overdue', 'disputed', 'paid');
CREATE TABLE billing.bills (
  household text NOT NULL,
  month integer NOT NULL CHECK (month BETWEEN 0 AND 119999),
  day_kwh integer NOT NULL CHECK (day_kwh >= 0),
  night_kwh integer NOT NULL CHECK (night_kwh >= 0),
  -- The highest version of the use that was heard.
  version integer NOT NULL CHECK (version > 0),
  stage billing.bill_stage NOT NULL,
  due_at timestamp,
  PRIMARY KEY (household, month),
  CONSTRAINT bills_due_if_open CHECK ((stage IN ('issued', 'overdue')) = (due_at IS NOT NULL))
);
-- The first line of a month is its bill, and the others correct it. None is
-- ever changed.
CREATE TABLE billing.lines (
  household text NOT NULL,
  month integer NOT NULL,
  number integer NOT NULL CHECK (number > 0),
  version integer NOT NULL CHECK (version > 0),
  tariff text NOT NULL,
  cents bigint NOT NULL,
  CONSTRAINT lines_number_once PRIMARY KEY (household, month, number),
  FOREIGN KEY (household, month) REFERENCES billing.bills
);
CREATE TABLE billing.payments (
  -- The bank's.
  reference text CONSTRAINT payments_reference_once PRIMARY KEY,
  household text NOT NULL,
  month integer NOT NULL,
  cents bigint NOT NULL CHECK (cents > 0),
  FOREIGN KEY (household, month) REFERENCES billing.bills
);
CREATE INDEX payments_of_bill ON billing.payments (household, month);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
ALTER VIEW "billing".shire_revision_1 RENAME TO shire_revision_0;
-- Undo them below.
DROP TABLE billing.payments, billing.lines, billing.bills, billing.periods;
DROP TYPE billing.bill_stage;
--- migration:end
