--- migration:up
-- shire:beside the code that runs now writes the same tables and does not name the new column, and the trigger counts for it
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
-- What each account owes, kept by a trigger for every writer of an invoice, and
-- the credit limit as a constraint on it. No writer of `accounts` sets
-- `open_cents`. The file fails if an account is over its limit already:
-- `src/ledger/sql/over_limit.sql` lists those.
ALTER TABLE ledger.accounts ADD COLUMN open_cents bigint NOT NULL DEFAULT 0;
CREATE FUNCTION ledger.owed(i ledger.invoices) RETURNS bigint
  LANGUAGE sql IMMUTABLE
  RETURN CASE WHEN i.status = 'open' THEN i.amount_cents - i.paid_cents ELSE 0 END;
-- Take away what the old row owed, and add what the new one owes. An invoice
-- that moves touches two accounts, which it takes in one order.
CREATE FUNCTION ledger.keep_open_total() RETURNS trigger
  LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE moved record;
BEGIN
  FOR moved IN
    SELECT account, sum(cents)::bigint AS cents
    FROM (VALUES (OLD.account_id, -ledger.owed(OLD)), (NEW.account_id, ledger.owed(NEW)))
      AS t (account, cents)
    WHERE account IS NOT NULL
    GROUP BY account HAVING sum(cents) <> 0 ORDER BY account COLLATE "C"
  LOOP
    UPDATE ledger.accounts SET open_cents = open_cents + moved.cents
    WHERE id = moved.account;
  END LOOP;
  RETURN NULL;
END $$;
-- This waits for the turns that have written an invoice, and later ones wait
-- for this file. So the sums below miss nothing.
CREATE TRIGGER keep_open_total AFTER INSERT OR UPDATE OR DELETE ON ledger.invoices
  FOR EACH ROW EXECUTE FUNCTION ledger.keep_open_total();
UPDATE ledger.accounts SET open_cents = coalesce((
  SELECT sum(ledger.owed(i)) FROM ledger.invoices i WHERE i.account_id = accounts.id), 0);
ALTER TABLE ledger.accounts
  ADD CONSTRAINT accounts_within_limit CHECK (open_cents <= limit_cents);
--- migration:down
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '4s';
SET LOCAL idle_in_transaction_session_timeout = '4s';
-- Undo them below.
DROP TRIGGER keep_open_total ON ledger.invoices;
DROP FUNCTION ledger.keep_open_total(), ledger.owed(ledger.invoices);
ALTER TABLE ledger.accounts DROP COLUMN open_cents;
--- migration:end
