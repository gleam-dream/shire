//// Compose typed endpoints and pure rules into one transactional context.

import folio/codec.{type Codec}
import folio/data
import folio/error.{type Fault}
import folio/internal/ledger
import folio/internal/memory as mem
import folio/internal/postgres as pg
import folio/internal/protocol as p
import folio/internal/sql
import folio/mapping
import gleam/dict
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog

pub opaque type Context(root) {
  Context(name: String, space: data.Space, root: root)
}

pub opaque type Root(k) {
  Root(codec: Codec(k))
}

pub opaque type Independent {
  Independent
}

pub fn rooted(name: String, key: Codec(k)) -> Context(Root(k)) {
  Context(name, data.new_space(), Root(key))
}

pub fn rootless(name: String) -> Context(Independent) {
  Context(name, data.new_space(), Independent)
}

pub fn space(ctx: Context(a)) -> data.Space {
  ctx.space
}

pub type Decision(change, answer, reason) {
  Accept(answer, change)
  Owe(change)
  Refuse(reason)
}

pub type Outcome(answer, reason) {
  Accepted(answer)
  Owed
  Refused(reason)
  ReferenceViolation(table: String)
  /// A context invariant failed on the turn's post-write image. Like a
  /// broken reference, the domain edits and effects were discarded, the
  /// incoming work was consumed and the receipt records the name.
  InvariantViolation(invariant: String)
}

pub opaque type Rule(c, s, f, d, a, r) {
  Rule(
    decide: fn(s, f, c, Int) -> Decision(d, a, r),
    evolve: fn(s, d) -> s,
    react: fn(s, d, Int) -> List(Effect),
  )
}

pub fn rule(
  decide decide: fn(s, f, c, Int) -> Decision(d, a, r),
  evolve evolve: fn(s, d) -> s,
  react react: fn(s, d, Int) -> List(Effect),
) -> Rule(c, s, f, d, a, r) {
  Rule(decide, evolve, react)
}

pub type Evaluation(s, d, a, r) {
  Applied(outcome: Outcome(a, r), next: s, change: d, effects: List(Effect))
  Denied(r)
}

/// A plain call, independent of storage and scheduling.
pub fn evaluate(
  rule: Rule(c, s, f, d, a, r),
  state: s,
  facts: f,
  command: c,
  now: Int,
) -> Evaluation(s, d, a, r) {
  let apply = fn(answer, delta) {
    let next = rule.evolve(state, delta)
    Applied(answer, next, delta, rule.react(next, delta, now))
  }
  case rule.decide(state, facts, command, now) {
    Accept(a, d) -> apply(Accepted(a), d)
    Owe(d) -> apply(Owed, d)
    Refuse(r) -> Denied(r)
  }
}

