//// Use immutable snapshots in tests and the same submit contract on PostgreSQL.

import folio
import folio/context
import folio/data
import folio/error.{type Fault}
import folio/workflow
import gleam/erlang/process
import pog

pub type Store(mode) =
  folio.Store(mode)

pub fn memory(definition: context.Definition) -> Store(folio.Memory) {
  folio.memory(definition)
}

pub fn submit(
  store: Store(m),
  id: String,
  now: Int,
  address: workflow.Address(c, a, r),
  command: c,
) -> Result(#(Store(m), folio.Outcome(a, r)), Fault) {
  folio.submit(store, id, now, address, command)
}

pub fn inspect(store: Store(m), read: data.Read(a)) -> Result(a, Fault) {
  folio.inspect(store, read)
}

pub fn ready(
  store: Store(m),
  now: Int,
  limit: Int,
) -> Result(List(folio.Ticket), Fault) {
  folio.ready(store, now, limit)
}

pub fn deliver(
  store: Store(m),
  ticket: folio.Ticket,
  now: Int,
) -> Result(Store(m), Fault) {
  folio.deliver(store, ticket, now)
}

/// Run during deployment under the schema owner. Applies compatible
/// additions under the context migration lock, including engine upgrades.
pub fn migrate(
  definition: context.Definition,
  pool: process.Name(pog.Message),
) -> Result(Nil, Fault) {
  folio.migrate(definition, pool)
}

/// Check contracts and live schema, then open without DDL privileges.
pub fn open(
  definition: context.Definition,
  pool: process.Name(pog.Message),
) -> Result(Store(folio.Postgres), Fault) {
  folio.open(definition, pool)
}
