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

pub opaque type Tx {
  Tx(conn: pog.Connection)
}

fn classify(e: pog.QueryError) -> Fault {
  case e {
    pog.PostgresqlError("40001", _, _)
    | pog.PostgresqlError("40P01", _, _)
    | pog.PostgresqlError("55P03", _, _) -> error.Conflict
    pog.PostgresqlError(code, _, _) -> error.Storage(code)
    pog.ConstraintViolated(_, constraint, _) -> error.Constraint(constraint)
    pog.UnexpectedResultType(_) -> error.Corrupt("sql row")
    pog.ConnectionUnavailable | pog.QueryTimeout -> error.Busy
    _ -> error.Storage("query parameters")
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

fn transaction(
  pool: pog.Connection,
  work: fn(Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  use <- checkout_guard()
  // Only a callback that returned Ok can have sent COMMIT. The callback
  // runs synchronously in this process. Drain its private marker on every
  // normal return, including a failed BEGIN or ROLLBACK.
  let marker = process.new_subject()
  let response =
    pog.transaction(pool, fn(c) {
      use value <- result.map(work(Tx(c)))
      process.send(marker, Nil)
      value
    })
  let committing = process.receive(marker, 0) == Ok(Nil)
  case response {
    Ok(value) -> Ok(value)
    Error(pog.TransactionRolledBack(f)) -> Error(f)
    Error(pog.TransactionQueryError(pog.QueryTimeout))
    | Error(pog.TransactionQueryError(pog.ConnectionUnavailable))
    | Error(pog.TransactionQueryError(pog.PostgresqlError("57P01", _, _)))
    | Error(pog.TransactionQueryError(pog.PostgresqlError("08" <> _, _, _))) ->
      case committing {
        True -> Error(error.Uncertain)
        False -> Error(error.Conflict)
      }
    Error(pog.TransactionQueryError(e)) -> Error(classify(e))
  }
}

fn scope(tx: Tx, schema: p.Schema) -> Result(Int, Fault) {
  exec(tx, "SET LOCAL search_path TO " <> quoted(schema.name) <> ",pg_temp", [])
}

fn retry(remaining: Int, run: fn() -> Result(a, Fault)) -> Result(a, Fault) {
  case run() {
    Error(error.Conflict) if remaining > 1 -> {
      process.sleep(int.random(2 + { 6 - remaining } * { 6 - remaining }))
      retry(remaining - 1, run)
    }
    Error(error.Conflict) -> Error(error.Busy)
    other -> other
  }
}

@external(erlang, "folio_admission", "with_slot")
fn slot(
  scope: #(pog.Connection, String),
  work: fn() -> Result(a, Fault),
) -> Result(a, Fault)

pub fn serial(
  pool: pog.Connection,
  schema: p.Schema,
  run: fn(Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  use <- retry(5)
  use <- slot(#(pool, schema.name))
  use tx <- transaction(pool)
  use _ <- result.try(
    exec(tx, "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", []),
  )
  use _ <- result.try(exec(tx, "SET LOCAL lock_timeout='750ms'", []))
  use _ <- result.try(exec(tx, "SET LOCAL statement_timeout='5s'", []))
  use _ <- result.try(scope(tx, schema))
  run(tx)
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
    list.all(previous, fn(d) { list.contains(wanted, d) })
    && list.contains(previous, #("engine", "1"))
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

fn resources(schema: p.Schema) -> List(#(String, String)) {
  let endpoints =
    list.map(schema.contracts, fn(item) { #("machine:" <> item.0, item.1) })
  [
    #("engine", "1"),
    #("engine:delivery", "2"),
    #("engine:retention", "1"),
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
  case list.contains(previous, #("engine:delivery", "2")) {
    True -> Ok(Nil)
    False ->
      exec(
        tx,
        "ALTER TABLE folio_pending ADD COLUMN available bigint NOT NULL DEFAULT 0, ADD COLUMN failures integer NOT NULL DEFAULT 0, ADD COLUMN paused boolean NOT NULL DEFAULT false, ADD COLUMN reason text NOT NULL DEFAULT ''",
        [],
      )
      |> result.replace(Nil)
  }
}

fn expected_table(r: p.Relation) -> #(String, String) {
  case r.layout {
    None -> #(r.name, "bucket:text,item:text,value:text|bucket,item")
    Some(layout) -> {
      let keys = case layout.group {
        None -> [layout.key]
        Some(g) -> [g, layout.key]
      }
      let fields =
        list.append(
          list.map(keys, fn(name) { name <> ":text" }),
          list.map(layout.columns, fn(c) { c.name <> ":" <> p.sql_type(c.kind) }),
        )
      #(r.name, string.join(fields, ",") <> "|" <> string.join(keys, ","))
    }
  }
}

const system_tables = [
  #("folio_versions", "version:bigint,resource:text,shape:text|version"),
  #("folio_instances", "owner:text,revision:bigint|owner"),
  #(
    "folio_pending",
    "id:text,due:bigint,machine:text,command:text,slot:text?,available:bigint,failures:integer,paused:boolean,reason:text|id",
  ),
  #(
    "folio_journal",
    "id:text,owner:text,machine:text,command:text,moment:bigint,result:text,detail:text,trace:json,recorded_at:timestamp with time zone|id",
  ),
]

// Validate the actual storage contract in addition to the declaration log.
// A renamed column, dropped key or missing link must fail before serving.
fn catalog(tx: Tx, schema: p.Schema) -> Result(Nil, Fault) {
  let args = [pog.text(schema.name)]
  use found <- result.try(query(
    tx,
    "
    SELECT c.relname::text,
      string_agg(a.attname||':'||format_type(a.atttypid,a.atttypmod)||
        CASE WHEN a.attnotnull THEN '' ELSE '?' END,',' ORDER BY a.attnum) || '|' ||
      coalesce((SELECT string_agg(k.attname,',' ORDER BY ord)
        FROM pg_constraint pk, unnest(pk.conkey) WITH ORDINALITY x(n,ord)
        JOIN pg_attribute k ON k.attrelid=c.oid AND k.attnum=x.n
        WHERE pk.conrelid=c.oid AND pk.contype='p'),'')
    FROM pg_class c JOIN pg_namespace ns ON c.relnamespace=ns.oid
    JOIN pg_attribute a ON a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped
    WHERE ns.nspname=$1::text AND c.relkind='r'
    GROUP BY c.oid,c.relname",
    args,
    pair(),
  ))
  let wanted =
    list.append(system_tables, list.map(schema.relations, expected_table))
  use links <- result.try(query(
    tx,
    "
    SELECT k.conname::text, c.relname||'|'||
      (SELECT string_agg(a.attname,',' ORDER BY x.ord) FROM unnest(k.conkey) WITH ORDINALITY x(n,ord)
       JOIN pg_attribute a ON a.attrelid=c.oid AND a.attnum=x.n)
      ||'|'||coalesce(t.relname::text,'')
    FROM pg_constraint k JOIN pg_class c ON k.conrelid=c.oid
    JOIN pg_namespace ns ON ns.oid=c.relnamespace
    LEFT JOIN pg_class t ON t.oid=k.confrelid AND t.relnamespace=ns.oid
    WHERE ns.nspname=$1::text AND k.convalidated AND
      ((k.contype='f' AND k.condeferrable AND k.condeferred AND k.confdeltype='a' AND k.confupdtype='a'
        AND k.confkey=(SELECT conkey FROM pg_constraint WHERE conrelid=t.oid AND contype='p'))
        OR (k.contype='u' AND NOT k.condeferrable))",
    args,
    pair(),
  ))
  let foreign =
    list.filter_map(schema.relations, fn(r) {
      case r.parent, r.layout {
        None, _ -> Error(Nil)
        Some(#(target, _)), Some(p.Layout(Some(group), _, _)) ->
          Ok(#("folio_fk_" <> r.name, r.name <> "|" <> group <> "|" <> target))
        Some(#(target, _)), _ ->
          Ok(#("folio_fk_" <> r.name, r.name <> "|bucket,value|" <> target))
      }
    })
  let unique = [
    #("folio_pending_slot_key", "folio_pending|slot|"),
    #("folio_versions_resource_key", "folio_versions|resource|"),
  ]
  case
    list.all(wanted, fn(t) { list.contains(found, t) })
    && list.all(list.append(unique, foreign), fn(f) { list.contains(links, f) })
  {
    True -> Ok(Nil)
    False -> Error(error.SchemaChanged)
  }
}

pub fn verify(pool: pog.Connection, schema: p.Schema) -> Result(Nil, Fault) {
  use tx <- serial(pool, schema)
  use _ <- result.try(catalog(tx, schema))
  use previous <- result.try(query(
    tx,
    "SELECT resource,shape FROM folio_versions",
    [],
    pair(),
  ))
  let wanted = resources(schema)
  case
    list.length(previous) == list.length(wanted)
    && list.all(wanted, fn(d) { list.contains(previous, d) })
  {
    True -> Ok(Nil)
    False -> Error(error.SchemaChanged)
  }
}