type Identity {
  Identity(
    space: data.Space,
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

fn endpoint(
  ctx: Context(root),
  name: String,
  shape: String,
  key: fn(c) -> Result(String, Nil),
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> Endpoint(c, a, r) {
  let signature =
    codec.pack(
      shape,
      codec.pack(command.format, codec.pack(answer.format, reason.format)),
    )
  Endpoint(
    Identity(ctx.space, name, reference.new(), signature, False),
    command,
    answer,
    reason,
    key,
  )
}

pub fn at(
  ctx: Context(Root(k)),
  name: String,
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> Endpoint(c, a, r) {
  endpoint(
    ctx,
    name,
    "at." <> ctx.root.codec.format,
    fn(c) { codec.verified(ctx.root.codec, key(c)) },
    command,
    answer,
    reason,
  )
}

pub fn under(
  ctx: Context(Root(k)),
  name: String,
  part: Codec(i),
  key: fn(c) -> #(k, i),
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> Endpoint(c, a, r) {
  let compound = codec.pair(ctx.root.codec, part)
  endpoint(
    ctx,
    name,
    "under." <> compound.format,
    fn(c) { codec.verified(compound, key(c)) },
    command,
    answer,
    reason,
  )
}

pub fn apart(
  ctx: Context(root),
  name: String,
  identity: Codec(k),
  key: fn(c) -> k,
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
) -> Endpoint(c, a, r) {
  endpoint(
    ctx,
    name,
    "apart." <> identity.format,
    fn(c) { codec.verified(identity, key(c)) },
    command,
    answer,
    reason,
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
  use encoded <- result.try(codec.verified(to.command, command))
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
    prepare: fn(p.Source, Input, List(Identity)) ->
      Result(#(p.Batch, Continuation), Fault),
  )
}

fn checked(c: Codec(t), value: t) -> Result(String, Fault) {
  result.replace_error(codec.verified(c, value), error.Invalid(c.format))
}

fn decode(c: Codec(t), body: String) -> Result(t, Fault) {
  use value <- result.try(result.replace_error(
    c.decode(body),
    error.Corrupt(c.format),
  ))
  case c.encode(value) == body {
    True -> Ok(value)
    False -> Error(error.Corrupt(c.format))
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
      let key = option.map(slot, fn(s) { codec.pack(input.owner, s) })
      use action <- result.map(case e {
        Disarm(s) -> Ok(p.Cancel(codec.pack(input.owner, s)))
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

/// Convenience for a load returning state and facts directly.
pub fn member(
  ep: Endpoint(c, a, r),
  load load: fn(c) -> data.Read(#(s, f)),
  rule rule: Rule(c, s, f, d, a, r),
  persist persist: fn(f, s, d) -> List(data.Write),
) -> Member {
  machine(ep, load, fn(pair) { pair }, rule, fn(pair, s, d) {
    persist(pair.1, s, d)
  })
}

/// Keep storage capabilities out of the pure core. Only the projection and
/// persistence functions see the loaded cells. Each machine can have its own
/// command, state, facts, change, answer and refusal types.
pub fn machine(
  ep: Endpoint(c, a, r),
  load load: fn(c) -> data.Read(bundle),
  project project: fn(bundle) -> #(s, f),
  rule rule: Rule(c, s, f, d, a, r),
  persist persist: fn(bundle, s, d) -> List(data.Write),
) -> Member {
  mapped(ep, rule, mapping.rows(load, project, persist))
}

// The storage-specific output is still typed when saving a proposal.
// A refusal cannot invoke its continuation.
fn plan(
  ep: Endpoint(c, a, r),
  rule: Rule(c, s, f, d, a, r),
  projection: mapping.Mapping(m, c, s, f, d, out),
  model: m,
  source: p.Source,
  input: Input,
  known: List(Identity),
) -> Result(#(p.Batch, Option(out)), Fault) {
  use command <- result.try(decode(ep.command, input.body))
  use #(loaded, log) <- result.try(data.run(
    mapping.load(projection, model, command),
    source,
  ))
  case evaluate(rule, loaded.state, loaded.facts, command, input.now) {
    Denied(reason) -> {
      use body <- result.map(checked(ep.reason, reason))
      #(p.Batch(p.No(body), log, [], [], []), None)
    }
    Applied(answer, next, change, effects) -> {
      use reply <- result.try(case answer {
        Accepted(a) -> result.map(checked(ep.answer, a), p.Yes)
        Owed -> Ok(p.Later)
        _ -> Error(error.Invalid("decision"))
      })
      use actions <- result.map(compile_effects(input, effects, known))
      #(p.Batch(reply, log, [], actions, []), Some(loaded.save(next, change)))
    }
  }
}

type Continuation {
  Relational
  Rebind(next: fn() -> List(Member), verify: fn() -> Result(Bool, Fault))
}

/// Bind a rule to a storage mapping. Only the mapping knows the row types.
pub fn mapped(
  ep: Endpoint(c, a, r),
  rule: Rule(c, s, f, d, a, r),
  rows: mapping.Rows(c, s, f, d),
) -> Member {
  Member(ep.id, owner(ep, _), fn(source, input, known) {
    use #(batch, edits) <- result.try(plan(
      ep,
      rule,
      rows,
      Nil,
      source,
      input,
      known,
    ))
    use writes <- result.map(data.check(
      option.unwrap(edits, []),
      source.attempt,
    ))
    #(p.Batch(..batch, writes: writes), Relational)
  })
}

pub opaque type Projection(model) {
  Projection(
    id: Identity,
    owner: fn(String) -> Result(String, Fault),
    run: fn(model, p.Source, Input, List(Identity)) ->
      Result(#(p.Batch, Option(model)), Fault),
  )
}

/// Bind the same rule to a native projection. All projections in a
/// context must agree on model, but each can have different state.
pub fn projected(
  ep: Endpoint(c, a, r),
  rule: Rule(c, s, f, d, a, r),
  view: mapping.Native(model, c, s, f, d),
) -> Projection(model) {
  Projection(ep.id, owner(ep, _), fn(model, source, input, known) {
    plan(ep, rule, view, model, source, input, known)
  })
}

fn bind_model(model: m, views: List(Projection(m))) -> List(Member) {
  list.map(views, fn(view) {
    Member(view.id, view.owner, fn(source, input, known) {
      // Native mappings only use yield. Do not retain the session (and
      // all its journal history) inside the replay closure.
      let local =
        p.Source(source.attempt, [], fn(_) { Error(error.Mismatch("native")) })
      let run = fn() { view.run(model, local, input, known) }
      use pair <- result.map(run())
      let #(batch, next) = pair
      let verify = fn() { result.map(run(), fn(again) { again == pair }) }
      #(
        batch,
        Rebind(fn() { bind_model(option.unwrap(next, model), views) }, verify),
      )
    })
  })
}

/// An immutable simulation store over a caller-defined context ADT.
/// The model is retained as a native value. Replay snapshots are local.
pub fn native(
  ctx: Context(root),
  initial: m,
  views: List(Projection(m)),
) -> Result(Store(Memory), Problem) {
  use program <- result.map(build(ctx, [], bind_model(initial, views)))
  memory(program)
}

pub type Problem {
  Duplicate(String)
  InvalidName(String)
  WrongSpace(String)
  /// A child table whose parent is not a declared, ungrouped records table
  /// (or, for a reference, a declared single-key table) of this context.
  InvalidParent(String)
  Empty
  /// An invariant without guards would never be checked.
  Unguarded(invariant: String)
  /// An invariant guards a table this context does not declare.
  UndeclaredGuard(invariant: String, table: String)
  /// The guarded key or group is stored in another format than the root.
  GuardFormat(invariant: String, table: String)
}

/// A rule over shared rows, checked after every turn that edits a guarded
/// row, for the root that row belongs to. Built by `context.invariant`.
pub opaque type Invariant {
  Invariant(
    name: String,
    format: String,
    guards: List(#(p.Relation, data.Component, String)),
    check: fn(String) -> Result(data.Read(Bool), Nil),
  )
}

@internal
pub fn invariant(
  ctx: Context(Root(k)),
  name: String,
  over: fn(k) -> data.Read(a),
  holds: fn(a) -> Bool,
  guards: List(data.Guard(k)),
) -> Invariant {
  let root = ctx.root.codec
  Invariant(name, root.format, list.map(guards, data.guarded), fn(encoded) {
    use key <- result.map(result.replace_error(decode(root, encoded), Nil))
    data.map(over(key), holds)
  })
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

fn names(items: List(String)) -> Result(Nil, Problem) {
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

pub fn build(
  ctx: Context(root),
  tables: List(data.Definition),
  members: List(Member),
) -> Result(Program, Problem) {
  assemble(ctx, tables, members, [])
}

fn guards_declared(
  relations: List(p.Relation),
  invariant: Invariant,
) -> Result(Nil, Problem) {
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

@internal
pub fn assemble(
  ctx: Context(root),
  tables: List(data.Definition),
  members: List(Member),
  invariants: List(Invariant),
) -> Result(Program, Problem) {
  use _ <- result.try(names([ctx.name]))
  use relations <- result.try(
    data.describe(ctx.space, tables)
    |> result.map_error(fn(rejected) {
      case rejected {
        data.ForeignSpace(table) -> WrongSpace(table)
        data.InvalidParent(table) -> InvalidParent(table)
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
  use _ <- result.try(names(list.map(members, fn(m) { m.id.name })))
  use _ <- result.try(names(list.map(invariants, fn(i) { i.name })))
  use _ <- result.try(list.try_each(invariants, guards_declared(relations, _)))
  case members, list.find(members, fn(m) { m.id.space != ctx.space }) {
    [], _ -> Error(Empty)
    _, Ok(m) -> Error(WrongSpace(m.id.name))
    _, _ -> {
      let contracts = list.map(members, fn(m) { #(m.id.name, m.id.shape) })
      // If several links fail, all deployments must select the same
      // refusal even when modules registered in a different order.
      let ordered =
        list.sort(relations, fn(a, b) { string.compare(a.name, b.name) })
      Ok(Program(p.Schema(ctx.name, ordered, contracts), members, invariants))
    }
  }
}

pub type Memory

pub type Postgres

// A memory store carries its own clock; PostgreSQL stamps each turn.
type Database {
  Snapshot(mem.State, clock: Int)
  Pool(pog.Connection)
}

/// Install compatible additions and return a handle. The caller owns the pool.
pub fn postgres(
  program: Program,
  name: process.Name(pog.Message),
) -> Result(Store(Postgres), Fault) {
  let pool = pog.named_connection(name)
  use _ <- result.map(sql.install(pool, program.schema))
  Store(program, Pool(pool), reference.new(), dict.new(), dict.new())
}

pub opaque type Store(mode) {
  Store(
    program: Program,
    db: Database,
    lineage: Reference,
    sinks: dict.Dict(String, Sink),
    checks: dict.Dict(String, fn() -> Result(Bool, Fault)),
  )
}

/// A memory store starts at time 0. Move its clock with `set_time`.
pub fn memory(program: Program) -> Store(Memory) {
  Store(
    program,
    Snapshot(mem.empty(), 0),
    reference.new(),
    dict.new(),
    dict.new(),
  )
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

pub fn due_at(ticket: Ticket) -> Int {
  ticket.work.due
}

pub fn destination(ticket: Ticket) -> String {
  ticket.work.message.target
}

pub fn work_id(ticket: Ticket) -> String {
  ticket.work.id
}

/// The workflow instance a ticket is addressed to. Work whose destination
/// or payload cannot be read gets a lane of its own.
@internal
pub fn instance_of(store: Store(mode), ticket: Ticket) -> String {
  let fallback = "work:" <> ticket.work.id
  case resolve(store.program, ticket.work.message.target) {
    Ok(member) ->
      member.owner(ticket.work.message.body) |> result.unwrap(fallback)
    Error(_) -> fallback
  }
}

/// Return a bounded page, oldest due time first. A ticket is tied to
/// this open store. Fetch again after reopening a persistent store.
pub fn ready(store: Store(mode), limit: Int) -> Result(List(Ticket), Fault) {
  page(store, limit, None)
}

/// Pending work due at any time, oldest first: what a schedule can reach by
/// advancing a memory store's clock, or what a test can try to deliver
/// early. Paused PostgreSQL work is left out.
@internal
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

@internal
pub fn page(
  store: Store(mode),
  limit: Int,
  cursor: Option(Ticket),
) -> Result(List(Ticket), Fault) {
  case cursor, limit > 0 && limit <= 1000 {
    Some(t), _ if t.lineage != store.lineage -> Error(error.Mismatch(t.context))
    _, False -> Error(error.Invalid("ready"))
    _, True -> {
      let #(after, id) = case cursor {
        None -> #(-1, "")
        Some(t) -> #(t.work.due, t.work.id)
      }
      use rows <- result.map(case store.db {
        Snapshot(state, clock) -> Ok(mem.due(state, clock, limit, after, id))
        Pool(pool) ->
          sql.stamped(pool, store.program.schema, fn(tx, now) {
            pg.due(tx, machines(store.program), now, limit, after, id)
          })
      })
      list.map(rows, Ticket(store.program.schema.name, store.lineage, _))
    }
  }
}

pub type Delivery {
  Handled(ticket: Ticket, delivered: Delivered)
  Deferred(ticket: Ticket, fault: Fault)
}

pub type Page(mode) {
  Page(store: Store(mode), results: List(Delivery), cursor: Option(Ticket))
}

/// Each item has its own commit. A failed item is reported and stays
/// pending unless it has become obsolete. Pass the returned cursor to
/// scan past failures, and restart at None after reaching the end.
pub fn pump(
  store: Store(mode),
  limit: Int,
  cursor: Option(Ticket),
) -> Result(Page(mode), Fault) {
  use tickets <- result.map(page(store, limit, cursor))
  let #(next, replies) =
    list.fold(tickets, #(store, []), fn(acc, w) {
      case deliver(acc.0, w) {
        Ok(#(s, delivered)) -> #(s, [Handled(w, delivered), ..acc.1])
        Error(e) -> #(acc.0, [Deferred(w, e), ..acc.1])
      }
    })
  let next_page = case list.length(tickets) == limit {
    True -> option.from_result(list.last(tickets))
    False -> None
  }
  Page(next, list.reverse(replies), next_page)
}

pub fn inspect(store: Store(mode), read: data.Read(a)) -> Result(a, Fault) {
  let run = fn(lookup) {
    use #(value, _) <- result.map(data.run(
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
) -> Result(p.Attempt(Continuation), Fault) {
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
      use #(batch, continuation) <- result.try(member.prepare(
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
        continuation,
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
              #(relation, data.ByKey, _) if relation.name == edit.row.table ->
                Ok(#(edit.row.item, relation.name))
              #(relation, data.ByGroup, _) if relation.name == edit.row.table ->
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
  checks: List(#(String, String, data.Read(Bool))),
  relations: List(p.Relation),
  lookup: fn(p.Query) -> Result(p.Rows, Fault),
) -> Result(p.Verdict, Fault) {
  let source = p.Source(reference.new(), relations, lookup)
  list.try_fold(checks, p.Verdict([], None), fn(acc, check) {
    let #(name, _, read) = check
    case acc.breach {
      Some(_) -> Ok(acc)
      None -> {
        use #(holds, observed) <- result.map(data.run(read, source))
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
      use #(state, entry, continuation) <- result.map(mem.transact(
        state,
        store.program.schema,
        dispatch,
        clock,
        run,
      ))
      let updated = Store(..store, db: Snapshot(state, clock))
      case continuation {
        Some(Rebind(next, verify)) -> {
          let program = Program(..store.program, members: next())
          let checks = dict.insert(store.checks, id, verify)
          #(Store(..updated, program: program, checks: checks), entry)
        }
        _ -> #(updated, entry)
      }
    }
  }
}

fn typed(
  ep: Endpoint(c, a, r),
  reply: p.Reply,
) -> Result(Outcome(a, r), Fault) {
  case reply {
    p.Yes(v) -> result.map(decode(ep.answer, v), Accepted)
    p.No(v) -> result.map(decode(ep.reason, v), Refused)
    p.Later -> Ok(Owed)
    p.BrokenReference(table) -> Ok(ReferenceViolation(table))
    p.Breached(name) -> Ok(InvariantViolation(name))
  }
}

/// Idempotency is scoped to the whole context. The same ID with a different
/// command or destination fails even if the two endpoints share a key.
pub fn submit(
  store: Store(mode),
  id: String,
  ep: Endpoint(c, a, r),
  command: c,
) -> Result(#(Store(mode), Outcome(a, r)), Fault) {
  use m <- result.try(resolve(store.program, ep.id.name))
  case m.id == ep.id, id != "" && p.bounded(id) {
    False, _ -> Error(error.Mismatch(ep.id.name))
    _, False -> Error(error.Invalid("message id"))
    True, True -> {
      use body <- result.try(checked(ep.command, command))
      use #(next, e) <- result.try(execute(
        store,
        m,
        "input:" <> id,
        p.Envelope(ep.id.name, body),
        None,
      ))
      use outcome <- result.map(typed(ep, e.reply))
      #(next, outcome)
    }
  }
}

/// What a delivery recorded: the destination workflow and its outcome. Each
/// workflow has its own answer and refusal types, which a ticket does not
/// carry, so they are the destination's encoded text. An outlet's delivery
/// is `Accepted("")` once its receiver acknowledged it.
pub type Delivered {
  Delivered(destination: String, outcome: Outcome(String, String))
}

fn recorded_outcome(reply: p.Reply) -> Outcome(String, String) {
  case reply {
    p.Yes(answer) -> Accepted(answer)
    p.Later -> Owed
    p.No(reason) -> Refused(reason)
    p.BrokenReference(table) -> ReferenceViolation(table)
    p.Breached(name) -> InvariantViolation(name)
  }
}

/// Consuming a queued message is part of its receiver's turn. Redelivery
/// of an already committed ticket reuses its receipt and returns the
/// outcome recorded first.
pub fn deliver(
  store: Store(mode),
  ticket: Ticket,
) -> Result(#(Store(mode), Delivered), Fault) {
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
      use #(next, saved) <- result.map(execute(
        store,
        m,
        work.id,
        work.message,
        Some(work),
      ))
      #(next, Delivered(saved.message.target, recorded_outcome(saved.reply)))
    }
  }
}

pub type Replay {
  Reproduced
  Diverged
  ConstraintDecision(table: String)
  NotRecorded
}

/// `outcome` holds the answer or refusal as the workflow's encoded text.
pub type Audit {
  Audit(
    machine: String,
    identity: String,
    command: String,
    time: Int,
    trace: String,
    outcome: Outcome(String, String),
  )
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

fn audited(e: p.Saved) -> Audit {
  Audit(
    e.message.target,
    e.owner,
    e.message.body,
    e.time,
    e.trace,
    recorded_outcome(e.reply),
  )
}

/// An audit is sensitive application data, including the originally read values.
pub fn audit(store: Store(mode), id: String) -> Result(Option(Audit), Fault) {
  use row <- result.map(find_record(store, "input:" <> id))
  option.map(row, audited)
}

/// The recorded turn that consumed a work item, by its work ID (`work_id`
/// of a ticket, or the ID in a worker event or a quarantine listing). An ID
/// is enough because the turn outlives its ticket and the open store.
/// Submissions are audited with `audit`; their IDs find nothing here.
pub fn audit_delivery(
  store: Store(mode),
  id: String,
) -> Result(Option(Audit), Fault) {
  case string.starts_with(id, "work:") {
    False -> Ok(None)
    True -> {
      use row <- result.map(find_record(store, id))
      option.map(row, audited)
    }
  }
}

/// Compare the current rules with the recorded turn. No live domain row
/// is read, and no effects are delivered.
pub fn replay(store: Store(mode), id: String) -> Result(Replay, Fault) {
  check_record(store, "input:" <> id)
}

pub fn replay_delivery(
  store: Store(mode),
  ticket: Ticket,
) -> Result(Replay, Fault) {
  case store.lineage == ticket.lineage {
    True -> check_record(store, ticket.work.id)
    False -> Error(error.Mismatch(ticket.context))
  }
}

fn check_record(store: Store(mode), id: String) -> Result(Replay, Fault) {
  use stored <- result.try(find_record(store, id))
  case stored {
    None -> Ok(NotRecorded)
    Some(e) if e.trace == "null" -> Error(error.TraceExpired)
    Some(e) ->
      case e.reply {
        p.BrokenReference(table) -> Ok(ConstraintDecision(table))
        _ ->
          case dict.get(store.checks, id) {
            Ok(verify) -> {
              use same <- result.map(verify())
              case same {
                True -> Reproduced
                False -> Diverged
              }
            }
            Error(_) -> reproduce(store.program, e)
          }
      }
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

// The decision answers from the recorded reads, the invariants from the
// recorded post-write observations, so a pass and a breach both replay.
fn reproduce(program: Program, e: p.Saved) -> Result(Replay, Fault) {
  use member <- result.try(resolve(program, e.message.target))
  use observed <- result.try(ledger.reads(e.trace))
  use checked <- result.try(ledger.checks(e.trace))
  let source =
    p.Source(reference.new(), program.schema.relations, recorded(observed))
  use owner <- result.try(member.owner(e.message.body))
  let input = Input(e.id, owner, e.time, e.message.body)
  let decided = {
    use #(batch, _) <- result.try(member.prepare(
      source,
      input,
      list.map(program.members, fn(m) { m.id }),
    ))
    let entry = p.Entry(e.id, owner, e.message, e.time, batch)
    use check <- result.try(guard(program, batch.writes))
    case check {
      None -> Ok(entry)
      Some(check) -> result.map(check(recorded(checked)), p.conclude(entry, _))
    }
  }
  case decided {
    Ok(entry) ->
      case ledger.save(entry) == e {
        True -> Ok(Reproduced)
        False -> Ok(Diverged)
      }
    Error(error.Mismatch(_)) -> Ok(Diverged)
    Error(fault) -> Error(fault)
  }
}

/// The common case of one keyed value. Only an accepted or owed decision
/// writes the evolved value. Missing values start at initial.
pub fn single(
  ep: Endpoint(c, a, r),
  load: fn(c) -> data.Read(data.Cell(s)),
  initial initial: s,
  rule rule: Rule(c, s, Nil, d, a, r),
) -> Member {
  machine(
    ep,
    load,
    fn(cell) { #(option.unwrap(data.value(cell), initial), Nil) },
    rule,
    fn(cell, s, _) { [data.put(cell, s)] },
  )
}

@internal
pub fn migrate(
  program: Program,
  name: process.Name(pog.Message),
) -> Result(Nil, Fault) {
  sql.install(pog.named_connection(name), program.schema)
}

@internal
pub fn open(
  program: Program,
  name: process.Name(pog.Message),
) -> Result(Store(Postgres), Fault) {
  let pool = pog.named_connection(name)
  use _ <- result.map(sql.verify(pool, program.schema))
  Store(program, Pool(pool), reference.new(), dict.new(), dict.new())
}

@internal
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

@internal
pub fn outlet(ctx: Context(r), name: String, command: Codec(c)) -> Outlet(c) {
  let ep =
    endpoint(
      ctx,
      name,
      "outlet",
      fn(_) { Ok("") },
      command,
      codec.unit,
      codec.unit,
    )
  Outlet(Endpoint(..ep, id: Identity(..ep.id, external: True)))
}

@internal
pub fn publish(outlet: Outlet(c), command: c) -> Effect {
  send(outlet.ep, command)
}

@internal
pub fn route(outlet: Outlet(c)) -> Member {
  let ep = outlet.ep
  Member(ep.id, owner(ep, _), fn(_, _, _) {
    Ok(#(p.Batch(p.Yes(""), [], [], [], []), Relational))
  })
}

@internal
pub fn connect(
  store: Store(Postgres),
  outlet: Outlet(c),
  sink: fn(String, c, Int) -> Result(Nil, Fault),
) -> Result(Store(Postgres), Fault) {
  let ep = outlet.ep
  use member <- result.try(resolve(store.program, ep.id.name))
  case member.id == ep.id && !dict.has_key(store.sinks, ep.id.name) {
    False -> Error(error.Mismatch(ep.id.name))
    True -> {
      let forward = fn(id, body, time) {
        use command <- result.try(decode(ep.command, body))
        sink(id, command, time)
      }
      Ok(Store(..store, sinks: dict.insert(store.sinks, ep.id.name, forward)))
    }
  }
}

@internal
pub fn connected(store: Store(Postgres)) -> Bool {
  list.all(store.program.members, fn(m) {
    !m.id.external || dict.has_key(store.sinks, m.id.name)
  })
}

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
        True, False ->
          send(
            "folio:" <> schema.name <> ":" <> work.id,
            work.message.body,
            now,
          )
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

@internal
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
