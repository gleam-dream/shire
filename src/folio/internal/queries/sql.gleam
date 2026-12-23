//// This module contains the code to run the sql queries defined in
//// `./src/folio/internal/queries/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/option.{type Option}
import pog

/// Queue an event under the ID that its key gives. The same event may wait there
/// already; with another text no row is written.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn announce(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: String,
  arg_5: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Queue an event under the ID that its key gives. The same event may wait there
-- already; with another text no row is written.
INSERT INTO folio_pending (id, due, machine, command, depth)
VALUES ($1, $2, $3, $4, $5)
ON CONFLICT (id) DO UPDATE SET command = excluded.command
  WHERE folio_pending.machine = excluded.machine AND folio_pending.command = excluded.command
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `ask_again` query
/// defined in `./src/folio/internal/queries/sql/ask_again.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AskAgainRow {
  AskAgainRow(result: Option(String), detail: Option(String))
}

/// What became of an obligation, for a request that comes again. If it is open
/// and nobody is to hear of it, `$2` is from now on, with the
/// digest of what they asked.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn ask_again(
  db: pog.Connection,
  id: String,
  arg_2: String,
  sent: String,
) -> Result(pog.Returned(AskAgainRow), pog.QueryError) {
  let decoder = {
    use result <- decode.field(0, decode.optional(decode.string))
    use detail <- decode.field(1, decode.optional(decode.string))
    decode.success(AskAgainRow(result:, detail:))
  }

  "-- What became of an obligation, for a request that comes again. If it is open
-- and nobody is to hear of it, `$2` is from now on, with the
-- digest of what they asked.
WITH heard AS (
  UPDATE folio_obligations SET asker = $2, sent = $3
  WHERE id = $1 AND turn IS NULL AND asker IS NULL
)
SELECT result, detail FROM folio_obligations WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(sent))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `asked` query
/// defined in `./src/folio/internal/queries/sql/asked.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AskedRow {
  AskedRow(machine: String, command: String, erased: Bool)
}

/// The message of an outlet's item, delivered or still pending. `$2` is the
/// digest of its ID.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn asked(
  db: pog.Connection,
  id: String,
  digest: String,
) -> Result(pog.Returned(AskedRow), pog.QueryError) {
  let decoder = {
    use machine <- decode.field(0, decode.string)
    use command <- decode.field(1, decode.string)
    use erased <- decode.field(2, decode.bool)
    decode.success(AskedRow(machine:, command:, erased:))
  }

  "-- The message of an outlet's item, delivered or still pending. `$2` is the
-- digest of its ID.
SELECT ''::text AS machine, ''::text AS command, true AS \"erased!\" FROM folio_erased WHERE digest = $2
UNION ALL SELECT machine, command, false FROM folio_journal
  WHERE shard = get_byte(sha256(decode(replace($1, '\\'::text, '\\\\'::text), 'escape'::text)), 0) AND id = $1
UNION ALL SELECT machine, command, false FROM folio_pending WHERE id = $1
LIMIT 1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(digest))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `backlog` query
/// defined in `./src/folio/internal/queries/sql/backlog.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BacklogRow {
  BacklogRow(pending: Int, due: Int, paused: Int, oldest: Option(Int))
}

/// Runs the `backlog` query
/// defined in `./src/folio/internal/queries/sql/backlog.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn backlog(
  db: pog.Connection,
) -> Result(pog.Returned(BacklogRow), pog.QueryError) {
  let decoder = {
    use pending <- decode.field(0, decode.int)
    use due <- decode.field(1, decode.int)
    use paused <- decode.field(2, decode.int)
    use oldest <- decode.field(3, decode.optional(decode.int))
    decode.success(BacklogRow(pending:, due:, paused:, oldest:))
  }

  "SELECT count(*) AS \"pending!\", count(*) FILTER (WHERE eligible) AS \"due!\",
  count(*) FILTER (WHERE paused) AS \"paused!\",
  min(due) FILTER (WHERE eligible) AS \"oldest?\"
FROM (
  SELECT paused, due, NOT paused AND greatest(available, due)
    <= floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint
    AND (place = 0 OR NOT EXISTS (SELECT FROM folio_pending b
      WHERE b.line = q.line AND b.place < q.place)) AS eligible
  FROM folio_pending q) p
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `before` query
/// defined in `./src/folio/internal/queries/sql/before.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BeforeRow {
  BeforeRow(id: String)
}

