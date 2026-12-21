//// The only SQL boundary. All identifiers come from a sealed declaration.
//// User values, including encoded keys, are always parameters.

import folio/error.{type Fault}
import folio/internal/protocol as p
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import pog

/// The engine's retry signal: a serialization failure, deadlock, lock
/// timeout, lost connection before commit, or a write that found another
/// transaction's row. It is raised as a private term, never returned as a
/// `Fault`, and caught only where a transaction attempt ends: `retry` runs
/// the attempt again and turns exhaustion into `Busy`, and admission reads
/// it to narrow a lane. No fault an attempt returns, whatever its text, can
/// be taken for contention.
@external(erlang, "folio_ffi", "contend")
pub fn contend() -> a

/// The connection failed before COMMIT was sent, so nothing was committed:
/// raised like `contend`, retried like it, but not read by admission as
/// contention.
@external(erlang, "folio_ffi", "lose")
fn lose() -> a

/// How one transaction attempt ended.
type Attempt(a) {
  Done(Result(a, Fault))
  Contended
  Lost
}

@external(erlang, "folio_ffi", "driver")
fn driver(work: fn() -> a) -> Result(a, Nil)

@external(erlang, "folio_ffi", "attempt")
fn attempt(work: fn() -> Result(a, Fault)) -> Attempt(a)

pub opaque type Tx {
  Tx(conn: pog.Connection)
}

/// The turn's own connection, for a written port.
pub fn connection(tx: Tx) -> pog.Connection {
  tx.conn
}

/// What a query error means for the attempt it happened in.
pub type Ending {
  Contention
  Loss
  Refusal(Fault)
}

pub fn ending(e: pog.QueryError) -> Ending {
  case e {
    pog.PostgresqlError("40001", _, _)
    | pog.PostgresqlError("40P01", _, _)
    | pog.PostgresqlError("55P03", _, _) -> Contention
    _ ->
      case connection_lost(e) {
        True -> Loss
        False -> Refusal(refused(e))
      }
  }
}

/// End the attempt for a retry, or give the fault that ends the turn.
pub fn conclude(ending: Ending) -> Fault {
  case ending {
    Contention -> contend()
    Loss -> lose()
    Refusal(fault) -> fault
  }
}

fn classify(e: pog.QueryError) -> Fault {
  conclude(ending(e))
}

/// The connection is gone or going: the statement did not run, and
/// neither will anything else in this transaction.
fn connection_lost(e: pog.QueryError) -> Bool {
  case e {
    pog.ConnectionUnavailable | pog.QueryTimeout -> True
    pog.PostgresqlError("57P0" <> _, _, _)
    | pog.PostgresqlError("08" <> _, _, _) -> True
    _ -> False
  }
}

fn refused(e: pog.QueryError) -> Fault {
  case e {
    pog.PostgresqlError(code, _, _) -> error.Storage(code)
    pog.ConstraintViolated(_, constraint, _) -> error.Constraint(constraint)
    pog.UnexpectedResultType(_) -> error.Corrupt("sql row")
    _ -> error.Internal("query parameters")
  }
}

pub fn query(
  tx: Tx,
  sql: String,
  args: List(pog.Value),
  decoder: d.Decoder(a),
) -> Result(List(a), Fault) {
  list.fold(args, pog.query(sql), pog.parameter)
  |> pog.returning(decoder)
  |> pog.execute(tx.conn)
  |> result.map_error(classify)
  |> result.map(fn(r) { r.rows })
}

pub fn exec(tx: Tx, sql: String, args: List(pog.Value)) -> Result(Int, Fault) {
  list.fold(args, pog.query(sql), pog.parameter)
  |> pog.execute(tx.conn)
  |> result.map_error(classify)
  |> result.map(fn(r) { r.count })
}

pub fn quoted(name: String) -> String {
  "\"" <> string.replace(name, "\"", "\"\"") <> "\""
}

@external(erlang, "folio_ffi", "checkout_guard")
fn checkout_guard(work: fn() -> Result(a, Fault)) -> Result(a, Fault)

/// How long the driver lets one checkout last before it closes the socket.
const checkout_ms = 5000

@external(erlang, "folio_ffi", "clock")
fn clock() -> Int

