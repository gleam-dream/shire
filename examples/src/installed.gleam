//// Open a PostgreSQL store for an example.
////
//// Every example module runs in a database of its own: `example <module>` in
//// `scripts/cluster` copies a template that holds what `priv/migrations`
//// makes, and names the copy in FOLIO_DATABASE, which only `check` reads. So
//// a module starts with every context's tables, all of them empty, and needs
//// no schema name of its own.
////
//// To convert an example, with `bank.gleam` as the model:
////
//// 1. In `examples/`, write the two migrations of each context, then add its
////    tables under the marked lines of the second, and their `DROP`:
////
////        gleam run -m folio/migration -- <context>
////        gleam run -m folio/migration -- <context> 1
////
//// 2. Write each query as `src/<module>/sql/<query>.sql`, naming the schema,
////    and generate `src/<module>/sql.gleam` from the root with
////    `scripts/generate examples`. This works while the examples themselves
////    do not compile, so the queries can come first.
//// 3. In the module, fix the context's name and release, as in
////    `context.new("bank") |> context.revision(1)`, take the ports as the
////    argument of `new`, and write `postgres()` and, where the example runs
////    in memory too, `memory()`. Give a port `port.recorded` only if a
////    scenario replays its receipts.
//// 4. Open the store with `open(definition, check.connect())`. Drop
////    `runtime.migrate` and `store` below. Start each scenario with
////    `runtime.checked`; a measurement does not, because it doubles the reads.
//// 5. Read what is stored through a query of the module's own, or through
////    `runtime.data` in memory, instead of `runtime.inspect`.
//// 6. Rename the schema in the SQL of every module that opens the context. A
////    module that runs several scenarios over one context calls `emptied`
////    before each, or gives each its own keys and message IDs.
//// 7. Run it with `scripts/bench <module>`. `scripts/check` already runs it
////    with `example <module>`: that line stays as it is. A second process of
////    the same module, or a later run that needs its data, uses `again
////    <module>`, and `pg_dump` finds the data in the database `<module>`.

import folio/context
import folio/error.{type Fault}
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/result
import pog

/// Open a definition whose tables the migrations made.
pub fn open(
  definition: context.Definition(port.Postgres),
  pool: process.Name(pog.Message),
) -> runtime.Store(port.Postgres) {
  let assert Ok(store) = runtime.open(definition, pool)
  store
}

/// Empty every table of a context, Folio's and its own, so that a scenario
/// starts as a new installation does. Call it before opening the store.
pub fn emptied(pool: process.Name(pog.Message), context: String) -> Nil {
  let assert Ok(_) =
    pog.query("DO $$ BEGIN EXECUTE (
        SELECT 'TRUNCATE ' || string_agg(format('%I.%I', schemaname, tablename), ', ')
        FROM pg_tables WHERE schemaname = '" <> context <> "');
      END $$")
    |> pog.execute(pog.named_connection(pool))
  Nil
}

/// Put a few pages of receipts between message IDs that sort before "m" and
/// those that sort after it. A turn looks its ID up and then writes its
/// receipt, and while the journal is small every ID is on one page of its
/// index. PostgreSQL then sees a conflict between any two turns at once,
/// whatever their ports read, so a test of a race would pass without the read
/// it is about. Give the turns of such a race IDs on both sides. The same
/// happens on an index page of the application's own tables, if each turn
/// looks a row up there and adds one.
pub fn spread(pool: process.Name(pog.Message), context: String) -> Nil {
  let assert Ok(_) =
    pog.query("INSERT INTO " <> context <> ".folio_journal
        (id, owner, machine, command, moment, result, detail, trace)
      SELECT 'input:m' || n, '', '', '', 0, 'ok', '', 'null'
      FROM generate_series(1, 2000) AS n")
    |> pog.execute(pog.named_connection(pool))
  Nil
}

/// For the examples not converted yet: install the declared tables, then
/// open. It goes with the last of them.
pub fn store(
  definition: context.Definition(port.Postgres),
  pool: process.Name(pog.Message),
) -> Result(runtime.Store(port.Postgres), Fault) {
  use _ <- result.try(runtime.migrate(definition, pool))
  runtime.open(definition, pool)
}