/// An item of the line `$1` that comes before the place `$2` in it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn before(
  db: pog.Connection,
  line: String,
  arg_2: Int,
) -> Result(pog.Returned(BeforeRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(BeforeRow(id:))
  }

  "-- An item of the line `$1` that comes before the place `$2` in it.
SELECT id FROM folio_pending WHERE line = $1 AND place < $2 ORDER BY place LIMIT 1
"
  |> pog.query
  |> pog.parameter(pog.text(line))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `cancel` query
/// defined in `./src/folio/internal/queries/sql/cancel.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn cancel(
  db: pog.Connection,
  slot: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "DELETE FROM folio_pending WHERE slot = $1
"
  |> pog.query
  |> pog.parameter(pog.text(slot))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Raise the instance's row. That fences a waiter whose snapshot predates the
/// previous holder's commit, including on another VM. The claim names the
/// receipt this turn will write, and a trigger looks for it at commit: a port that
/// commits early, before the receipt exists, fails that commit.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn claim(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Raise the instance's row. That fences a waiter whose snapshot predates the
-- previous holder's commit, including on another VM. The claim names the
-- receipt this turn will write, and a trigger looks for it at commit: a port that
-- commits early, before the receipt exists, fails that commit.
INSERT INTO folio_instances (owner, turn) VALUES ($1, $2)
ON CONFLICT (owner) DO UPDATE SET turn = excluded.turn
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Queue those copies that never were: neither waiting nor delivered, and
/// neither they nor their event (`$2`) erased since. All fall due at `$6`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn copy(
  db: pog.Connection,
  arg_1: List(String),
  arg_2: List(String),
  arg_3: List(String),
  arg_4: List(String),
  arg_5: List(Int),
  arg_6: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Queue those copies that never were: neither waiting nor delivered, and
-- neither they nor their event (`$2`) erased since. All fall due at `$6`.
INSERT INTO folio_pending (id, due, machine, command, depth)
SELECT n.id, $6, n.machine, n.command, n.depth
FROM unnest($1::text[], $2::text[], $3::text[], $4::text[], $5::integer[])
  AS n (id, event, machine, command, depth)
WHERE NOT EXISTS (SELECT FROM folio_pending p WHERE p.id = n.id)
  AND NOT EXISTS (SELECT FROM folio_journal j
    WHERE j.shard = get_byte(sha256(decode(replace(n.id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
      AND j.id = n.id)
  AND NOT EXISTS (SELECT FROM folio_erased e WHERE e.digest IN (
    encode(sha256(convert_to(n.id, 'UTF8'::name)), 'hex'::text),
    encode(sha256(convert_to(n.event, 'UTF8'::name)), 'hex'::text)))
ON CONFLICT (id) DO NOTHING
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_2))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_3))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_4))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A new identity for a copy of this name, once.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn detach(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- A new identity for a copy of this name, once.
UPDATE folio_deployment SET id = gen_random_uuid()::text, copy = $1::text
WHERE copy IS DISTINCT FROM $1::text
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `discard` query
/// defined in `./src/folio/internal/queries/sql/discard.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DiscardRow {
  DiscardRow(discarded: Int, last: Option(String))
}

/// Delete a page of the copies that wait in the queue `$1`, after the ID `$2`:
/// how many, and the last of them.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn discard(
  db: pog.Connection,
  machine: String,
  arg_2: String,
) -> Result(pog.Returned(DiscardRow), pog.QueryError) {
  let decoder = {
    use discarded <- decode.field(0, decode.int)
    use last <- decode.field(1, decode.optional(decode.string))
    decode.success(DiscardRow(discarded:, last:))
  }

  "-- Delete a page of the copies that wait in the queue `$1`, after the ID `$2`:
-- how many, and the last of them.
WITH gone AS (
  DELETE FROM folio_pending WHERE id IN (SELECT id FROM folio_pending
    WHERE machine = $1 AND id > $2 ORDER BY id LIMIT 500)
  RETURNING id)
SELECT count(*) AS \"discarded!\", max(id) AS \"last?\" FROM gone
"
  |> pog.query
  |> pog.parameter(pog.text(machine))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `due` query
/// defined in `./src/folio/internal/queries/sql/due.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DueRow {
  DueRow(
    id: String,
    due: Int,
    machine: String,
    command: String,
    slot: Option(String),
    line: Option(String),
    place: Int,
    depth: Int,
  )
}

/// Items due by `$1`. Those that follow an item in the queue are left out, unless
/// `$4`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn due(
  db: pog.Connection,
  arg_1: Int,
  arg_2: Int,
  arg_3: List(String),
  arg_4: Bool,
) -> Result(pog.Returned(DueRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use due <- decode.field(1, decode.int)
    use machine <- decode.field(2, decode.string)
    use command <- decode.field(3, decode.string)
    use slot <- decode.field(4, decode.optional(decode.string))
    use line <- decode.field(5, decode.optional(decode.string))
    use place <- decode.field(6, decode.int)
    use depth <- decode.field(7, decode.int)
    decode.success(DueRow(
      id:,
      due:,
      machine:,
      command:,
      slot:,
      line:,
      place:,
      depth:,
    ))
  }

  "-- Items due by `$1`. Those that follow an item in the queue are left out, unless
-- `$4`.
SELECT id, due, machine, command, slot, line, place, depth
FROM folio_pending p
WHERE NOT paused AND available <= $1 AND due <= $1 AND machine = ANY ($3::text[])
  AND ($4 OR place = 0 OR NOT EXISTS (SELECT FROM folio_pending b
    WHERE b.line = p.line AND b.place < p.place))
ORDER BY due, id LIMIT $2
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_3))
  |> pog.parameter(pog.bool(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `eligible` query
/// defined in `./src/folio/internal/queries/sql/eligible.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type EligibleRow {
  EligibleRow(id: String)
}

/// The item, if `take` would consume it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn eligible(
  db: pog.Connection,
  id: String,
  due: Int,
  machine: String,
  command: String,
  arg_5: List(String),
  arg_6: Int,
  depth: Int,
) -> Result(pog.Returned(EligibleRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(EligibleRow(id:))
  }

  "-- The item, if `take` would consume it.
SELECT id FROM folio_pending
WHERE id = $1 AND due = $2 AND machine = $3 AND command = $4
  AND slot IS NOT DISTINCT FROM ($5::text[])[1]
  AND depth = $7 AND NOT paused AND available <= $6
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(due))
  |> pog.parameter(pog.text(machine))
  |> pog.parameter(pog.text(command))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.int(depth))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `ending` query
/// defined in `./src/folio/internal/queries/sql/ending.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type EndingRow {
  EndingRow(ended: Option(Int))
}

