import folio/port
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/result
import installed as cluster
import mapped/installed
import mapped/mixed
import pog

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let app =
    mixed.new(
      port.postgres(
        load: fn(db, _) {
          use n <- result.map(port.one(
            pog.query("SELECT count(*) FROM mixed.adds")
            |> pog.returning(d.at([0], d.int))
            |> pog.execute(db),
          ))
          #(n, Nil)
        },
        save: fn(db, s) {
          pog.query("INSERT INTO mixed.adds VALUES ($1)")
          |> pog.parameter(pog.text(s.command))
          |> pog.execute(db)
          |> port.wrote(rows: 1)
        },
      ),
    )
  let assert Ok(s) = installed.store(app.definition, pool)
  cluster.execute(pool, "CREATE TABLE mixed.adds (id text PRIMARY KEY)")
  mixed.scenario(s, app)
  let assert 1 = cluster.number(pool, "SELECT count(*) FROM mixed.adds")
  io.println(
    "postgres: a mapped workflow and a written port shared one definition",
  )
}
