//// The engine behind the public modules: declarations, the sealed
//// definition, both stores and the turn. It imports no public module that
//// wraps it, so `context`, `workflow`, `storage`, `data` and `runtime` can
//// define the types callers construct and match, and translate to and from
//// the engine's own.

import folio/codec
import folio/error.{type Fault}
import folio/internal/coding.{type Codec}
import folio/internal/ledger
import folio/internal/memory as mem
import folio/internal/postgres as pg
import folio/internal/protocol as p
import folio/internal/rows
import folio/internal/sql
import gleam/dict
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog

/// A store held in memory.
pub type Memory

/// A store backed by PostgreSQL.
pub type Postgres

pub opaque type Root(k) {
  Root(codec: Codec(k))
}

pub opaque type Rootless {
  Rootless
}

/// Declarations register themselves: a table or address declared on a
/// builder belongs to the builder it returns.
pub opaque type Builder(root) {
  Builder(
    name: String,
    space: rows.Space,
    root: root,
    tables: List(rows.Definition),
    addresses: List(Identity),
    members: List(Member),
    invariants: List(Invariant),
  )
}

pub fn new(name: String) -> Builder(Rootless) {
  Builder(name, rows.new_space(), Rootless, [], [], [], [])
}

pub fn rooted(name: String, key: Codec(k)) -> Builder(Root(k)) {
  Builder(name, rows.new_space(), Root(key), [], [], [], [])
}

pub fn space(builder: Builder(r)) -> rows.Space {
  builder.space
}

pub fn declare(builder: Builder(r), table: rows.Definition) -> Builder(r) {
  Builder(..builder, tables: [table, ..builder.tables])
}

pub fn register(builder: Builder(r), member: Member) -> Builder(r) {
  Builder(..builder, members: [member, ..builder.members])
}

/// What a decision chose, in the engine's own terms.
pub type Choice(answer, change, refusal) {
  Chose(answer, change)
  Deferred(change)
  Declined(refusal)
}

type Identity {
  Identity(
    space: rows.Space,
    name: String,
    token: Reference,
    shape: String,
    external: Bool,
  )
}

pub opaque type Endpoint(c, a, r) {
  Endpoint(
    id: Identity,
    command: Codec(c),
    answer: Codec(a),
    reason: Codec(r),
    key: fn(c) -> Result(String, Nil),
  )
}

pub fn answer_codec(ep: Endpoint(c, a, r)) -> Codec(a) {
  ep.answer
}

pub fn refusal_codec(ep: Endpoint(c, a, r)) -> Codec(r) {
  ep.reason
}

fn endpoint(
  builder: Builder(root),
  name: String,
  shape: String,
  key: fn(c) -> Result(String, Nil),
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
  external: Bool,
) -> #(Builder(root), Endpoint(c, a, r)) {
  let signature =
    coding.pack(
      shape,
      coding.pack(
        coding.format(command),
        coding.pack(coding.format(answer), coding.format(reason)),
      ),
    )
  let id = Identity(builder.space, name, reference.new(), signature, external)
  #(
    Builder(..builder, addresses: [id, ..builder.addresses]),
    Endpoint(id, command, answer, reason, key),
  )
}

pub fn at(
  builder: Builder(Root(k)),
  name: String,
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(Root(k)), Endpoint(c, a, r)) {
  let root = builder.root.codec
  endpoint(
    builder,
    name,
    "at." <> coding.format(root),
    fn(c) { coding.verified(root, key(c)) },
    command,
    answer,
    reason,
    False,
  )
}

pub fn under(
  builder: Builder(Root(k)),
  name: String,
  part: Codec(i),
  key: fn(c) -> #(k, i),
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(Root(k)), Endpoint(c, a, r)) {
  let compound = codec.pair(builder.root.codec, part)
  endpoint(
    builder,
    name,
    "under." <> coding.format(compound),
    fn(c) { coding.verified(compound, key(c)) },
    command,
    answer,
    reason,
    False,
  )
}

pub fn apart(
  builder: Builder(root),
  name: String,
  identity: Codec(k),
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(root), Endpoint(c, a, r)) {
  endpoint(
    builder,
    name,
    "apart." <> coding.format(identity),
    fn(c) { coding.verified(identity, key(c)) },
    command,
    answer,
    reason,
    False,
  )
}