/// When a subscription ended. It cannot begin again until this transaction is
/// over, and a transaction that began before it did so fails here.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn ending(
  db: pog.Connection,
  event: String,
  name: String,
) -> Result(pog.Returned(EndingRow), pog.QueryError) {
  let decoder = {
    use ended <- decode.field(0, decode.optional(decode.int))
    decode.success(EndingRow(ended:))
  }

  "-- When a subscription ended. It cannot begin again until this transaction is
-- over, and a transaction that began before it did so fails here.
SELECT ended FROM folio_links
WHERE event = $1 AND name = $2
FOR SHARE
"
  |> pog.query
  |> pog.parameter(pog.text(event))
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `erase` query
/// defined in `./src/folio/internal/queries/sql/erase.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type EraseRow {
  EraseRow(chosen: Bool)
}

/// Leave of these receipts the digest of the ID and the time it was written. Each
/// is named by all that it was judged by, since under one ID there can be another
/// by now: its ID, workflow, command and time. One that waits for something, as
/// `recorded.sql` says, is not chosen. With each goes what it owed, the receipt of
/// the reply to that, and the row of its instance if the latest turn there goes too.
/// With an answer goes the request: without the answer's digest it would have none.
/// What one of them settled for another receipt stays, and names it by the digest.
/// Each row says whether it was named here, or goes with one that was.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn erase(
  db: pog.Connection,
  arg_1: List(String),
  arg_2: List(String),
  arg_3: List(String),
  arg_4: List(Int),
  r_id: String,
) -> Result(pog.Returned(EraseRow), pog.QueryError) {
  let decoder = {
    use chosen <- decode.field(0, decode.bool)
    decode.success(EraseRow(chosen:))
  }

  "-- Leave of these receipts the digest of the ID and the time it was written. Each
-- is named by all that it was judged by, since under one ID there can be another
-- by now: its ID, workflow, command and time. One that waits for something, as
-- `recorded.sql` says, is not chosen. With each goes what it owed, the receipt of
-- the reply to that, and the row of its instance if the latest turn there goes too.
-- With an answer goes the request: without the answer's digest it would have none.
-- What one of them settled for another receipt stays, and names it by the digest.
-- Each row says whether it was named here, or goes with one that was.
WITH asking AS (SELECT name, since FROM folio_links WHERE event = '' AND asks
), chosen AS (
  SELECT j.shard, j.id
  FROM unnest($1::text[], $2::text[], $3::text[], $4::bigint[]) AS named (id, machine, command, moment)
  JOIN folio_journal j
    ON j.shard = get_byte(sha256(decode(replace(named.id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
    AND j.id = named.id AND j.machine = named.machine AND j.command = named.command
    AND j.moment = named.moment
  LEFT JOIN folio_obligations o ON o.id = j.id
  LEFT JOIN folio_pending p ON p.id = o.reply
  WHERE (o.id IS NULL OR o.turn IS NOT NULL) AND p.id IS NULL
    AND NOT EXISTS (SELECT FROM folio_pending q
      WHERE starts_with(j.id, $5) AND right(j.id, 6) = ':reply'::text
        AND q.id = substr(j.id, length($5) + 1, greatest(length(j.id) - length($5) - 6, 0))
        AND q.machine IN (SELECT name FROM asking))
    AND (NOT EXISTS (SELECT FROM asking a WHERE a.name = j.machine AND a.since <= j.moment)
      OR EXISTS (SELECT FROM folio_journal r
        WHERE r.shard = get_byte(sha256(decode(replace($5 || j.id || ':reply', '\\'::text, '\\\\'::text), 'escape'::text)), 0)
          AND r.id = $5 || j.id || ':reply')
      OR EXISTS (SELECT FROM folio_erased e
        WHERE e.digest = encode(sha256(convert_to($5 || j.id || ':reply', 'UTF8'::name)), 'hex'::text)))
), requests AS (
  SELECT r.shard, r.id
  FROM (SELECT substr(id, length($5) + 1, greatest(length(id) - length($5) - 6, 0)) AS id FROM chosen
    WHERE starts_with(id, $5) AND right(id, 6) = ':reply'::text) c
  JOIN folio_journal r
    ON r.shard = get_byte(sha256(decode(replace(c.id, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
    AND r.id = c.id AND r.machine IN (SELECT name FROM asking)
), settled AS (
  DELETE FROM folio_obligations o USING chosen WHERE o.id = chosen.id RETURNING o.reply
), replies AS (
  SELECT r.shard, r.id
  FROM settled s
  JOIN folio_journal r
    ON r.shard = get_byte(sha256(decode(replace(s.reply, '\\'::text, '\\\\'::text), 'escape'::text)), 0)
    AND r.id = s.reply
), gone AS (
  DELETE FROM folio_journal
  WHERE (shard, id) IN (SELECT shard, id FROM chosen UNION ALL SELECT shard, id FROM replies
    UNION ALL SELECT shard, id FROM requests)
  RETURNING id, owner, recorded_at,
    encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) AS digest
), instances AS (
  DELETE FROM folio_instances i USING gone
  WHERE i.owner = gone.owner
    AND i.turn = gone.id
), settling AS (
  UPDATE folio_obligations o SET turn = gone.digest
  FROM gone WHERE o.turn = gone.id AND o.id NOT IN (SELECT id FROM chosen)
)
INSERT INTO folio_erased (digest, recorded_at) SELECT digest, recorded_at FROM gone
RETURNING digest IN (
  SELECT encode(sha256(convert_to(id, 'UTF8'::name)), 'hex'::text) FROM chosen) AS \"chosen!\"
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_2))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_3))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_4))
  |> pog.parameter(pog.text(r_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `fail` query
/// defined in `./src/folio/internal/queries/sql/fail.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type FailRow {
  FailRow(paused: Bool)
}

/// Count a failure of an item that the poll at `$2` read. The third pauses it,
/// and the row returned says so. After more than `$4` turns in a chain the first
/// does.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn fail(
  db: pog.Connection,
  id: String,
  arg_2: Int,
  reason: String,
  arg_4: Int,
) -> Result(pog.Returned(FailRow), pog.QueryError) {
  let decoder = {
    use paused <- decode.field(0, decode.bool)
    decode.success(FailRow(paused:))
  }

  "-- Count a failure of an item that the poll at `$2` read. The third pauses it,
-- and the row returned says so. After more than `$4` turns in a chain the first
-- does.
UPDATE folio_pending
SET failures = failures + 1, paused = failures >= 2 OR depth > $4,
  available = tick + 100 * (1 << least(failures, 6)), reason = $3
FROM (SELECT floor(extract(epoch FROM clock_timestamp()) * 1000::numeric)::bigint AS tick) clock
WHERE id = $1 AND NOT paused AND available <= $2
RETURNING paused
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(reason))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `fix_outlet` query
/// defined in `./src/folio/internal/queries/sql/fix_outlet.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn fix_outlet(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: Bool,
  arg_4: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO folio_links (event, name, addresses, asks, since)
VALUES ('', $1, ARRAY[$2::text], $3, $4)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.bool(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Delete erased receipts of at least this age. Their IDs are new again.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn forget(
  db: pog.Connection,
  arg_1: Int,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Delete erased receipts of at least this age. Their IDs are new again.
WITH batch AS (
  SELECT digest FROM folio_erased
  WHERE recorded_at < statement_timestamp() - $1::bigint::float8 * interval '1 millisecond'
  LIMIT $2 FOR UPDATE SKIP LOCKED
)
DELETE FROM folio_erased e USING batch WHERE e.digest = batch.digest
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Whoever asked the original hears from the original.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn forget_askers(
  db: pog.Connection,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Whoever asked the original hears from the original.
UPDATE folio_obligations SET asker = NULL, sent = NULL
WHERE turn IS NULL AND asker IS NOT NULL
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `in_turn` query
/// defined in `./src/folio/internal/queries/sql/in_turn.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InTurnRow {
  InTurnRow(in_turn: Bool)
}

/// Whether this is still the turn's own transaction.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn in_turn(
  db: pog.Connection,
) -> Result(pog.Returned(InTurnRow), pog.QueryError) {
  let decoder = {
    use in_turn <- decode.field(0, decode.bool)
    decode.success(InTurnRow(in_turn:))
  }

  "-- Whether this is still the turn's own transaction.
SELECT coalesce(current_setting('folio.turn'::text, true), '') = 'on' AS \"in_turn!\"
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `latest` query
/// defined in `./src/folio/internal/queries/sql/latest.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LatestRow {
  LatestRow(
    id: String,
    owner: String,
    machine: String,
    command: String,
    moment: Int,
    result: String,
    detail: String,
    trace: String,
    sent: Option(String),
  )
}

/// The latest receipts that still have a trace, newest first.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn latest(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(LatestRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use owner <- decode.field(1, decode.string)
    use machine <- decode.field(2, decode.string)
    use command <- decode.field(3, decode.string)
    use moment <- decode.field(4, decode.int)
    use result <- decode.field(5, decode.string)
    use detail <- decode.field(6, decode.string)
    use trace <- decode.field(7, decode.string)
    use sent <- decode.field(8, decode.optional(decode.string))
    decode.success(LatestRow(
      id:,
      owner:,
      machine:,
      command:,
      moment:,
      result:,
      detail:,
      trace:,
      sent:,
    ))
  }

  "-- The latest receipts that still have a trace, newest first.
SELECT id, owner, machine, command, moment, result, detail, trace::text AS \"trace!\", sent
FROM folio_journal WHERE trace::text <> 'null'::text
ORDER BY recorded_at DESC, id DESC LIMIT $1
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `obligation` query
/// defined in `./src/folio/internal/queries/sql/obligation.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ObligationRow {
  ObligationRow(owner: String, result: Option(String), detail: Option(String))
}

/// Runs the `obligation` query
/// defined in `./src/folio/internal/queries/sql/obligation.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn obligation(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(ObligationRow), pog.QueryError) {
  let decoder = {
    use owner <- decode.field(0, decode.string)
    use result <- decode.field(1, decode.optional(decode.string))
    use detail <- decode.field(2, decode.optional(decode.string))
    decode.success(ObligationRow(owner:, result:, detail:))
  }

  "SELECT owner, result, detail FROM folio_obligations WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `outlet` query
/// defined in `./src/folio/internal/queries/sql/outlet.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OutletRow {
  OutletRow(address: String, asks: Bool)
}

