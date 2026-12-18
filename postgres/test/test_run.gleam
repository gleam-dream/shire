//// A run on the test database owns what it makes there. A run is one VM:
//// the whole test suite, a bench, a chaos run. It holds a tag no other
//// run holds, as a session advisory lock on a connection of its own that
//// it keeps until the VM stops, and every schema it makes is named after
//// that tag (`prefix`). At its start a run sweeps the schemas of every
//// tag no session holds, what runs that were interrupted left, and at its
//// end it drops its own. A run killed outright loses its connection and
//// so its lock: the next run sweeps what it left, and never what a live
//// run holds.

import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import pog

/// The first key of the two-key advisory locks the tags are held by: the
/// backend's own advisory locks take the one-key form, which never meets
/// the two-key one.
const class = 7_354_117

/// The largest tag: a tag is the second key, a positive 32-bit integer.
const most = 2_147_483_647

/// A tag no other session holds, now held on `lock` until its session
/// ends or `release`.
pub fn hold_any(lock: pog.Connection) -> Int {
  let tag = 1 + int.random(most - 1)
  case try_hold(lock, tag) {
    True -> tag
    False -> hold_any(lock)
  }
}

fn try_hold(lock: pog.Connection, tag: Int) -> Bool {
  let assert Ok(returned) =
    pog.query("SELECT pg_try_advisory_lock($1, $2)")
    |> pog.parameter(pog.int(class))
    |> pog.parameter(pog.int(tag))
    |> pog.returning(decode.field(0, decode.bool, decode.success))
    |> pog.execute(lock)
  returned.rows == [True]
}

/// Let go of a tag `hold_any` took on `lock`.
pub fn release(lock: pog.Connection, tag: Int) -> Nil {
  let assert Ok(_) =
    pog.query("SELECT pg_advisory_unlock($1, $2)")
    |> pog.parameter(pog.int(class))
    |> pog.parameter(pog.int(tag))
    |> pog.execute(lock)
  Nil
}

/// How every schema of the run tagged `tag` begins.
pub fn prefix(tag: Int) -> String {
  "t" <> string.lowercase(int.to_base36(tag)) <> "_"
}

/// The tag a schema is named after, if it is named as `prefix` names.
pub fn tag_of(schema: String) -> Result(Int, Nil) {
  use #(head, _) <- result.try(string.split_once(schema, "_"))
  use tag <- result.try(case head {
    "t" <> tag -> int.base_parse(tag, 36)
    _ -> Error(Nil)
  })
  case tag > 0 && tag <= most && string.starts_with(schema, prefix(tag)) {
    True -> Ok(tag)
    False -> Error(Nil)
  }
}

/// Drop the schemas of every tag but `own` that no session holds, each
/// tag held on `lock` while its schemas are dropped through `pool`:
/// how many were dropped.
pub fn sweep(
  lock lock: pog.Connection,
  pool pool: pog.Connection,
  own own: Int,
) -> Int {
  schemas(
    pool,
    "SELECT nspname FROM pg_namespace WHERE nspname ~ '^t[0-9a-z]+_'",
  )
  |> list.filter_map(fn(schema) {
    tag_of(schema) |> result.map(fn(tag) { #(tag, schema) })
  })
  |> list.group(fn(one) { one.0 })
  |> dict.to_list
  |> list.filter(fn(one) { one.0 != own })
  |> list.map(fn(one) {
    let #(tag, found) = one
    case try_hold(lock, tag) {
      False -> 0
      True -> {
        let dropped = drop(pool, list.map(found, fn(one) { one.1 }))
        release(lock, tag)
        dropped
      }
    }
  })
  |> int.sum
}

/// Drop every schema of the run tagged `tag`: how many were dropped, and
/// how many were left (a schema whose lock was not given in time).
pub fn drop_own(pool: pog.Connection, tag: Int) -> #(Int, Int) {
  let own = fn() {
    pog.query("SELECT nspname FROM pg_namespace WHERE starts_with(nspname, $1)")
    |> pog.parameter(pog.text(prefix(tag)))
  }
  let found = schemas_of(pool, own())
  let dropped = drop(pool, found)
  #(dropped, list.length(found) - dropped)
}

/// The catalogs dropping schemas leaves dead rows in.
const catalogs =
  "pg_catalog.pg_attribute, pg_catalog.pg_depend, pg_catalog.pg_class, pg_catalog.pg_constraint, pg_catalog.pg_type, pg_catalog.pg_index, pg_catalog.pg_attrdef"

/// Give back the space the dead rows of dropped schemas hold in the
/// catalogs, through `lock`, the connection holding the run's tag. When
/// no other run holds a tag the catalogs are rewritten (`VACUUM FULL`),
/// which locks them while it runs, for a second or so; otherwise their
/// dead rows are only marked free, which locks nothing. Whether they were
/// rewritten.
pub fn compact(lock: pog.Connection) -> Bool {
  let assert Ok(returned) =
    pog.query(
      "SELECT count(*)::int FROM pg_locks WHERE locktype = 'advisory'
       AND classid::bigint = $1 AND objsubid = 2 AND pid <> pg_backend_pid()",
    )
    |> pog.parameter(pog.int(class))
    |> pog.returning(decode.field(0, decode.int, decode.success))
    |> pog.execute(lock)
  let alone = returned.rows == [0]
  let _ = pog.query("SET lock_timeout = '5s'") |> pog.execute(lock)
  let vacuum = case alone {
    True -> "VACUUM FULL "
    False -> "VACUUM "
  }
  case pog.query(vacuum <> catalogs) |> pog.execute(lock) {
    Ok(_) -> alone
    Error(_) -> False
  }
}

fn schemas(pool: pog.Connection, sql: String) -> List(String) {
  schemas_of(pool, pog.query(sql))
}

fn schemas_of(pool: pog.Connection, query: pog.Query(a)) -> List(String) {
  let assert Ok(returned) =
    query
    |> pog.returning(decode.field(0, decode.string, decode.success))
    |> pog.execute(pool)
  returned.rows
}

/// Drop `schemas`, a batch of them a statement, four statements at a
/// time: how many were dropped. A batch that cannot take its locks in
/// time is left, for a later sweep.
fn drop(pool: pog.Connection, schemas: List(String)) -> Int {
  let done = process.new_subject()
  let batches = list.sized_chunk(schemas, 25)
  let numbered = list.index_map(batches, fn(batch, i) { #(i % 4, batch) })
  let lanes =
    list.map([0, 1, 2, 3], fn(lane) {
      list.filter_map(numbered, fn(one) {
        case one.0 == lane {
          True -> Ok(one.1)
          False -> Error(Nil)
        }
      })
    })
  list.each(lanes, fn(lane) {
    process.spawn(fn() {
      process.send(
        done,
        list.fold(lane, 0, fn(n, batch) { n + batch_drop(pool, batch) }),
      )
    })
  })
  list.fold(lanes, 0, fn(n, _) {
    let assert Ok(dropped) = process.receive(done, 600_000)
    n + dropped
  })
}

fn batch_drop(pool: pog.Connection, batch: List(String)) -> Int {
  let names = list.map(batch, fn(schema) { "\"" <> schema <> "\"" })
  let dropped =
    pog.transaction(pool, fn(conn) {
      use _ <- result.try(
        pog.query("SET LOCAL lock_timeout = '5s'") |> pog.execute(conn),
      )
      pog.query(
        "DROP SCHEMA IF EXISTS " <> string.join(names, ", ") <> " CASCADE",
      )
      |> pog.execute(conn)
    })
  case dropped {
    Ok(_) -> list.length(batch)
    Error(_) -> 0
  }
}
