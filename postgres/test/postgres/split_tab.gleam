//// Test support: an author's own SQL storage for the tabs, over two
//// tables of its own in the state machine's schema, that loads only what a
//// command needs: whether the tab is open, from one table, for a command;
//// the total too, summed from the other, for the whole partition.

import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string
import pog
import shire/contract
import shire/storage.{type Storage, LoadFailed, SaveFailed, Storage}
import shire_conformance/support/tabs.{type Change, type Command, type Tab, Tab}
import shire_postgres as postgres

fn in(schema: postgres.Schema, table: String) -> String {
  "\"" <> postgres.schema_name(schema) <> "\"." <> table
}

/// Create the storage's two tables in `schema`.
pub fn install(pool: pog.Connection, schema: postgres.Schema) -> Nil {
  list.each(
    [
      "CREATE TABLE "
        <> in(schema, "tab_flags")
        <> " (partition text PRIMARY KEY, open boolean NOT NULL)",
      "CREATE TABLE "
        <> in(schema, "tab_amounts")
        <> " (partition text NOT NULL, n bigserial, amount bigint NOT NULL,"
        <> " PRIMARY KEY (partition, n))",
    ],
    fn(sql) {
      let assert Ok(_) = pog.query(sql) |> pog.execute(pool)
      Nil
    },
  )
}

/// The storage, over the tables in `schema`. With `forgets_closing`, its
/// save leaves out every `Closed`: a storage the check must catch.
pub fn storage(
  schema: postgres.Schema,
  forgets_closing forgets_closing: Bool,
) -> Storage(Tab, Command, Change) {
  Storage(
    runs_on: postgres.kind,
    load: fn(turn, need) {
      use conn <- result.try(
        postgres.connection(turn)
        |> result.replace_error(LoadFailed("not a Postgres turn")),
      )
      let partition = contract.partition_text(storage.partition(turn))
      use open <- result.try(
        pog.query(
          "SELECT open FROM "
          <> in(schema, "tab_flags")
          <> " WHERE partition = $1",
        )
        |> pog.parameter(pog.text(partition))
        |> pog.returning(decode.field(0, decode.bool, decode.success))
        |> pog.execute(conn)
        |> result.map(fn(returned) { returned.rows == [True] })
        |> result.map_error(fn(error) { LoadFailed(string.inspect(error)) }),
      )
      case need {
        // No command of the tabs decides on the total.
        storage.For(_) -> Ok(Tab(open:, total: 0))
        storage.Whole ->
          pog.query(
            "SELECT coalesce(sum(amount), 0)::bigint FROM "
            <> in(schema, "tab_amounts")
            <> " WHERE partition = $1",
          )
          |> pog.parameter(pog.text(partition))
          |> pog.returning(decode.field(0, decode.int, decode.success))
          |> pog.execute(conn)
          |> result.map(fn(returned) {
            Tab(open:, total: list.fold(returned.rows, 0, fn(_, sum) { sum }))
          })
          |> result.map_error(fn(error) { LoadFailed(string.inspect(error)) })
      }
    },
    save: fn(turn, changed: storage.Changed(Tab, tabs.Change)) {
      let changes = changed.changes
      use conn <- result.try(
        postgres.connection(turn)
        |> result.replace_error(SaveFailed("not a Postgres turn")),
      )
      let partition = pog.text(contract.partition_text(storage.partition(turn)))
      let flag = fn(open) {
        pog.query(
          "INSERT INTO "
          <> in(schema, "tab_flags")
          <> " (partition, open) VALUES ($1, $2)"
          <> " ON CONFLICT (partition) DO UPDATE SET open = excluded.open",
        )
        |> pog.parameter(partition)
        |> pog.parameter(pog.bool(open))
      }
      list.try_each(changes, fn(change) {
        let query = case change {
          tabs.Opened -> Ok(flag(True))
          tabs.Closed if forgets_closing -> Error(Nil)
          tabs.Closed -> Ok(flag(False))
          tabs.Added(amount) ->
            Ok(
              pog.query(
                "INSERT INTO "
                <> in(schema, "tab_amounts")
                <> " (partition, amount) VALUES ($1, $2)",
              )
              |> pog.parameter(partition)
              |> pog.parameter(pog.int(amount)),
            )
          tabs.Exploded -> Error(Nil)
        }
        case query {
          Error(Nil) -> Ok(Nil)
          Ok(query) ->
            pog.execute(query, conn)
            |> result.replace(Nil)
            |> result.map_error(fn(error) { SaveFailed(string.inspect(error)) })
        }
      })
    },
  )
}