pub opaque type Effect {
  Post(
    target: Identity,
    encoded: Result(String, Nil),
    timer: Option(#(String, Int)),
  )
  Disarm(slot: String)
}

fn outgoing(to: Endpoint(c, a, r), command: c) -> Result(String, Nil) {
  use encoded <- result.try(coding.verified(to.command, command))
  use _ <- result.map(result.replace_error(owner(to, encoded), Nil))
  encoded
}

pub fn send(to: Endpoint(c, a, r), command: c) -> Effect {
  Post(to.id, outgoing(to, command), None)
}

pub fn arm(
  slot: String,
  due: Int,
  to: Endpoint(c, a, r),
  command: c,
) -> Effect {
  Post(to.id, outgoing(to, command), Some(#(slot, due)))
}

pub fn disarm(slot: String) -> Effect {
  Disarm(slot)
}

type Input {
  Input(id: String, owner: String, now: Int, body: String)
}

pub opaque type Member {
  Member(
    id: Identity,
    owner: fn(String) -> Result(String, Fault),
    prepare: fn(p.Source, Input, List(Identity)) -> Result(p.Batch, Fault),
  )
}

fn checked(c: Codec(t), value: t) -> Result(String, Fault) {
  result.replace_error(
    coding.verified(c, value),
    error.Invalid(coding.format(c)),
  )
}

/// Decode stored text, requiring the codec to write it back byte for byte.
pub fn decode(c: Codec(t), body: String) -> Result(t, Fault) {
  use value <- result.try(result.replace_error(
    coding.decode(c, body),
    error.Corrupt(coding.format(c)),
  ))
  case coding.encode(c, value) == body {
    True -> Ok(value)
    False -> Error(error.Corrupt(coding.format(c)))
  }
}

fn owner(ep: Endpoint(c, a, r), body: String) -> Result(String, Fault) {
  use c <- result.try(decode(ep.command, body))
  use key <- result.try(result.replace_error(
    ep.key(c),
    error.Invalid(ep.id.name),
  ))
  case p.bounded(key) {
    True -> Ok(ep.id.name <> ":" <> key)
    False -> Error(error.Invalid(ep.id.name))
  }
}

@external(erlang, "folio_ffi", "child_id")
fn child_id(parent: String, index: Int) -> String

fn compile_effects(
  input: Input,
  effects: List(Effect),
  known: List(Identity),
) -> Result(List(p.Action), Fault) {
  let indexed = list.index_map(effects, fn(e, i) { #(e, i) })
  use #(_, actions) <- result.map(
    list.try_fold(indexed, #([], []), fn(acc, pair) {
      let #(e, i) = pair
      let slot = case e {
        Disarm(s) | Post(_, _, Some(#(s, _))) -> Some(s)
        _ -> None
      }
      let #(slots, actions) = acc
      use next <- result.try(case slot {
        None -> Ok(slots)
        Some(s) ->
          case list.contains(slots, s), p.bounded(s) && s != "" {
            True, _ -> Error(error.DuplicateSlot(s))
            _, False -> Error(error.Invalid("deadline slot"))
            _, _ -> Ok([s, ..slots])
          }
      })
      let key = option.map(slot, fn(s) { coding.pack(input.owner, s) })
      use action <- result.map(case e {
        Disarm(s) -> Ok(p.Cancel(coding.pack(input.owner, s)))
        Post(target, body, timer) -> {
          use body <- result.try(result.replace_error(
            body,
            error.Invalid(target.name),
          ))
          let due = case timer {
            None -> input.now
            Some(#(_, due)) -> due
          }
          case list.contains(known, target), p.time_ok(due) {
            False, _ -> Error(error.Mismatch(target.name))
            _, False -> Error(error.Invalid("deadline"))
            True, True ->
              Ok(
                p.Queue(p.Work(
                  child_id(input.id, i),
                  due,
                  p.Envelope(target.name, body),
                  key,
                )),
              )
          }
        }
      })
      #(next, [action, ..actions])
    }),
  )
  list.reverse(actions)
}

/// Bind pure decide, evolve and react functions to a storage mapping. Only
/// the mapping knows the row types. A refusal cannot invoke its save
/// continuation.
pub fn define(
  ep: Endpoint(c, a, r),
  mapping: rows.Mapping(c, s, f, d),
  decide: fn(s, f, c, Int) -> Choice(a, d, r),
  evolve: fn(s, d) -> s,
  react: fn(s, d, Int) -> List(Effect),
) -> Member {
  Member(ep.id, owner(ep, _), fn(source, input, known) {
    use command <- result.try(decode(ep.command, input.body))
    use #(loaded, log) <- result.try(rows.run(
      rows.load(mapping, command),
      source,
    ))
    let apply = fn(answer, change) {
      use reply <- result.try(case answer {
        Some(a) -> result.map(checked(ep.answer, a), p.Yes)
        None -> Ok(p.Later)
      })
      let next = evolve(loaded.state, change)
      let effects = react(next, change, input.now)
      use actions <- result.try(compile_effects(input, effects, known))
      use writes <- result.map(rows.check(
        loaded.save(next, change),
        source.attempt,
      ))
      p.Batch(reply, log, writes, actions, [], None)
    }
    case decide(loaded.state, loaded.facts, command, input.now) {
      Declined(reason) -> {
        use body <- result.map(checked(ep.reason, reason))
        p.Batch(p.No(body), log, [], [], [], None)
      }
      Chose(answer, change) -> apply(Some(answer), change)
      Deferred(change) -> apply(None, change)
    }
  })
}

/// Why `build` refused a declaration, in the engine's own terms.
pub type Rejection {
  Duplicate(String)
  InvalidName(String)
  ForeignDeclaration(String)
  InvalidParent(String)
  Empty
  Unguarded(invariant: String)
  UndeclaredGuard(invariant: String, table: String)
  GuardFormat(invariant: String, table: String)
  Undefined(String)
}

/// A rule over shared rows, checked after every turn that edits a guarded
/// row, for the root that row belongs to.
pub opaque type Invariant {
  Invariant(
    name: String,
    format: String,
    guards: List(#(p.Relation, rows.Component, String)),
    check: fn(String) -> Result(rows.Read(Bool), Nil),
  )
}

pub fn invariant(
  builder: Builder(Root(k)),
  name: String,
  over: fn(k) -> rows.Read(a),
  holds: fn(a) -> Bool,
  guards: List(rows.Guard(k)),
) -> Builder(Root(k)) {
  let root = builder.root.codec
  let rule =
    Invariant(
      name,
      coding.format(root),
      list.map(guards, rows.guarded),
      fn(encoded) {
        use key <- result.map(result.replace_error(decode(root, encoded), Nil))
        rows.map(over(key), holds)
      },
    )
  Builder(..builder, invariants: [rule, ..builder.invariants])
}

pub opaque type Program {
  Program(schema: p.Schema, members: List(Member), invariants: List(Invariant))
}

fn valid_name(s: String) -> Bool {
  let chars = string.to_graphemes(s)
  let letters = string.to_graphemes("abcdefghijklmnopqrstuvwxyz")
  let others = string.to_graphemes("0123456789_")
  case chars {
    [h, ..rest] ->
      string.code_unit_size(s) <= 40
      && list.contains(letters, h)
      && !string.starts_with(s, "pg_")
      && !string.starts_with(s, "folio_")
      && s != "public"
      && s != "information_schema"
      && list.all(rest, fn(c) {
        list.contains(letters, c) || list.contains(others, c)
      })
    [] -> False
  }
}

fn names(items: List(String)) -> Result(Nil, Rejection) {
  use _ <- result.map(
    list.try_fold(items, [], fn(seen, name) {
      case valid_name(name), list.contains(seen, name) {
        False, _ -> Error(InvalidName(name))
        _, True -> Error(Duplicate(name))
        _, _ -> Ok([name, ..seen])
      }
    }),
  )
  Nil
}

fn guards_declared(
  relations: List(p.Relation),
  invariant: Invariant,
) -> Result(Nil, Rejection) {
  case invariant.guards {
    [] -> Error(Unguarded(invariant.name))
    guards ->
      list.try_each(guards, fn(guard) {
        let #(relation, _, format) = guard
        case p.known(relations, relation), format == invariant.format {
          False, _ -> Error(UndeclaredGuard(invariant.name, relation.name))
          _, False -> Error(GuardFormat(invariant.name, relation.name))
          True, True -> Ok(Nil)
        }
      })
  }
}

pub fn build(builder: Builder(root)) -> Result(Program, Rejection) {
  let members = list.reverse(builder.members)
  let invariants = list.reverse(builder.invariants)
  let addresses = list.reverse(builder.addresses)
  use _ <- result.try(names([builder.name]))
  use relations <- result.try(
    rows.describe(builder.space, list.reverse(builder.tables))
    |> result.map_error(fn(rejected) {
      case rejected {
        rows.ForeignSpace(table) -> ForeignDeclaration(table)
        rows.InvalidParent(table) -> InvalidParent(table)
      }
    }),
  )
  use _ <- result.try(names(list.map(relations, fn(r) { r.name })))
  use _ <- result.try(
    list.try_each(relations, fn(r) {
      case r.layout {
        None -> Ok(Nil)
        Some(layout) -> {
          let fields = [
            layout.key,
            ..list.map(layout.columns, fn(c) { c.name })
          ]
          let fields = case layout.group {
            Some(g) -> [g, ..fields]
            None -> fields
          }
          use _ <- result.try(names(fields))
          case
            list.find(fields, fn(name) {
              list.contains(
                ["ctid", "tableoid", "xmin", "xmax", "cmin", "cmax"],
                name,
              )
            })
          {
            Ok(name) -> Error(InvalidName(name))
            Error(_) -> Ok(Nil)
          }
        }
      }
    }),
  )
  use _ <- result.try(names(list.map(addresses, fn(a) { a.name })))
  use _ <- result.try(names(list.map(members, fn(m) { m.id.name })))
  use _ <- result.try(names(list.map(invariants, fn(i) { i.name })))
  use _ <- result.try(list.try_each(invariants, guards_declared(relations, _)))
  // A workflow over an address declared elsewhere: another context, or a
  // builder this one was not derived from.
  let foreign = list.find(members, fn(m) { !list.contains(addresses, m.id) })
  let undefined =
    list.find(addresses, fn(a) { !list.any(members, fn(m) { m.id == a }) })
  case members, foreign, undefined {
    [], _, Error(Nil) -> Error(Empty)
    _, Ok(m), _ -> Error(ForeignDeclaration(m.id.name))
    _, _, Ok(a) -> Error(Undefined(a.name))
    _, _, _ -> {
      let contracts = list.map(members, fn(m) { #(m.id.name, m.id.shape) })
      // If several links fail, all deployments must select the same
      // refusal even when modules registered in a different order.
      let ordered =
        list.sort(relations, fn(a, b) { string.compare(a.name, b.name) })
      Ok(Program(
        p.Schema(builder.name, ordered, contracts),
        members,
        invariants,
      ))
    }
  }
}

// A memory store carries its own clock; PostgreSQL stamps each turn.
type Database {
  Snapshot(mem.State, clock: Int)
  Pool(pog.Connection)
}

pub opaque type Store(mode) {
  Store(
    program: Program,
    db: Database,
    lineage: Reference,
    sinks: dict.Dict(String, Sink),
  )
}

/// A memory store starts at time 0. Move its clock with `set_time`.
pub fn memory(program: Program) -> Store(Memory) {
  Store(program, Snapshot(mem.empty(), 0), reference.new(), dict.new())
}

/// Set a memory store's clock. Time never runs backwards: an earlier time
/// than the store's clock, or one outside 0..2^63-1, is `Invalid("time")`.
/// A PostgreSQL store has no settable clock; the database stamps each turn.
pub fn set_time(
  store: Store(Memory),
  now: Int,
) -> Result(Store(Memory), Fault) {
  case store.db {
    Snapshot(state, clock) if now >= clock ->
      case p.time_ok(now) {
        True -> Ok(Store(..store, db: Snapshot(state, now)))
        False -> Error(error.Invalid("time"))
      }
    _ -> Error(error.Invalid("time"))
  }
}

/// The store's time: a memory store's clock, or the database clock in Unix
/// milliseconds.
pub fn now(store: Store(mode)) -> Result(Int, Fault) {
  case store.db {
    Snapshot(_, clock) -> Ok(clock)
    Pool(pool) ->
      sql.stamped(pool, store.program.schema, fn(_, now) { Ok(now) })
  }
}

pub opaque type Ticket {
  Ticket(context: String, lineage: Reference, work: p.Work)
}

pub fn due(ticket: Ticket) -> Int {
  ticket.work.due
}

pub fn destination(ticket: Ticket) -> String {
  ticket.work.message.target
}

pub fn work_id(ticket: Ticket) -> String {
  ticket.work.id
}

/// The workflow instance a ticket is addressed to, or an error when its
/// destination or payload cannot be read. Runs the command's decoder and
/// key function, which can raise.
pub fn instance_of(store: Store(mode), ticket: Ticket) -> Result(String, Nil) {
  use member <- result.try(
    resolve(store.program, ticket.work.message.target)
    |> result.replace_error(Nil),
  )
  member.owner(ticket.work.message.body) |> result.replace_error(Nil)
}

/// Return a bounded page, oldest due time first. A ticket is tied to
/// this open store. Fetch again after reopening a persistent store.
pub fn ready(store: Store(mode), limit: Int) -> Result(List(Ticket), Fault) {
  case limit > 0 && limit <= 1000 {
    False -> Error(error.Invalid("ready"))
    True -> {
      use rows <- result.map(case store.db {
        Snapshot(state, clock) -> Ok(mem.due(state, clock, limit, -1, ""))
        Pool(pool) ->
          sql.stamped(pool, store.program.schema, fn(tx, now) {
            pg.due(tx, machines(store.program), now, limit, -1, "")
          })
      })
      list.map(rows, Ticket(store.program.schema.name, store.lineage, _))
    }
  }
}

/// Pending work due at any time, oldest first: what a schedule can reach by
/// advancing a memory store's clock, or what a test can try to deliver
/// early. Paused PostgreSQL work is left out.
pub fn upcoming(store: Store(mode), limit: Int) -> Result(List(Ticket), Fault) {
  let end = 9_223_372_036_854_775_807
  use rows <- result.map(case store.db {
    Snapshot(state, _) -> Ok(mem.due(state, end, limit, -1, ""))
    Pool(pool) ->
      sql.serial(pool, store.program.schema, pg.due(
        _,
        machines(store.program),
        end,
        limit,
        -1,
        "",
      ))
  })
  list.map(rows, Ticket(store.program.schema.name, store.lineage, _))
}

pub fn inspect(store: Store(mode), read: rows.Read(a)) -> Result(a, Fault) {
  let run = fn(lookup) {
    use #(value, _) <- result.map(rows.run(
      read,
      p.Source(reference.new(), store.program.schema.relations, lookup),
    ))
    value
  }
  case store.db {
    Snapshot(state, _) -> run(mem.lookup(state, _))
    Pool(pool) ->
      sql.serial(pool, store.program.schema, fn(tx) {
        run(pg.lookup(tx, store.program.schema, _))
      })
  }
}

fn machines(program: Program) -> List(String) {
  list.map(program.schema.contracts, fn(contract) { contract.0 })
}

fn resolve(program: Program, name: String) -> Result(Member, Fault) {
  list.find(program.members, fn(m) { m.id.name == name })
  |> result.replace_error(error.Mismatch(name))
}

fn attempt(
  program: Program,
  member: Member,
  dispatch: p.Dispatch,
  session: p.Session,
) -> Result(p.Attempt, Fault) {
  use previous <- result.try(session.receipt(dispatch.id))
  case previous {
    Some(e) if e.message != dispatch.command || e.owner != dispatch.owner ->
      Error(error.ReusedId)
    Some(e) -> Ok(p.Replay(e))
    None -> {
      use _ <- result.try(case dispatch.source {
        None -> Ok(Nil)
        Some(w) -> session.take(w)
      })
      let source =
        p.Source(reference.new(), program.schema.relations, session.lookup)
      let input =
        Input(dispatch.id, dispatch.owner, session.now, dispatch.command.body)
      use batch <- result.try(member.prepare(
        source,
        input,
        list.map(program.members, fn(m) { m.id }),
      ))
      use check <- result.map(guard(program, batch.writes))
      p.Commit(
        p.Entry(
          dispatch.id,
          dispatch.owner,
          dispatch.command,
          session.now,
          batch,
        ),
        check,
      )
    }
  }
}

// The roots each invariant must be checked for: every distinct key or group
// of an edited row in a guarded table. A root that does not decode is a
// fault. No edit to a guarded row means no check, and no extra query.
fn guard(
  program: Program,
  writes: List(p.Edit),
) -> Result(Option(p.Check), Fault) {
  use pending <- result.map(
    list.try_map(program.invariants, fn(invariant) {
      let roots =
        list.filter_map(writes, fn(edit) {
          list.find_map(invariant.guards, fn(guard) {
            case guard {
              #(relation, rows.ByKey, _) if relation.name == edit.row.table ->
                Ok(#(edit.row.item, relation.name))
              #(relation, rows.ByGroup, _) if relation.name == edit.row.table ->
                Ok(#(edit.row.group, relation.name))
              _ -> Error(Nil)
            }
          })
        })
        // A root reached through two guarded tables is checked once.
        |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
        |> list.fold([], fn(seen, root) {
          case seen {
            [#(previous, _), ..] if previous == root.0 -> seen
            _ -> [root, ..seen]
          }
        })
        |> list.reverse
      list.try_map(roots, fn(root) {
        let #(encoded, table) = root
        use read <- result.map(result.replace_error(
          invariant.check(encoded),
          error.Invalid(table),
        ))
        #(invariant.name, encoded, read)
      })
    }),
  )
  case list.flatten(pending) {
    [] -> None
    checks -> Some(verdict(checks, program.schema.relations, _))
  }
}

// Declaration order, then root order. The first failure ends the check.
fn verdict(
  checks: List(#(String, String, rows.Read(Bool))),
  relations: List(p.Relation),
  lookup: fn(p.Query) -> Result(p.Rows, Fault),
) -> Result(p.Verdict, Fault) {
  let source = p.Source(reference.new(), relations, lookup)
  list.try_fold(checks, p.Verdict([], None), fn(acc, check) {
    let #(name, _, read) = check
    case acc.breach {
      Some(_) -> Ok(acc)
      None -> {
        use #(holds, observed) <- result.map(rows.run(read, source))
        let breach = case holds {
          True -> None
          False -> Some(name)
        }
        p.Verdict(list.append(acc.observations, observed), breach)
      }
    }
  })
}

fn execute(
  store: Store(mode),
  member: Member,
  id: String,
  message: p.Envelope,
  source: Option(p.Work),
) -> Result(#(Store(mode), p.Saved), Fault) {
  use owner <- result.try(member.owner(message.body))
  let dispatch = p.Dispatch(id, owner, message, source)
  let run = attempt(store.program, member, dispatch, _)
  case store.db {
    Pool(pool) -> {
      use e <- result.map(pg.transact(pool, store.program.schema, dispatch, run))
      #(store, e)
    }
    Snapshot(state, clock) -> {
      use #(state, entry) <- result.map(mem.transact(
        state,
        store.program.schema,
        dispatch,
        clock,
        run,
      ))
      #(Store(..store, db: Snapshot(state, clock)), entry)
    }
  }
}

/// Idempotency is scoped to the whole context. The same ID with a different
/// command or destination fails even if the two endpoints share a key.
/// Returns the recorded turn; its reply holds the answer or refusal as the
/// endpoint's encoded text.
pub fn submit(
  store: Store(mode),
  id: String,
  ep: Endpoint(c, a, r),
  command: c,
) -> Result(#(Store(mode), p.Saved), Fault) {
  use m <- result.try(resolve(store.program, ep.id.name))
  case m.id == ep.id, id != "" && p.bounded(id) {
    False, _ -> Error(error.Mismatch(ep.id.name))
    _, False -> Error(error.Invalid("message id"))
    True, True -> {
      use body <- result.try(checked(ep.command, command))
      execute(store, m, "input:" <> id, p.Envelope(ep.id.name, body), None)
    }
  }
}

/// Consuming a queued message is part of its receiver's turn. Redelivery
/// of an already committed ticket reuses its receipt and returns the
/// turn recorded first.
pub fn deliver(
  store: Store(mode),
  ticket: Ticket,
) -> Result(#(Store(mode), p.Saved), Fault) {
  let work = ticket.work
  // PostgreSQL refuses early work against the stamped time in the turn.
  let early = case store.db {
    Snapshot(_, clock) -> clock < work.due
    Pool(_) -> False
  }
  case ticket.lineage == store.lineage, early {
    False, _ -> Error(error.Mismatch(ticket.context))
    _, True -> Error(error.TooEarly)
    True, False -> {
      use m <- result.try(resolve(store.program, work.message.target))
      use _ <- result.try(case m.id.external {
        False -> Ok(Nil)
        True -> forward(store, work)
      })
      execute(store, m, work.id, work.message, Some(work))
    }
  }
}

/// How a recorded turn compares with the current rules.
pub type Replayed {
  Same
  Different
  Broken(table: String)
  /// The turn was refused, and its record does not keep the proposal the
  /// refusal discarded, so the current decision cannot be compared with it.
  InsufficientEvidence
  Missing
}

fn find_record(
  store: Store(mode),
  id: String,
) -> Result(Option(p.Saved), Fault) {
  case store.db {
    Snapshot(s, _) -> Ok(mem.entry(s, id))
    Pool(pool) -> sql.serial(pool, store.program.schema, pg.receipt(_, id))
  }
}

/// The recorded turn of a submission, by its message ID.
pub fn audit(store: Store(mode), id: String) -> Result(Option(p.Saved), Fault) {
  find_record(store, "input:" <> id)
}

/// The recorded turn that consumed a work item, by its work ID.
pub fn audit_delivery(
  store: Store(mode),
  id: String,
) -> Result(Option(p.Saved), Fault) {
  case string.starts_with(id, "work:") {
    False -> Ok(None)
    True -> find_record(store, id)
  }
}

/// Compare the current rules with the recorded turn. No live domain row
/// is read, and no effects are delivered.
pub fn replay(store: Store(mode), id: String) -> Result(Replayed, Fault) {
  check_record(store, "input:" <> id)
}

pub fn replay_delivery(
  store: Store(mode),
  ticket: Ticket,
) -> Result(Replayed, Fault) {
  case store.lineage == ticket.lineage {
    True -> check_record(store, ticket.work.id)
    False -> Error(error.Mismatch(ticket.context))
  }
}

fn check_record(store: Store(mode), id: String) -> Result(Replayed, Fault) {
  use stored <- result.try(find_record(store, id))
  case stored {
    None -> Ok(Missing)
    Some(e) if e.trace == "null" -> Error(error.TraceExpired)
    Some(e) -> reproduce(store.program, e)
  }
}

fn recorded(
  observed: List(p.Observation),
) -> fn(p.Query) -> Result(p.Rows, Fault) {
  fn(q) {
    use observation <- result.map(
      list.find(observed, fn(o) { o.query == q })
      |> result.replace_error(error.Mismatch("recorded reads")),
    )
    observation.rows
  }
}

// The decision answers from the recorded reads. A refused turn is compared
// only through the proposal its record kept: without it, a changed decision
// could match the recorded refusal.
fn reproduce(program: Program, e: p.Saved) -> Result(Replayed, Fault) {
  use kept <- result.try(case e.reply {
    p.BrokenReference(_) | p.Breached(_) -> ledger.evidence(e.trace)
    _ -> Ok(True)
  })
  case kept {
    False -> Ok(InsufficientEvidence)
    True ->
      case decide_again(program, e) {
        Ok(replayed) -> Ok(replayed)
        Error(error.Mismatch(_)) -> Ok(Different)
        Error(fault) -> Error(fault)
      }
  }
}

fn decide_again(program: Program, e: p.Saved) -> Result(Replayed, Fault) {
  use member <- result.try(resolve(program, e.message.target))
  use observed <- result.try(ledger.reads(e.trace))
  use checked <- result.try(ledger.checks(e.trace))
  let source =
    p.Source(reference.new(), program.schema.relations, recorded(observed))
  use owner <- result.try(member.owner(e.message.body))
  let input = Input(e.id, owner, e.time, e.message.body)
  use batch <- result.try(member.prepare(
    source,
    input,
    list.map(program.members, fn(m) { m.id }),
  ))
  let entry = p.Entry(e.id, owner, e.message, e.time, batch)
  let matches = fn(candidate) { ledger.save(candidate) == e }
  // Compare the current proposal with the record before any post-write
  // observation is used: assume the recorded outcome, and the record
  // matches only if the decision made the same reads and the same
  // proposal (answer, writes and effects), so the recorded observations
  // describe the image this proposal would produce.
  let assumed = case e.reply {
    p.BrokenReference(table) -> p.blocked(entry, table)
    p.Breached(name) -> p.conclude(entry, p.Verdict(checked, Some(name)))
    _ -> p.conclude(entry, p.Verdict(checked, None))
  }
  case matches(assumed), e.reply {
    False, _ -> Ok(Different)
    // Replay checks no foreign key: it reports the recorded refusal for
    // the same proposal on the same recorded reads.
    True, p.BrokenReference(table) -> Ok(Broken(table))
    // The current invariants answer from those observations.
    True, _ -> {
      use check <- result.try(guard(program, batch.writes))
      use concluded <- result.map(case check {
        None -> Ok(entry)
        Some(check) ->
          result.map(check(recorded(checked)), p.conclude(entry, _))
      })
      case matches(concluded) {
        True -> Same
        False -> Different
      }
    }
  }
}

pub fn migrate(
  program: Program,
  name: process.Name(pog.Message),
) -> Result(Nil, Fault) {
  sql.install(pog.named_connection(name), program.schema)
}

pub fn open(
  program: Program,
  name: process.Name(pog.Message),
) -> Result(Store(Postgres), Fault) {
  let pool = pog.named_connection(name)
  use _ <- result.map(sql.verify(pool, program.schema))
  Store(program, Pool(pool), reference.new(), dict.new())
}

pub fn database(
  store: Store(Postgres),
  run: fn(sql.Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  case store.db {
    Pool(pool) -> sql.serial(pool, store.program.schema, run)
    Snapshot(_, _) -> Error(error.Mismatch("postgres"))
  }
}

pub opaque type Outlet(c) {
  Outlet(ep: Endpoint(c, Nil, Nil))
}

type Sink =
  fn(String, String, Int) -> Result(Nil, Fault)

/// Declare an outlet and register the turn that forwards to it.
pub fn outlet(
  builder: Builder(r),
  name: String,
  command: Codec(c),
) -> #(Builder(r), Outlet(c)) {
  let #(builder, ep) =
    endpoint(
      builder,
      name,
      "outlet",
      fn(_) { Ok("") },
      command,
      coding.unit,
      coding.unit,
      True,
    )
  let outlet = Outlet(ep)
  #(register(builder, route(outlet)), outlet)
}

pub fn publish(outlet: Outlet(c), command: c) -> Effect {
  send(outlet.ep, command)
}

fn route(outlet: Outlet(c)) -> Member {
  let ep = outlet.ep
  Member(ep.id, owner(ep, _), fn(_, _, _) {
    Ok(p.Batch(p.Yes(""), [], [], [], [], None))
  })
}

pub fn connect(
  store: Store(Postgres),
  outlet: Outlet(c),
  receiver: fn(String, c, Int) -> Result(Nil, error.Declined),
) -> Result(Store(Postgres), Fault) {
  let ep = outlet.ep
  use member <- result.try(resolve(store.program, ep.id.name))
  case member.id == ep.id && !dict.has_key(store.sinks, ep.id.name) {
    False -> Error(error.Mismatch(ep.id.name))
    True -> {
      let forward = fn(id, body, time) {
        use command <- result.try(decode(ep.command, body))
        // The receiver's answer stays its own: the worker never reads it
        // as a fault of this context.
        receiver(id, command, time)
        |> result.map_error(error.Unacknowledged)
      }
      Ok(Store(..store, sinks: dict.insert(store.sinks, ep.id.name, forward)))
    }
  }
}

pub fn connected(store: Store(Postgres)) -> Bool {
  list.all(store.program.members, fn(m) {
    !m.id.external || dict.has_key(store.sinks, m.id.name)
  })
}

/// How long a receiver may take. A call still running then is killed and
/// treated as `Uncertain`: its late answer is never read, and the item is
/// postponed and offered again under the same ID.
const receiver_ms = 5000

@external(erlang, "folio_poller", "call_within")
fn call_within(
  work: fn() -> Result(Nil, Fault),
  ms: Int,
) -> Result(Result(Nil, Fault), Nil)

fn forward(store: Store(mode), work: p.Work) -> Result(Nil, Fault) {
  let name = work.message.target
  case store.db, dict.get(store.sinks, name) {
    Pool(pool), Ok(send) -> {
      let schema = store.program.schema
      use #(pending, now) <- result.try(
        sql.stamped(pool, schema, fn(tx, now) {
          use pending <- result.map(pg.eligible(tx, work, now))
          #(pending, now)
        }),
      )
      case pending, now < work.due {
        _, True -> Error(error.TooEarly)
        True, False -> {
          let id = "folio:" <> schema.name <> ":" <> work.id
          case
            call_within(fn() { send(id, work.message.body, now) }, receiver_ms)
          {
            Ok(answer) -> answer
            // The call may have acted: the next attempt uses the same ID.
            Error(Nil) -> Error(error.Uncertain)
          }
        }
        False, False -> {
          use record <- result.try(find_record(store, work.id))
          case record {
            Some(r) if r.message == work.message -> Ok(Nil)
            _ -> Error(error.Obsolete)
          }
        }
      }
    }
    _, _ -> Error(error.Unbound(name))
  }
}

pub fn poll(
  store: Store(Postgres),
  limit: Int,
  cursor: Option(Ticket),
) -> Result(List(#(Int, Ticket)), Fault) {
  let #(after, id) = case cursor {
    None -> #(-1, "")
    Some(t) -> #(t.work.due, t.work.id)
  }
  use tx <- database(store)
  use rows <- result.map(pg.poll(tx, machines(store.program), limit, after, id))
  list.map(rows, fn(pair) {
    #(pair.0, Ticket(store.program.schema.name, store.lineage, pair.1))
  })
}
