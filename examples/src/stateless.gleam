//// The port of a workflow that keeps no data of its own: it only queues
//// work, or its receipt is all the record it needs. A context of such
//// workflows alone has no tables besides Folio's, and stays at revision 0.

import folio/port.{type Port, type Postgres}

pub fn postgres() -> Port(Postgres, command, Nil, Nil, change) {
  port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(_, _) { Ok(Nil) })
}
