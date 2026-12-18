import gleam/list
import gleam/result
import gleam/string
import pog
import shire/contract.{type Partition}
import shire/storage.{type Storage, type Turn, SaveFailed, Storage}
import shire_postgres as postgres

/// A storage that keeps the states as `inner` does, and writes each change
/// as a row of a table of the application's, in the turn's transaction:
/// the row commits with the turn, or not at all.
pub fn with_rows(
  inner: Storage(state, command, change),
  row: fn(Partition, change) -> pog.Query(Nil),
) -> Storage(state, command, change) {
  Storage(..inner, runs_on: postgres.kind, save: fn(turn, changed) {
    use Nil <- result.try(inner.save(turn, changed))
    write_rows(turn, changed.changes, row)
  })
}

/// The storage of a listener that keeps nothing but the application's
/// rows: each change it hears written as a row, in its turn.
pub fn only_rows(
  row: fn(Partition, change) -> pog.Query(Nil),
) -> Storage(Nil, command, change) {
  storage.writes(runs_on: postgres.kind, write: fn(turn, changes) {
    write_rows(turn, changes, row)
  })
}

fn write_rows(
  turn: Turn,
  changes: List(change),
  row: fn(Partition, change) -> pog.Query(Nil),
) -> Result(Nil, storage.SaveError) {
  use conn <- result.try(
    postgres.connection(turn)
    |> result.replace_error(SaveFailed("not a Postgres turn")),
  )
  list.try_each(changes, fn(change) {
    row(storage.partition(turn), change)
    |> pog.execute(conn)
    |> result.replace(Nil)
    |> result.map_error(fn(error) { SaveFailed(string.inspect(error)) })
  })
}