/// The driver reports a socket it closed at its checkout deadline like any
/// other closed socket. A connection lost after that long is a turn that
/// takes too long: running it again would only take as long again.
///
/// Both clocks start when a connection is asked for, so time in the pool's
/// queue counts. With the driver's own queue settings a waiting turn is
/// turned away, and retried, after about 2.5 s; only a turn that itself runs
/// for seconds can end here.
fn transaction(
  pool: pog.Connection,
  work: fn(Tx) -> Result(a, Fault),
) -> Attempt(a) {
  let checkout = clock()
  case connected(pool, work) {
    Lost ->
      case clock() - checkout >= checkout_ms {
        True -> Done(Error(error.Storage("57014")))
        False -> Lost
      }
    ended -> ended
  }
}

fn connected(
  pool: pog.Connection,
  work: fn(Tx) -> Result(a, Fault),
) -> Attempt(a) {
  use <- attempt()
  use <- checkout_guard()
  // Only a callback that returned Ok can have sent COMMIT. The callback
  // runs synchronously in this process. Drain its private marker on every
  // return, including a failed BEGIN or ROLLBACK and a driver raise.
  let marker = process.new_subject()
  let response =
    driver(fn() {
      pog.transaction(pool, fn(c) {
        use value <- result.map(work(Tx(c)))
        process.send(marker, Nil)
        value
      })
    })
  let committing = process.receive(marker, 0) == Ok(Nil)
  // One rule for a failure on the way to the database, returned or raised:
  // before COMMIT was sent nothing was committed, so the attempt is retried;
  // while COMMIT is outstanding the outcome is unknown.
  let failed = fn() {
    case committing {
      True -> Error(error.Uncertain)
      False -> lose()
    }
  }
  case response {
    Error(Nil) -> failed()
    Ok(Ok(value)) -> Ok(value)
    Ok(Error(pog.TransactionRolledBack(f))) -> Error(f)
    Ok(Error(pog.TransactionQueryError(e))) ->
      case connection_lost(e) {
        True -> failed()
        False -> Error(classify(e))
      }
  }
}

fn scope(tx: Tx, schema: p.Schema) -> Result(Int, Fault) {
  exec(tx, "SET LOCAL search_path TO " <> quoted(schema.name) <> ",pg_temp", [])
}

fn retry(remaining: Int, run: fn() -> Attempt(a)) -> Result(a, Fault) {
  case run() {
    Contended | Lost if remaining > 1 -> {
      process.sleep(int.random(2 + { 6 - remaining } * { 6 - remaining }))
      retry(remaining - 1, run)
    }
    Contended | Lost -> Error(error.Busy)
    Done(result) -> result
  }
}

@external(erlang, "folio_admission", "with_slot")
fn slot(
  scope: #(pog.Connection, String),
  work: fn() -> Attempt(a),
) -> Attempt(a)