/// Where the messages of an outlet go, and whether an answer comes back.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn outlet(
  db: pog.Connection,
  name: String,
) -> Result(pog.Returned(OutletRow), pog.QueryError) {
  let decoder = {
    use address <- decode.field(0, decode.string)
    use asks <- decode.field(1, decode.bool)
    decode.success(OutletRow(address:, asks:))
  }

  "-- Where the messages of an outlet go, and whether an answer comes back.
SELECT addresses[1] AS \"address!\", asks FROM folio_links WHERE event = '' AND name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Open the obligation of a turn that owes its answer. `$3` holds who is to
/// hear of its settlement, and `$4` the digest of what they asked, or nothing.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn owe(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: List(String),
  arg_4: List(String),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Open the obligation of a turn that owes its answer. `$3` holds who is to
-- hear of its settlement, and `$4` the digest of what they asked, or nothing.
INSERT INTO folio_obligations (id, owner, asker, sent)
VALUES ($1, $2, ($3::text[])[1], ($4::text[])[1])
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_3))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `poll` query
/// defined in `./src/folio/internal/queries/sql/poll.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PollRow {
  PollRow(
    id: String,
    due: Int,
    machine: String,
    command: String,
    slot: Option(String),
    line: Option(String),
    place: Int,
    depth: Int,
    tick: Int,
  )
}

