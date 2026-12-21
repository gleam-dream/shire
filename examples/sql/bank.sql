-- The bank's own tables, in the schema Folio installed. `installed.tables`
-- applies this file until a migration does (phase B).
CREATE TABLE bank.accounts (
  id text PRIMARY KEY,
  balance bigint NOT NULL CHECK (balance >= 0)
);
CREATE TABLE bank.aliases (
  alias text PRIMARY KEY,
  account text NOT NULL REFERENCES bank.accounts (id)
);
