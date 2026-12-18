import gleam/dynamic/decode
import gleam/list
import gleam/result
import pog
import shire
import shire/contract
import shire/system.{type StateMachine}
import shire_conformance/support/approvals.{Approve}
import shire_conformance/support/origin.{type Origin, Origin}

/// An application's own tables, in its schema: its `approvals`, and
/// `to_send`, what it still has to send for them.
pub type App {
  App(pool: pog.Connection, schema: String)
}

pub type ToSend {
  ToSend(id: String, run: String, by: String)
}

type Approvals =
  StateMachine(
    approvals.State,
    approvals.Command,
    shire.NoTimer,
    Nil,
    approvals.Refusal,
    Origin,
  )

/// The application's own write, and in the same transaction the command
/// still to send for it, under the approval's own id.
pub fn approve(
  app: App,
  id: String,
  run: String,
  by: String,
) -> Result(Nil, pog.TransactionError(pog.QueryError)) {
  use tx <- pog.transaction(app.pool)
  use _ <- result.try(insert(app, tx, "approvals", ToSend(id:, run:, by:)))
  insert(app, tx, "to_send", ToSend(id:, run:, by:))
}

/// Send each command still to send, under its approval's id, and mark it
/// sent once answered; anything else is sent again on the next pass.
pub fn send_pending(app: App, approvals: Approvals) -> Nil {
  list.each(still_to_send(app), fn(to_send) {
    case send(approvals, to_send) {
      True -> mark_sent(app, to_send.id)
      False -> Nil
    }
  })
}

/// Send one command, and say whether it was answered: applied or refused.
pub fn send(approvals: Approvals, to_send: ToSend) -> Bool {
  let origin = Origin(by: to_send.by, because: "approved on the screen")
  let command = Approve(run: to_send.run, by: to_send.by)
  case system.send(approvals, contract.id(to_send.id), origin, command) {
    shire.Applied(_) | shire.Refused(_) -> True
    _ -> False
  }
}

pub fn still_to_send(app: App) -> List(ToSend) {
  let rows =
    pog.query(
      "SELECT id, run, by FROM " <> table(app, "to_send") <> " ORDER BY id",
    )
    |> pog.returning({
      use id <- decode.field(0, decode.string)
      use run <- decode.field(1, decode.string)
      use by <- decode.field(2, decode.string)
      decode.success(ToSend(id:, run:, by:))
    })
    |> pog.execute(app.pool)
  case rows {
    Ok(returned) -> returned.rows
    Error(_) -> []
  }
}

pub fn mark_sent(app: App, id: String) -> Nil {
  let _ =
    pog.query("DELETE FROM " <> table(app, "to_send") <> " WHERE id = $1")
    |> pog.parameter(pog.text(id))
    |> pog.execute(app.pool)
  Nil
}

fn insert(
  app: App,
  tx: pog.Connection,
  name: String,
  row: ToSend,
) -> Result(Nil, pog.QueryError) {
  pog.query(
    "INSERT INTO " <> table(app, name) <> " (id, run, by) VALUES ($1, $2, $3)",
  )
  |> pog.parameter(pog.text(row.id))
  |> pog.parameter(pog.text(row.run))
  |> pog.parameter(pog.text(row.by))
  |> pog.execute(tx)
  |> result.replace(Nil)
}

fn table(app: App, name: String) -> String {
  "\"" <> app.schema <> "\"." <> name
}