/// Items due now, after the item with due time `$1` and ID `$2`, each with the
/// time of this statement. One that follows an item in the queue waits for it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn poll(
  db: pog.Connection,
  arg_1: Int,
  arg_2: String,
  arg_3: Int,
  arg_4: List(String),
) -> Result(pog.Returned(PollRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use due <- decode.field(1, decode.int)
    use machine <- decode.field(2, decode.string)
    use command <- decode.field(3, decode.string)
    use slot <- decode.field(4, decode.optional(decode.string))
    use line <- decode.field(5, decode.optional(decode.string))
    use place <- decode.field(6, decode.int)
    use depth <- decode.field(7, decode.int)
    use tick <- decode.field(8, decode.int)
    decode.success(PollRow(
      id:,
      due:,
      machine:,
      command:,
      slot:,
      line:,
      place:,
      depth:,
      tick:,
    ))
  }

  "-- Items due now, after the item with due time `$1` and ID `$2`, each with the
-- time of this statement. One that follows an item in the queue waits for it.
SELECT id, due, machine, command, slot, line, place, depth, tick AS \"tick!\"
FROM folio_pending p CROSS JOIN
  (SELECT floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint AS tick) clock
WHERE NOT paused AND available <= tick AND due <= tick AND (due, id) > ($1, $2)
  AND machine = ANY ($4::text[])
  AND (place = 0 OR NOT EXISTS (SELECT FROM folio_pending b
    WHERE b.line = p.line AND b.place < p.place))
ORDER BY due, id LIMIT $3
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Postpone an item that the poll at `$2` read, without counting a failure, and
/// keep why. The delay grows with how late the item already is.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn postpone(
  db: pog.Connection,
  id: String,
  arg_2: Int,
  reason: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Postpone an item that the poll at `$2` read, without counting a failure, and
-- keep why. The delay grows with how late the item already is.
UPDATE folio_pending
SET available = tick + least(greatest((tick - due) / 4, 100), 10000), reason = $3
FROM (SELECT floor(extract(epoch FROM clock_timestamp()) * 1000::numeric)::bigint AS tick) clock
WHERE id = $1 AND NOT paused AND available <= $2
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(reason))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `prune_traces` query
/// defined in `./src/folio/internal/queries/sql/prune_traces.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn prune_traces(
  db: pog.Connection,
  arg_1: Int,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "WITH batch AS (
  SELECT shard, id FROM folio_journal
  WHERE trace::text <> 'null'
    AND recorded_at < statement_timestamp() - $1::bigint::float8 * interval '1 millisecond'
  ORDER BY recorded_at, id LIMIT $2 FOR UPDATE SKIP LOCKED
)
UPDATE folio_journal j SET trace = 'null'::json FROM batch
WHERE j.shard = batch.shard AND j.id = batch.id
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `quarantined` query
/// defined in `./src/folio/internal/queries/sql/quarantined.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type QuarantinedRow {
  QuarantinedRow(
    id: String,
    machine: String,
    due: Int,
    failures: Int,
    reason: String,
  )
}

/// Runs the `quarantined` query
/// defined in `./src/folio/internal/queries/sql/quarantined.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn quarantined(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(QuarantinedRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use machine <- decode.field(1, decode.string)
    use due <- decode.field(2, decode.int)
    use failures <- decode.field(3, decode.int)
    use reason <- decode.field(4, decode.string)
    decode.success(QuarantinedRow(id:, machine:, due:, failures:, reason:))
  }

  "SELECT id, machine, due, failures, reason
FROM folio_pending WHERE paused ORDER BY due, id LIMIT $1
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Queue work. `$5` holds the slot and `$6` the line, or nothing: see `slot` in
/// `internal/postgres`. A slot's new deadline replaces its old one.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn queue(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: String,
  arg_5: List(String),
  arg_6: List(String),
  arg_7: Int,
  arg_8: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Queue work. `$5` holds the slot and `$6` the line, or nothing: see `slot` in
