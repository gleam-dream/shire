//// A user, and the tag and the handle that carry its name, each naming its
//// owner. A link's owner must exist, and a user who owns another name's link
//// stays: both are facts that a turn loads, with a foreign key behind them.
//// Two turns that each fit and together leave a link without its owner meet
//// in `raced`.

import adversity_support as support
import folio/codec
import folio/context
import folio/error
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Reading,
}
import folio/runtime
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/time/duration
import gleam/time/timestamp
import installed
import links/sql
import pog
import timing

/// A new name, and the user its tag and handle belong to: itself, or one that
/// exists.
pub type Create =
  #(String, String)

/// What one name holds.
pub type Held {
  Held(user: Bool, tag: Option(String), handle: Option(String))
}

const nothing = Held(False, None, None)

type Links(mode) {
  Links(
    program: context.Definition(mode),
    request: Address(Create, Nil, Nil),
    create: Address(Create, Nil, String),
    remove: Address(String, Nil, String),
  )
}

type Ports(mode) {
  Ports(
    /// The fact: the owner is a user already. The change is the command.
    create: Port(mode, Create, Held, Bool, Create),
    /// The fact: another name's link belongs to this user.
    remove: Port(mode, String, Held, Bool, Nil),
  )
}

fn new(ports: Ports(mode)) -> Result(Links(mode), context.Problem) {
  let ctx = context.rooted("links", codec.text) |> context.revision(1)
  let command = codec.pair(codec.text, codec.text)
  let #(ctx, request) =
    workflow.at(
      ctx,
      "request",
      key: fn(c: Create) { c.0 },
      command:,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, create) =
    workflow.at(
      ctx,
      "create",
      key: fn(c: Create) { c.0 },
      command:,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, remove) =
    workflow.at(
      ctx,
      "remove",
      key: fn(name) { name },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let link = codec.option(codec.text)
  let held =
    codec.pair(codec.boolean, codec.pair(link, link))
    |> codec.map(
      format: "held-v1",
      into: fn(held: Held) { #(held.user, #(held.tag, held.handle)) },
      from: fn(parts) {
        let #(user, #(tag, handle)) = parts
        Ok(Held(user, tag, handle))
      },
    )
  let #(ctx, followup) =
    workflow.deadline(ctx, "followup", of: create, to: request)
  let requesting =
    workflow.define(
      request,
      port.none(),
      decide: fn(_, _, _, _) { Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, _) { [workflow.send(create, s.command)] },
    )
  let creating =
    workflow.define(
      create,
      ports.create |> port.recorded(state: held, facts: codec.boolean),
      decide: fn(held: Held, owner_exists, c: Create, _) {
        case held == nothing, owner_exists || c.0 == c.1 {
          False, _ -> Refuse("taken")
          True, False -> Refuse("unknown owner")
          True, True -> Accept(Nil, c)
        }
      },
      evolve: fn(_, c) { Held(True, Some(c.1), Some(c.1)) },
      react: fn(s, t) {
        [
          workflow.arm(
            followup,
            s.command,
            due: timestamp.add(t, duration.milliseconds(1)),
          ),
        ]
      },
    )
  let removing =
    workflow.define(
      remove,
      ports.remove |> port.recorded(state: held, facts: codec.boolean),
      decide: fn(held: Held, owns_others, _, _) {
        case held.user, owns_others {
          False, _ -> Refuse("unknown user")
          True, True -> Refuse("owns links")
          True, False -> Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { nothing },
      react: fn(_, _) { [] },
    )
  use program <- result.map(
    ctx
    |> context.workflow(requesting)
    |> context.workflow(creating)
    |> context.workflow(removing)
    |> context.build,
  )
  Links(program, request, create, remove)
}

// --- memory ----------------------------------------------------------------

type Names {
  Names(
    users: Set(String),
    tags: Dict(String, String),
    handles: Dict(String, String),
  )
}

fn no_names() -> Names {
  Names(set.new(), dict.new(), dict.new())
}

fn find(names: Names, name: String) -> Held {
  Held(
    user: set.contains(names.users, name),
    tag: dict.get(names.tags, name) |> option.from_result,
    handle: dict.get(names.handles, name) |> option.from_result,
  )
}

fn owns_others(links: Dict(String, String), user: String) -> Bool {
  dict.to_list(links)
  |> list.any(fn(link) { link.0 != user && link.1 == user })
}

fn memory() -> Ports(Memory(Names)) {
  Ports(
    create: port.memory(
      load: fn(names: Names, c: Create) {
        #(find(names, c.0), set.contains(names.users, c.1))
      },
      save: fn(names, s) {
        let #(name, owner) = s.change
        Names(
          users: set.insert(names.users, name),
          tags: dict.insert(names.tags, name, owner),
          handles: dict.insert(names.handles, name, owner),
        )
      },
    ),
    remove: port.memory(
      load: fn(names: Names, name) {
        #(
          find(names, name),
          owns_others(names.tags, name) || owns_others(names.handles, name),
        )
      },
      save: fn(names, s) {
        Names(
          users: set.delete(names.users, s.command),
          tags: dict.delete(names.tags, s.command),
          handles: dict.delete(names.handles, s.command),
        )
      },
    ),
  )
}

// --- PostgreSQL ------------------------------------------------------------

/// How the two rules over other names' rows are read.
type Facts {
  Facts(
    user_exists: fn(Db(Reading), String) -> Result(Bool, Failure),
    owns_others: fn(Db(Reading), String) -> Result(Bool, Failure),
  )
}

fn facts() -> Facts {
  Facts(
    user_exists: fn(db, user) {
      port.one(db, sql.user_exists(_, user))
      |> result.map(fn(row) { row.found })
    },
    owns_others: fn(db, user) {
      port.one(db, sql.owns_others(_, user))
      |> result.map(fn(row) { row.found })
    },
  )
}

fn postgres(facts: Facts) -> Ports(Postgres) {
  let held = fn(db, name) {
    use row <- result.map(port.one(db, sql.held(_, name)))
    Held(row.user, row.tag, row.handle)
  }
  Ports(
    create: port.postgres(
      load: fn(db, c: Create) {
        use held <- result.try(held(db, c.0))
        use owner <- result.map(facts.user_exists(db, c.1))
        #(held, owner)
      },
      // The links come before the user they may name: their foreign keys are
      // checked at commit.
      save: fn(db, s) {
        let #(name, owner) = s.change
        use _ <- result.try(port.wrote(db, sql.put_tag(_, name, owner), rows: 1))
        use _ <- result.try(port.wrote(
          db,
          sql.put_handle(_, name, owner),
          rows: 1,
        ))
        port.wrote(db, sql.put_user(_, name), rows: 1)
      },
    ),
    remove: port.postgres(
      load: fn(db, name) {
        use held <- result.try(held(db, name))
        use owns <- result.map(facts.owns_others(db, name))
        #(held, owns)
      },
      save: fn(db, s) {
        use _ <- result.try(port.wrote(
          db,
          sql.remove_tag(_, s.command),
          rows: 1,
        ))
        use _ <- result.try(port.wrote(
          db,
          sql.remove_handle(_, s.command),
          rows: 1,
        ))
        port.wrote(db, sql.remove_user(_, s.command), rows: 1)
      },
    ),
  )
}

/// Everything the tables hold, outside any turn.
fn stored(pool: process.Name(pog.Message)) -> Names {
  let db = pog.named_connection(pool)
  let assert Ok(users) = sql.users(db)
  let assert Ok(tags) = sql.tags(db)
  let assert Ok(handles) = sql.handles(db)
  Names(
    users: list.map(users.rows, fn(row) { row.id }) |> set.from_list,
    tags: list.map(tags.rows, fn(row) { #(row.name, row.owner) })
      |> dict.from_list,
    handles: list.map(handles.rows, fn(row) { #(row.name, row.owner) })
      |> dict.from_list,
  )
}

// --- one scenario for both -------------------------------------------------

pub fn check(pool: process.Name(pog.Message)) -> Nil {
  installed.emptied(pool, "links")
  let assert Ok(app) = new(postgres(facts()))
  // All work, due or future: the PostgreSQL backlog, and in memory what
  // a far later snapshot of the store would find ready.
  run(
    installed.open(app.program, pool),
    app,
    timing.database(),
    fn(_) { stored(pool) },
    fn(s) {
      let assert Ok(runtime.Backlog(pending:, ..)) = runtime.backlog(s)
      pending
    },
  )
  let assert Ok(app) = new(memory())
  run(
    runtime.memory(app.program, no_names()),
    app,
    timing.memory(),
    runtime.data,
    fn(s) {
      let assert Ok(tickets) = runtime.ready(timing.at(s, 1_000_000_000), 100)
      list.length(tickets)
    },
  )
  backstop(pool)
  raced(pool)
}

fn run(
  start: runtime.Store(m),
  app: Links(m),
  clock: timing.Clock(m),
  names: fn(runtime.Store(m)) -> Names,
  pending: fn(runtime.Store(m)) -> Int,
) -> Nil {
  let start = runtime.checked(start)
  let Links(request:, create:, remove:, ..) = app
  // Delivered from the queue, a link to a user who does not exist is refused
  // for good: the ticket is consumed and nothing was written.
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(start, "queue", request, #("orphan", "nobody"))
  let assert Ok([ticket]) = runtime.ready(s, 1)
  let assert Ok(#(s, refused)) = runtime.deliver(s, ticket)
  let assert runtime.Recorded("create", runtime.Refused("unknown owner")) =
    refused
  let s = clock.set(s, 1)
  let assert Ok(#(s, again)) = runtime.deliver(s, ticket)
  let assert True = again == refused
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(s, runtime.id(ticket))
  let assert True = names(s) == no_names()
  // The refusal queued no follow-up either, due or not.
  let assert Ok([]) = runtime.ready(clock.set(s, 10), 10)
  let assert 0 = pending(s)
  // A name may belong to the user its own turn creates.
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "ana", create, #("ana", "ana"))
  let assert 1 = pending(s)
  let ana = dict.from_list([#("ana", "ana")])
  let assert True = names(s) == Names(set.from_list(["ana"]), ana, ana)
  // The follow-up is armed one tick after the turn.
  let assert [_] = clock.ready(clock.set(s, 2), 1, 10)
  // A user stays while another name's links belong to it, and goes with its
  // own.
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "shop", create, #("shop", "ana"))
  let assert Ok(#(s, runtime.Refused("owns links"))) =
    runtime.submit(s, "early", remove, "ana")
  let both = dict.from_list([#("ana", "ana"), #("shop", "ana")])
  let assert True =
    names(s) == Names(set.from_list(["ana", "shop"]), both, both)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "close", remove, "shop")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "leave", remove, "ana")
  let assert True = names(s) == no_names()
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "early")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "leave")
  Nil
}

// --- the foreign keys ------------------------------------------------------

/// A port that takes the rules for granted: the foreign keys, checked at
/// commit, end its turns, and the same IDs then serve the port that reads.
fn backstop(pool: process.Name(pog.Message)) -> Nil {
  installed.emptied(pool, "links")
  let assert Ok(trusting) =
    new(
      postgres(
        Facts(user_exists: fn(_, _) { Ok(True) }, owns_others: fn(_, _) {
          Ok(False)
        }),
      ),
    )
  let s = installed.open(trusting.program, pool)
  let assert Error(error.Constraint("tags_owner")) =
    runtime.submit(s, "orphan", trusting.create, #("orphan", "nobody"))
  let assert True = stored(pool) == no_names()
  let assert Ok(_) = runtime.submit(s, "ana", trusting.create, #("ana", "ana"))
  let assert Ok(_) =
    runtime.submit(s, "shop", trusting.create, #("shop", "ana"))
  let before = stored(pool)
  let assert Error(error.Constraint("tags_owner")) =
    runtime.submit(s, "leave", trusting.remove, "ana")
  let assert True = stored(pool) == before
  let assert Ok(runtime.Backlog(pending: 2, ..)) = runtime.backlog(s)
  let assert Ok(app) = new(postgres(facts()))
  let s = installed.open(app.program, pool)
  let assert Ok(None) = runtime.audit(s, "orphan")
  let assert Ok(None) = runtime.audit(s, "leave")
  let assert Ok(#(_, runtime.Refused("unknown owner"))) =
    runtime.submit(s, "orphan", app.create, #("orphan", "nobody"))
  let assert Ok(#(_, runtime.Refused("owns links"))) =
    runtime.submit(s, "leave", app.remove, "ana")
  Nil
}

// --- the rules under concurrency -------------------------------------------

/// A link to a user and that user's removal, at once: each finds the other's
/// rule kept. The foreign keys are taken away, so only the facts are left to
/// refuse one of them. The control reads the same facts on a connection of
/// its own, outside the turn, and leaves links without an owner.
fn raced(pool: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(pool)
  support.sql(db, "ALTER TABLE links.tags DROP CONSTRAINT tags_owner")
  support.sql(db, "ALTER TABLE links.handles DROP CONSTRAINT handles_owner")
  list.each(support.range(1, 5), fn(_) {
    let assert #([_], []) = race(pool, facts())
  })
  let outside =
    Facts(
      user_exists: fn(turn, user) {
        port.one(turn, fn(_) { sql.user_exists(db, user) })
        |> result.map(fn(row) { row.found })
      },
      owns_others: fn(turn, user) {
        port.one(turn, fn(_) { sql.owns_others(db, user) })
        |> result.map(fn(row) { row.found })
      },
    )
  let assert #([], ["shop"]) = race(pool, outside)
  installed.emptied(pool, "links")
  list.each(["tags", "handles"], fn(table) {
    support.sql(
      db,
      "ALTER TABLE links."
        <> table
        <> " ADD CONSTRAINT "
        <> table
        <> "_owner FOREIGN KEY (owner) REFERENCES links.users (id) DEFERRABLE INITIALLY DEFERRED",
    )
  })
}

/// The refusals, and the names whose owner is missing. Both turns wait to
/// write until each has loaded.
fn race(
  pool: process.Name(pog.Message),
  facts: Facts,
) -> #(List(String), List(String)) {
  installed.emptied(pool, "links")
  installed.spread(pool, "links")
  let db = pog.named_connection(pool)
  let assert Ok(app) = new(postgres(facts))
  let s = installed.open(app.program, pool)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(s, "ana", app.create, #("ana", "ana"))
  let settled = fn(work) {
    fn() {
      let assert Ok(#(_, outcome)) =
        support.settle(work, 40, support.Contention)
      outcome
    }
  }
  let assert Ok(outcomes) =
    pog.transaction(db, fn(tx) {
      support.sql(tx, "LOCK TABLE links.tags IN SHARE MODE")
      let outcomes = process.new_subject()
      process.spawn(fn() {
        process.send(
          outcomes,
          support.concurrent(
            [
              settled(fn() {
                runtime.submit(s, "create", app.create, #("shop", "ana"))
              }),
              settled(fn() { runtime.submit(s, "remove", app.remove, "ana") }),
            ],
            20_000,
          ),
        )
      })
      support.until(
        fn() {
          support.scalar(
            tx,
            "SELECT count(*) FROM pg_locks WHERE NOT granted AND relation = 'links.tags'::regclass",
          )
          == 2
        },
        3000,
        "both turns loaded",
      )
      Ok(outcomes)
    })
  let assert Ok(outcomes) = process.receive(outcomes, 20_000)
  let names = stored(pool)
  let ownerless =
    dict.filter(names.tags, fn(_, owner) { !set.contains(names.users, owner) })
  #(
    list.filter_map(outcomes, fn(outcome) {
      case outcome {
        runtime.Refused(reason) -> Ok(reason)
        _ -> Error(Nil)
      }
    }),
    dict.keys(ownerless),
  )
}