// A definition serves a database whose declared resources include its own.
// Migrations only append, so a handle opened before an additive migration
// stays correct for every contract it declares, and polling never hands it
// work for a workflow it does not know. Only the engine is fenced: once a
// newer engine is installed, a handle built for the older one refuses every
// transaction. Each transaction reads that generation in the same round trip
// that sets its limits and scope, so the fence adds no statement.
pub fn serial(
  pool: pog.Connection,
  schema: p.Schema,
  run: fn(Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  use tx, _ <- stamped(pool, schema)
  run(tx)
}

/// Like `serial`, and also give the transaction's time: the database clock
/// in Unix milliseconds, read in the same round trip as the engine fence.
pub fn stamped(
  pool: pog.Connection,
  schema: p.Schema,
  run: fn(Tx, Int) -> Result(a, Fault),
) -> Result(a, Fault) {
  use tx, generation, now <- scoped(pool, schema)
  case generation == list.length(engine(resources(schema))) {
    True -> run(tx, now)
    False -> Error(error.SchemaChanged)
  }
}

fn scoped(
  pool: pog.Connection,
  schema: p.Schema,
  run: fn(Tx, Int, Int) -> Result(a, Fault),
) -> Result(a, Fault) {
  use <- retry(5)
  use <- slot(#(pool, schema.name))
  use tx <- transaction(pool)
  use _ <- result.try(
    exec(tx, "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", []),
  )
  // Every name is qualified: the role's own search_path is still in force
  // while this statement runs.
  use rows <- result.try(prelude(tx, schema))
  case rows {
    [#(generation, now)] -> run(tx, generation, now)
    _ -> Error(error.Internal("prelude"))
  }
}

fn prelude(tx: Tx, schema: p.Schema) -> Result(List(#(Int, Int)), Fault) {
  query(tx, "SELECT pg_catalog.set_config('lock_timeout','750ms',true),
      pg_catalog.set_config('statement_timeout','5s',true),
      pg_catalog.set_config('search_path',$1::text,true),
      (SELECT pg_catalog.count(*) FROM " <> quoted(schema.name) <> ".folio_versions WHERE pg_catalog.starts_with(resource,'engine')),
      pg_catalog.floor(pg_catalog.date_part('epoch',pg_catalog.clock_timestamp())*1000)::bigint,
      pg_catalog.set_config('folio.turn','on',true)", [
    pog.text(quoted(schema.name) <> ",pg_temp"),
  ], {
    use generation <- d.field(3, d.int)
    use now <- d.field(4, d.int)
    d.success(#(generation, now))
  })
  |> result.map_error(fn(fault) {
    case fault {
      // Not installed, or dropped since opening.
      error.Storage("42P01") | error.Storage("3F000") -> error.SchemaChanged
      other -> other
    }
  })
}

const base = [
  "CREATE TABLE folio_versions (version bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, resource text COLLATE \"C\" UNIQUE NOT NULL, shape text NOT NULL)",
  "CREATE TABLE folio_instances (owner text COLLATE \"C\" PRIMARY KEY, revision bigint NOT NULL)",
  "CREATE TABLE folio_journal (id text COLLATE \"C\" PRIMARY KEY, owner text NOT NULL, machine text NOT NULL, command text NOT NULL, moment bigint NOT NULL, result text NOT NULL, detail text NOT NULL, trace json NOT NULL)",
  "CREATE TABLE folio_pending (id text COLLATE \"C\" PRIMARY KEY, due bigint NOT NULL, machine text COLLATE \"C\" NOT NULL, command text COLLATE \"C\" NOT NULL, slot text COLLATE \"C\" UNIQUE)",
  "CREATE INDEX folio_ready ON folio_pending (due,id)",
  "INSERT INTO folio_versions(resource,shape) VALUES ('engine','1')",
]

pub fn pair() -> d.Decoder(#(String, String)) {
  use a <- d.field(0, d.string)
  use b <- d.field(1, d.string)
  d.success(#(a, b))
}

fn spec(r: p.Relation) -> #(String, String) {
  let parent = case r.parent {
    None -> ""
    Some(#(name, _)) -> name
  }
  #("table:" <> r.name, r.shape <> ":" <> parent)
}

fn create(tx: Tx, r: p.Relation) -> Result(Nil, Fault) {
  case r.layout {
    Some(layout) -> {
      let keys = case layout.group {
        None -> [quoted(layout.key)]
        Some(group) -> [quoted(group), quoted(layout.key)]
      }
      let key_defs =
        list.map(keys, fn(name) { name <> " text COLLATE \"C\" NOT NULL" })
      let columns =
        list.map(layout.columns, fn(c) {
          quoted(c.name) <> " " <> p.sql_type(c.kind) <> " NOT NULL"
        })
      exec(
        tx,
        "CREATE TABLE "
          <> quoted(r.name)
          <> " ("
          <> string.join(list.append(key_defs, columns), ",")
          <> ", PRIMARY KEY ("
          <> string.join(keys, ",")
          <> "))",
        [],
      )
      |> result.replace(Nil)
    }
    None -> create_default(tx, r)
  }
}

fn create_default(tx: Tx, r: p.Relation) -> Result(Nil, Fault) {
  exec(
    tx,
    "CREATE TABLE "
      <> quoted(r.name)
      <> " (bucket text COLLATE \"C\" NOT NULL, item text COLLATE \"C\" NOT NULL, value text COLLATE \"C\" NOT NULL, PRIMARY KEY(bucket,item))",
    [],
  )
  |> result.replace(Nil)
}

fn link(tx: Tx, r: p.Relation) -> Result(Nil, Fault) {
  case r.parent {
    None -> Ok(Nil)
    Some(#(parent, _)) ->
      case r.layout {
        Some(p.Layout(Some(group), _, _)) ->
          exec(
            tx,
            "ALTER TABLE "
              <> quoted(r.name)
              <> " ADD CONSTRAINT "
              <> quoted("folio_fk_" <> r.name)
              <> " FOREIGN KEY ("
              <> quoted(group)
              <> ") REFERENCES "
              <> quoted(parent)
              <> " DEFERRABLE INITIALLY DEFERRED",
            [],
          )
          |> result.replace(Nil)
        Some(_) -> Error(error.SchemaChanged)
        None -> {
          use _ <- result.try(
            exec(
              tx,
              "ALTER TABLE "
                <> quoted(r.name)
                <> " ADD CONSTRAINT "
                <> quoted("folio_fk_" <> r.name)
                <> " FOREIGN KEY(bucket,value) REFERENCES "
                <> quoted(parent)
                <> "(bucket,item) DEFERRABLE INITIALLY DEFERRED",
              [],
            ),
          )
          exec(
            tx,
            "CREATE INDEX ON " <> quoted(r.name) <> " (bucket,value)",
            [],
          )
          |> result.replace(Nil)
        }
      }
  }
}

pub fn install(pool: pog.Connection, schema: p.Schema) -> Result(Nil, Fault) {
  use <- retry(5)
  use tx <- transaction(pool)
  use _ <- result.try(
    exec(tx, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", []),
  )
  use _ <- result.try(exec(tx, "SET LOCAL lock_timeout='5s'", []))
  // A role or database search_path must not resolve catalog lookups before
  // the schema scope is applied.
  use _ <- result.try(
    exec(tx, "SET LOCAL search_path TO pg_catalog,pg_temp", []),
  )
  use _ <- result.try(
    exec(tx, "SELECT pg_advisory_xact_lock(hashtextextended($1,879))::text", [
      pog.text(schema.name),
    ]),
  )
  use exists <- result.try(query(
    tx,
    "SELECT EXISTS(SELECT 1 FROM pg_namespace WHERE nspname=$1::text)",
    [pog.text(schema.name)],
    d.at([0], d.bool),
  ))
  use _ <- result.try(case exists {
    [False] -> exec(tx, "CREATE SCHEMA " <> quoted(schema.name), [])
    _ -> Ok(0)
  })
  use _ <- result.try(scope(tx, schema))
  use _ <- result.try(case exists {
    [False] ->
      list.try_each(base, fn(sql) { exec(tx, sql, []) |> result.replace(Nil) })
    _ -> Ok(Nil)
  })
  use previous <- result.try(query(
    tx,
    "SELECT resource,shape FROM folio_versions ORDER BY version",
    [],
    pair(),
  ))
  let wanted = resources(schema)
  case
    compatible(previous, wanted) && list.contains(previous, #("engine", "1"))
  {
    False -> Error(error.SchemaChanged)
    True -> {
      use _ <- result.try(upgrade(tx, previous))
      let additions =
        list.filter(schema.relations, fn(r) {
          !list.contains(previous, spec(r))
        })
      use _ <- result.try(list.try_each(additions, create(tx, _)))
      use _ <- result.try(list.try_each(additions, link(tx, _)))
      use _ <- result.try(
        list.try_each(
          list.filter(wanted, fn(d) { !list.contains(previous, d) }),
          fn(d) {
            exec(
              tx,
              "INSERT INTO folio_versions(resource,shape) VALUES ($1,$2)",
              [
                pog.text(d.0),
                pog.text(d.1),
              ],
            )
            |> result.replace(Nil)
          },
        ),
      )
      catalog(tx, schema)
    }
  }
}

// An installation may hold resources a definition does not declare, added by
// a newer definition. It must not hold an engine resource this library does
// not know, or give a declared name a different shape.
fn compatible(
  installed: List(#(String, String)),
  wanted: List(#(String, String)),
) -> Bool {
  list.all(installed, fn(item) {
    case list.key_find(wanted, item.0) {
      Ok(shape) -> shape == item.1
      Error(Nil) -> !is_engine(item)
    }
  })
}

fn is_engine(item: #(String, String)) -> Bool {
  string.starts_with(item.0, "engine")
}

fn engine(items: List(#(String, String))) -> List(#(String, String)) {
  list.filter(items, is_engine)
}

fn resources(schema: p.Schema) -> List(#(String, String)) {
  let endpoints =
    list.map(schema.contracts, fn(item) { #("machine:" <> item.0, item.1) })
  [
    #("engine", "1"),
    #("engine:delivery", "2"),
    #("engine:retention", "1"),
    #("engine:turn", "1"),
    ..list.append(list.map(schema.relations, spec), endpoints)
  ]
}

fn upgrade(tx: Tx, previous: List(#(String, String))) -> Result(Nil, Fault) {
  use _ <- result.try(case list.contains(previous, #("engine:retention", "1")) {
    True -> Ok(Nil)
    False -> {
      use _ <- result.try(
        exec(
          tx,
          "ALTER TABLE folio_journal ADD COLUMN recorded_at timestamptz NOT NULL DEFAULT statement_timestamp()",
          [],
        ),
      )
      exec(
        tx,
        "CREATE INDEX folio_trace_age ON folio_journal (recorded_at,id) WHERE trace::text <> 'null'",
        [],
      )
      |> result.replace(Nil)
    }
  })
  use _ <- result.try(case list.contains(previous, #("engine:delivery", "2")) {
    True -> Ok(Nil)
    False ->
      exec(
        tx,
        "ALTER TABLE folio_pending ADD COLUMN available bigint NOT NULL DEFAULT 0, ADD COLUMN failures integer NOT NULL DEFAULT 0, ADD COLUMN paused boolean NOT NULL DEFAULT false, ADD COLUMN reason text NOT NULL DEFAULT ''",
        [],
      )
      |> result.replace(Nil)
  })
  // Instances claimed before this step name no turn until their next one.
  case list.contains(previous, #("engine:turn", "1")) {
    True -> Ok(Nil)
    False ->
      exec(
        tx,
        "ALTER TABLE folio_instances ADD COLUMN turn text COLLATE \"C\" CONSTRAINT folio_turn_recorded REFERENCES folio_journal (id) DEFERRABLE INITIALLY DEFERRED",
        [],
      )
      |> result.replace(Nil)
  }
}

// Column signature: name:type, '?' when nullable, '/collation' for
// collatable types, '=default', '+identity' and '!generated'. Domain fields
// never carry defaults, identity or generation. Keys always collate "C".
fn expected_table(r: p.Relation) -> #(String, String, List(String)) {
  case r.layout {
    None -> #(r.name, "bucket:text/C,item:text/C,value:text/C", [
      "bucket",
      "item",
    ])
    Some(layout) -> {
      let keys = case layout.group {
        None -> [layout.key]
        Some(g) -> [g, layout.key]
      }
      let fields =
        list.append(
          list.map(keys, fn(name) { name <> ":text/C" }),
          list.map(layout.columns, fn(c) {
            let kind = p.sql_type(c.kind)
            c.name
            <> ":"
            <> kind
            <> case kind {
              "text" -> "/default"
              _ -> ""
            }
          }),
        )
      #(r.name, string.join(fields, ","), keys)
    }
  }
}

const system_tables = [
  #("folio_versions", "version:bigint+a,resource:text/C,shape:text/default", [
    "version",
  ]),
  #("folio_instances", "owner:text/C,revision:bigint,turn:text?/C", ["owner"]),
  #(
    "folio_pending",
    "id:text/C,due:bigint,machine:text/C,command:text/C,slot:text?/C,available:bigint=0,failures:integer=0,paused:boolean=false,reason:text/default=''::text",
    ["id"],
  ),
  #(
    "folio_journal",
    "id:text/C,owner:text/default,machine:text/default,command:text/default,moment:bigint,result:text/default,detail:text/default,trace:json,recorded_at:timestamp with time zone=statement_timestamp()",
    ["id"],
  ),
]

// Indexes that serve correctness or the engine's hot paths. Extra ordinary
// indexes are allowed; extra unique ones change write semantics and are not.
const system_indexes = [
  #("folio_pending", "u|slot/C|btree"),
  #("folio_versions", "u|resource/C|btree"),
  #("folio_pending", "i|due,id/C|btree"),
  #("folio_journal", "i|recorded_at,id/C|btree|partial"),
]

const system_constraints = [
  #("folio_instances", "f|turn|folio_journal"),
  #("folio_pending", "u|slot|"),
  #("folio_versions", "u|resource|"),
]

fn sorted(items: List(#(String, String))) -> List(String) {
  list.map(items, fn(i) { i.0 <> "|" <> i.1 })
  |> list.sort(string.compare)
}

// Validate the actual storage contract in addition to the declaration log.
// A renamed column, dropped key or missing link must fail before serving.
fn catalog(tx: Tx, schema: p.Schema) -> Result(Nil, Fault) {
  let args = [pog.text(schema.name)]
  // Functions and operators in the Folio schema can win overload resolution
  // over pg_catalog for unqualified engine SQL, so none are allowed there.
  use shadows <- result.try(query(
    tx,
    "
    SELECT (SELECT count(*) FROM pg_catalog.pg_proc WHERE pronamespace=ns.oid)
      + (SELECT count(*) FROM pg_catalog.pg_operator WHERE oprnamespace=ns.oid)
    FROM pg_catalog.pg_namespace ns WHERE ns.nspname=$1::text",
    args,
    d.at([0], d.int),
  ))
  use found <- result.try(query(
    tx,
    "
    SELECT c.relname::text,
      string_agg(a.attname||':'||pg_catalog.format_type(a.atttypid,a.atttypmod)||
        CASE WHEN a.attnotnull THEN '' ELSE '?' END||
        coalesce('/'||co.collname,'')||
        coalesce('='||pg_catalog.pg_get_expr(df.adbin,df.adrelid),'')||
        CASE WHEN a.attidentity IN ('a','d') THEN '+'||a.attidentity::text ELSE '' END||
        CASE WHEN a.attgenerated::text<>'' THEN '!'||a.attgenerated::text ELSE '' END,
        ',' ORDER BY a.attnum)||
      CASE WHEN c.relpersistence='p' THEN '' ELSE '|unlogged' END||
      CASE WHEN c.relrowsecurity THEN '|rls' ELSE '' END
    FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace ns ON c.relnamespace=ns.oid
    JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped
    LEFT JOIN pg_catalog.pg_collation co ON co.oid=a.attcollation
    LEFT JOIN pg_catalog.pg_attrdef df ON df.adrelid=a.attrelid AND df.adnum=a.attnum
    WHERE ns.nspname=$1::text AND c.relkind='r'
    GROUP BY c.oid,c.relname,c.relpersistence,c.relrowsecurity",
    args,
    pair(),
  ))
  use constraints <- result.try(query(
    tx,
    "
    SELECT c.relname::text, k.contype::text||'|'||
      coalesce((SELECT string_agg(a.attname,',' ORDER BY x.ord)
        FROM unnest(k.conkey) WITH ORDINALITY x(n,ord)
        JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum=x.n),'')||'|'||
      CASE WHEN k.contype<>'f' THEN ''
        WHEN k.conname IN ('folio_fk_'||c.relname,'folio_turn_recorded') AND k.condeferrable AND k.condeferred AND k.confdeltype='a' AND k.confupdtype='a'
          AND k.confmatchtype='s' AND k.confkey=(SELECT conkey FROM pg_catalog.pg_constraint
            WHERE conrelid=t.oid AND contype='p') THEN t.relname::text
        ELSE '?' END||
      CASE WHEN k.convalidated AND (k.contype='f' OR NOT k.condeferrable) THEN '' ELSE '|unsafe' END
    FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_class c ON k.conrelid=c.oid
    JOIN pg_catalog.pg_namespace ns ON ns.oid=c.relnamespace
    LEFT JOIN pg_catalog.pg_class t ON t.oid=k.confrelid AND t.relnamespace=ns.oid
    WHERE ns.nspname=$1::text AND k.contype IN ('f','p','u','x')",
    args,
    pair(),
  ))
  use indexes <- result.try(query(
    tx,
    "
    SELECT c.relname::text,
      CASE WHEN i.indisprimary THEN 'p' WHEN i.indisunique THEN 'u' ELSE 'i' END||'|'||
      coalesce((SELECT string_agg(coalesce(a.attname::text,'?')||coalesce('/'||co.collname,'')||
          CASE WHEN o.opcdefault THEN '' ELSE '#' END,',' ORDER BY x.ord)
        FROM unnest(i.indkey::int2[],i.indcollation::oid[],i.indclass::oid[])
          WITH ORDINALITY x(n,coll,cls,ord)
        LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum=x.n AND x.n>0
        LEFT JOIN pg_catalog.pg_collation co ON co.oid=x.coll
        LEFT JOIN pg_catalog.pg_opclass o ON o.oid=x.cls),'')||'|'||m.amname||
      CASE WHEN i.indpred IS NULL THEN '' ELSE '|partial' END||
      CASE WHEN i.indisvalid AND i.indisready AND i.indislive AND i.indimmediate
        THEN '' ELSE '|unusable' END||
      CASE WHEN coalesce((pg_catalog.to_jsonb(i)->>'indnullsnotdistinct')::bool,false)
        THEN '|nulls' ELSE '' END
    FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid=i.indrelid
    JOIN pg_catalog.pg_namespace ns ON ns.oid=c.relnamespace
    JOIN pg_catalog.pg_class ix ON ix.oid=i.indexrelid
    JOIN pg_catalog.pg_am m ON m.oid=ix.relam
    WHERE ns.nspname=$1::text",
    args,
    pair(),
  ))
  let tables =
    list.append(system_tables, list.map(schema.relations, expected_table))
  let names = list.map(tables, fn(t) { t.0 })
  let owned = fn(rows: List(#(String, String))) {
    list.filter(rows, fn(row) { list.contains(names, row.0) })
  }
  let keyed = fn(t: #(String, String, List(String))) {
    let shown = case t.0 {
      "folio_versions" -> t.2
      _ -> list.map(t.2, fn(k) { k <> "/C" })
    }
    #(t.0, "p|" <> string.join(shown, ",") <> "|btree")
  }
  let unique = list.append(list.map(tables, keyed), system_indexes)
  let children =
    list.filter_map(schema.relations, fn(r) {
      case r.parent, r.layout {
        Some(_), None -> Ok(#(r.name, "i|bucket/C,value/C|btree"))
        _, _ -> Error(Nil)
      }
    })
  let foreign =
    list.filter_map(schema.relations, fn(r) {
      case r.parent, r.layout {
        None, _ -> Error(Nil)
        Some(#(target, _)), Some(p.Layout(Some(group), _, _)) ->
          Ok(#(r.name, "f|" <> group <> "|" <> target))
        Some(#(target, _)), _ -> Ok(#(r.name, "f|bucket,value|" <> target))
      }
    })
  let keys =
    list.map(tables, fn(t) { #(t.0, "p|" <> string.join(t.2, ",") <> "|") })
  let expected_constraints = list.flatten([keys, system_constraints, foreign])
  let indexes = owned(indexes)
  case
    shadows == [0]
    && list.all(tables, fn(t) { list.contains(found, #(t.0, t.1)) })
    && sorted(owned(constraints)) == sorted(expected_constraints)
    && list.all(list.append(unique, children), list.contains(indexes, _))
    && list.all(indexes, fn(i) {
      string.starts_with(i.1, "i|") || list.contains(unique, i)
    })
  {
    True -> Ok(Nil)
    False -> Error(error.SchemaChanged)
  }
}

pub fn verify(pool: pog.Connection, schema: p.Schema) -> Result(Nil, Fault) {
  use tx, _, _ <- scoped(pool, schema)
  use _ <- result.try(catalog(tx, schema))
  use previous <- result.try(query(
    tx,
    "SELECT resource,shape FROM folio_versions",
    [],
    pair(),
  ))
  let wanted = resources(schema)
  case
    list.all(wanted, fn(d) { list.contains(previous, d) })
    && compatible(previous, wanted)
  {
    True -> Ok(Nil)
    False -> Error(error.SchemaChanged)
  }
}