-- `internal/postgres`. A slot's new deadline replaces its old one.
INSERT INTO folio_pending (id, due, machine, command, slot, line, place, depth)
VALUES ($1, $2, $3, $4, ($5::text[])[1], ($6::text[])[1], $7, $8)
ON CONFLICT (slot) DO UPDATE
  SET id = excluded.id, due = excluded.due, machine = excluded.machine,
    command = excluded.command, depth = excluded.depth, available = 0,
    paused = false, failures = 0, reason = ''
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_5))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_6))
  |> pog.parameter(pog.int(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `queues` query
/// defined in `./src/folio/internal/queries/sql/queues.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type QueuesRow {
  QueuesRow(
    machine: String,
    pending: Int,
    late: Int,
    paused: Int,
    following: Int,
    oldest: Option(Int),
    reason: String,
    untaken: Option(Int),
  )
}

/// What is queued under each name. An item is late from its due time on, also
/// while it is postponed, or follows another item in the queue. The reason is the
/// one that the oldest of them was last postponed for, or names the item that it
/// waits for. `untaken` says since when the first item that a worker would take
/// now has been there to take.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn queues(
  db: pog.Connection,
) -> Result(pog.Returned(QueuesRow), pog.QueryError) {
  let decoder = {
    use machine <- decode.field(0, decode.string)
    use pending <- decode.field(1, decode.int)
    use late <- decode.field(2, decode.int)
    use paused <- decode.field(3, decode.int)
    use following <- decode.field(4, decode.int)
    use oldest <- decode.field(5, decode.optional(decode.int))
    use reason <- decode.field(6, decode.string)
    use untaken <- decode.field(7, decode.optional(decode.int))
    decode.success(QueuesRow(
      machine:,
      pending:,
      late:,
      paused:,
      following:,
      oldest:,
      reason:,
      untaken:,
    ))
  }

  "-- What is queued under each name. An item is late from its due time on, also
-- while it is postponed, or follows another item in the queue. The reason is the
-- one that the oldest of them was last postponed for, or names the item that it
-- waits for. `untaken` says since when the first item that a worker would take
-- now has been there to take.
SELECT machine, pending AS \"pending!\", late AS \"late!\", paused AS \"paused!\",
  following AS \"following!\", oldest AS \"oldest?\",
  coalesce((SELECT coalesce((SELECT 'waits for '::text || b.id FROM folio_pending b
      WHERE b.line = o.line AND b.place < o.place ORDER BY b.place LIMIT 1), o.reason)
    FROM folio_pending o
    WHERE o.machine = q.machine AND NOT o.paused AND o.due <= q.tick
    ORDER BY o.due, o.id LIMIT 1), ''::text) AS \"reason!\",
  (SELECT greatest(o.available, o.due) FROM folio_pending o
    WHERE o.machine = q.machine AND NOT o.paused AND greatest(o.available, o.due) <= q.tick
      AND (o.place = 0 OR NOT EXISTS (SELECT FROM folio_pending b
        WHERE b.line = o.line AND b.place < o.place))
    ORDER BY o.due, o.id LIMIT 1) AS \"untaken?\"
FROM (
  SELECT machine, tick, count(*) AS pending,
    count(*) FILTER (WHERE NOT p.paused AND due <= tick) AS late,
    count(*) FILTER (WHERE p.paused) AS paused,
    count(*) FILTER (WHERE NOT p.paused AND place > 0 AND EXISTS (SELECT FROM folio_pending b
      WHERE b.line = p.line AND b.place < p.place)) AS following,
    min(due) FILTER (WHERE NOT p.paused AND due <= tick) AS oldest
  FROM folio_pending p CROSS JOIN
    (SELECT floor(extract(epoch FROM statement_timestamp()) * 1000::numeric)::bigint AS tick) clock
  GROUP BY machine, tick) q
ORDER BY machine
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `record` query
/// defined in `./src/folio/internal/queries/sql/record.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RecordRow {
  RecordRow(commands: Int)
}

/// Write the receipt, unless the port has ended the turn's transaction:
/// `folio.turn` was set for that transaction only. Gives how many commands of
/// the transaction wrote before this one, the claim among them. `$9` holds the
/// digest of the message at its sender, or nothing.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn record(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: Int,
  arg_6: String,
  arg_7: String,
  arg_8: String,
  arg_9: List(String),
) -> Result(pog.Returned(RecordRow), pog.QueryError) {
  let decoder = {
    use commands <- decode.field(0, decode.int)
    decode.success(RecordRow(commands:))
  }

  "-- Write the receipt, unless the port has ended the turn's transaction:
-- `folio.turn` was set for that transaction only. Gives how many commands of
-- the transaction wrote before this one, the claim among them. `$9` holds the
-- digest of the message at its sender, or nothing.
INSERT INTO folio_journal (id, owner, machine, command, moment, result, detail, trace, sent)
SELECT $1, $2, $3, $4, $5, $6, $7, $8::text::json, ($9::text[])[1]
WHERE current_setting('folio.turn'::text, true) = 'on'
ON CONFLICT (shard, id) DO NOTHING
RETURNING cmin::text::bigint AS \"commands!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.text(arg_8))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_9))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `recorded` query
/// defined in `./src/folio/internal/queries/sql/recorded.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RecordedRow {
  RecordedRow(
    shard: Int,
    id: String,
    machine: String,
    command: String,
    moment: Int,
    waiting: Option(String),
  )
}

/// A page of receipts after the key `$1`, `$2`, whatever their release, each with what
/// it still waits for: itself if its answer is owed or has not come, the reply that
/// the one who asked has not taken, or the request that this one answers and whose
/// delivery is not recorded. `$3` and the ID of a request begin the ID of its
/// answer. The receipt of a reply that was taken goes with its request.
/// What an outlet delivered before its first link asked for no answer.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn recorded(
  db: pog.Connection,
  arg_1: Int,
  arg_2: String,
  r_id: String,
) -> Result(pog.Returned(RecordedRow), pog.QueryError) {
  let decoder = {
    use shard <- decode.field(0, decode.int)
    use id <- decode.field(1, decode.string)
    use machine <- decode.field(2, decode.string)
    use command <- decode.field(3, decode.string)
    use moment <- decode.field(4, decode.int)
    use waiting <- decode.field(5, decode.optional(decode.string))
    decode.success(RecordedRow(
      shard:,
      id:,
      machine:,
      command:,
      moment:,
      waiting:,
    ))
  }

  "-- A page of receipts after the key `$1`, `$2`, whatever their release, each with what
-- it still waits for: itself if its answer is owed or has not come, the reply that
-- the one who asked has not taken, or the request that this one answers and whose
-- delivery is not recorded. `$3` and the ID of a request begin the ID of its
-- answer. The receipt of a reply that was taken goes with its request.
-- What an outlet delivered before its first link asked for no answer.
WITH asking AS (SELECT name, since FROM folio_links WHERE event = '' AND asks)
SELECT j.shard, j.id, j.machine, j.command, j.moment,
  coalesce(CASE WHEN o.turn IS NULL THEN o.id ELSE p.id END, q.id,
    CASE WHEN EXISTS (SELECT FROM asking a WHERE a.name = j.machine AND a.since <= j.moment)
      AND NOT EXISTS (SELECT FROM folio_journal r
        WHERE r.shard = get_byte(sha256(decode(replace($3 || j.id || ':reply', '\\'::text, '\\\\'::text), 'escape'::text)), 0)
          AND r.id = $3 || j.id || ':reply')
      AND NOT EXISTS (SELECT FROM folio_erased e
        WHERE e.digest = encode(sha256(convert_to($3 || j.id || ':reply', 'UTF8'::name)), 'hex'::text))
    THEN j.id END) AS \"waiting?\"
FROM folio_journal j
LEFT JOIN folio_obligations o ON o.id = j.id
LEFT JOIN folio_pending p ON p.id = o.reply
LEFT JOIN folio_pending q ON starts_with(j.id, $3) AND right(j.id, 6) = ':reply'::text
  AND q.id = substr(j.id, length($3) + 1, greatest(length(j.id) - length($3) - 6, 0))
  AND q.machine IN (SELECT name FROM asking)
WHERE (j.shard, j.id) > ($1::smallint, $2) AND NOT starts_with(j.machine, 'folio_reply:'::text)
ORDER BY j.shard, j.id LIMIT 500
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(r_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Which item holds the reply to each of these obligations.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn replied(
  db: pog.Connection,
  arg_1: List(String),
  arg_2: List(String),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Which item holds the reply to each of these obligations.
UPDATE folio_obligations o SET reply = r.reply
FROM unnest($1::text[], $2::text[]) AS r (id, reply) WHERE o.id = r.id
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Write a changed subscription. `$5` holds when it ended, or nothing.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn resubscribe(
  db: pog.Connection,
  event: String,
  name: String,
  arg_3: List(String),
  arg_4: Int,
  arg_5: List(Int),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Write a changed subscription. `$5` holds when it ended, or nothing.
UPDATE folio_links SET addresses = $3::text[], since = $4, ended = ($5::bigint[])[1]
WHERE event = $1 AND name = $2
"
  |> pog.query
  |> pog.parameter(pog.text(event))
  |> pog.parameter(pog.text(name))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.array(fn(value) { pog.int(value) }, arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `resume` query
/// defined in `./src/folio/internal/queries/sql/resume.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn resume(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "UPDATE folio_pending SET paused = false, available = 0, failures = 0, depth = 0,
  reason = ''
WHERE id = $1 AND paused
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `resume_all` query
/// defined in `./src/folio/internal/queries/sql/resume_all.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ResumeAllRow {
  ResumeAllRow(resumed: Int, last: Option(String))
}

/// Resume a page of the items that are paused for the reason `$1`, after the ID
/// `$2`: how many, and the last of them.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn resume_all(
  db: pog.Connection,
  reason: String,
  arg_2: String,
) -> Result(pog.Returned(ResumeAllRow), pog.QueryError) {
  let decoder = {
    use resumed <- decode.field(0, decode.int)
    use last <- decode.field(1, decode.optional(decode.string))
    decode.success(ResumeAllRow(resumed:, last:))
  }

  "-- Resume a page of the items that are paused for the reason `$1`, after the ID
-- `$2`: how many, and the last of them.
WITH resumed AS (
  UPDATE folio_pending SET paused = false, available = 0, failures = 0, depth = 0,
    reason = ''
  WHERE id IN (SELECT id FROM folio_pending
    WHERE paused AND reason = $1 AND id > $2 ORDER BY id LIMIT 500)
  RETURNING id)
SELECT count(*) AS \"resumed!\", max(id) AS \"last?\" FROM resumed
"
  |> pog.query
  |> pog.parameter(pog.text(reason))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `settle` query
/// defined in `./src/folio/internal/queries/sql/settle.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SettleRow {
  SettleRow(id: String, asker: Option(String), sent: Option(String))
}

/// Settle what the instance owes, once: a settled row is never written again.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn settle(
  db: pog.Connection,
  owner: String,
  arg_2: String,
  arg_3: String,
  detail: String,
) -> Result(pog.Returned(SettleRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use asker <- decode.field(1, decode.optional(decode.string))
    use sent <- decode.field(2, decode.optional(decode.string))
    decode.success(SettleRow(id:, asker:, sent:))
  }

  "-- Settle what the instance owes, once: a settled row is never written again.
UPDATE folio_obligations SET turn = $2, result = $3, detail = $4
WHERE owner = $1 AND turn IS NULL
RETURNING id, asker, sent
"
  |> pog.query
  |> pog.parameter(pog.text(owner))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(detail))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `subscribe` query
/// defined in `./src/folio/internal/queries/sql/subscribe.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn subscribe(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: List(String),
  arg_4: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO folio_links (event, name, addresses, since)
VALUES ($1, $2, $3::text[], $4)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `subscriptions` query
/// defined in `./src/folio/internal/queries/sql/subscriptions.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SubscriptionsRow {
  SubscriptionsRow(
    event: String,
    name: String,
    addresses: List(String),
    since: Int,
    ended: Option(Int),
  )
}

/// The subscriptions to these events. An outlet's link has no event.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn subscriptions(
  db: pog.Connection,
  arg_1: List(String),
) -> Result(pog.Returned(SubscriptionsRow), pog.QueryError) {
  let decoder = {
    use event <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use addresses <- decode.field(2, decode.list(decode.string))
    use since <- decode.field(3, decode.int)
    use ended <- decode.field(4, decode.optional(decode.int))
    decode.success(SubscriptionsRow(event:, name:, addresses:, since:, ended:))
  }

  "-- The subscriptions to these events. An outlet's link has no event.
SELECT event, name, addresses, since, ended FROM folio_links
WHERE event = ANY ($1::text[]) ORDER BY event, name
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Consume an item, if it is still the one that was read. `$5` holds its slot,
/// or nothing. A resume sets its depth to 0, so what was read before is another.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn take(
  db: pog.Connection,
  id: String,
  due: Int,
  machine: String,
  command: String,
  arg_5: List(String),
  arg_6: Int,
  depth: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Consume an item, if it is still the one that was read. `$5` holds its slot,
-- or nothing. A resume sets its depth to 0, so what was read before is another.
DELETE FROM folio_pending
WHERE id = $1 AND due = $2 AND machine = $3 AND command = $4
  AND slot IS NOT DISTINCT FROM ($5::text[])[1]
  AND depth = $7 AND NOT paused AND available <= $6
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(due))
  |> pog.parameter(pog.text(machine))
  |> pog.parameter(pog.text(command))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.int(depth))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `touch` query
/// defined in `./src/folio/internal/queries/sql/touch.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TouchRow {
  TouchRow(commands: Int)
}

/// How many commands of the transaction wrote before this one, its claim among
/// them. Only a write has a number, so this writes the claim again, and as the
/// claim does it without a read that is tracked.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn touch(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
) -> Result(pog.Returned(TouchRow), pog.QueryError) {
  let decoder = {
    use commands <- decode.field(0, decode.int)
    decode.success(TouchRow(commands:))
  }

  "-- How many commands of the transaction wrote before this one, its claim among
-- them. Only a write has a number, so this writes the claim again, and as the
-- claim does it without a read that is tracked.
INSERT INTO folio_instances (owner, turn) VALUES ($1, $2)
ON CONFLICT (owner) DO UPDATE SET turn = excluded.turn
RETURNING cmin::text::bigint AS \"commands!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `unanswered` query
/// defined in `./src/folio/internal/queries/sql/unanswered.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UnansweredRow {
  UnansweredRow(id: String)
}

/// The requests of an outlet that were delivered and have no answer here, neither
/// the receipt of its turn nor the digest of an erased one. The ID of that turn is
/// `$4`, the request's, and `:reply`. An outlet that asks for no answer has none
/// that is missing, nor has what it delivered before its first link.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn unanswered(
  db: pog.Connection,
  j_machine: String,
  arg_2: Int,
  arg_3: Int,
  r_id: String,
) -> Result(pog.Returned(UnansweredRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UnansweredRow(id:))
  }

  "-- The requests of an outlet that were delivered and have no answer here, neither
-- the receipt of its turn nor the digest of an erased one. The ID of that turn is
-- `$4`, the request's, and `:reply`. An outlet that asks for no answer has none
-- that is missing, nor has what it delivered before its first link.
SELECT j.id FROM folio_journal j
WHERE j.shard BETWEEN $2 AND $3 AND j.machine = $1
  AND EXISTS (SELECT FROM folio_links l WHERE l.event = '' AND l.name = $1 AND l.asks
    AND l.since <= j.moment)
  AND NOT EXISTS (SELECT FROM folio_journal r
    WHERE r.shard = get_byte(sha256(decode(replace($4 || j.id || ':reply', '\\'::text, '\\\\'::text), 'escape'::text)), 0)
      AND r.id = $4 || j.id || ':reply')
  AND NOT EXISTS (SELECT FROM folio_erased e
    WHERE e.digest = encode(sha256(convert_to($4 || j.id || ':reply', 'UTF8'::name)), 'hex'::text))
ORDER BY j.shard, j.id
"
  |> pog.query
  |> pog.parameter(pog.text(j_machine))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.text(r_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Quarantine what a copy would send a second time: everything but the work of
/// the definition's own workflows. The replies that wait are the original's to
/// give too.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn withhold(
  db: pog.Connection,
  arg_1: List(String),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Quarantine what a copy would send a second time: everything but the work of
-- the definition's own workflows. The replies that wait are the original's to
-- give too.
UPDATE folio_pending SET paused = true, reason = 'copied'
WHERE machine <> ALL ($1::text[]) AND NOT paused
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `written` query
/// defined in `./src/folio/internal/queries/sql/written.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type WrittenRow {
  WrittenRow(in_turn: Bool, counted: Bool, rows: Int)
}

/// How many rows this transaction has written so far, in whatever table, by a
/// function or a cascade too, and whoever may read it. The server counts them for
/// the session, also those of a savepoint that was taken back. A lock is none.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn written(
  db: pog.Connection,
) -> Result(pog.Returned(WrittenRow), pog.QueryError) {
  let decoder = {
    use in_turn <- decode.field(0, decode.bool)
    use counted <- decode.field(1, decode.bool)
    use rows <- decode.field(2, decode.int)
    decode.success(WrittenRow(in_turn:, counted:, rows:))
  }

  "-- How many rows this transaction has written so far, in whatever table, by a
-- function or a cascade too, and whoever may read it. The server counts them for
-- the session, also those of a savepoint that was taken back. A lock is none.
SELECT coalesce(current_setting('folio.turn'::text, true), '') = 'on' AS \"in_turn!\",
  current_setting('track_counts'::text) = 'on' AS \"counted!\",
  (SELECT coalesce(sum(n_tup_ins + n_tup_upd + n_tup_del), 0)::bigint
    FROM pg_catalog.pg_stat_xact_all_tables) AS \"rows!\"
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}
