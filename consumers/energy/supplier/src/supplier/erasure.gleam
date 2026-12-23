//// One household deleted from every context: the application's own rows, and
//// what Shire keeps of its commands, letters and events.

import billing
import billing/postgres as bills
import contracts
import contracts/ids.{Household}
import contracts/postgres as sales
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import metering
import metering/postgres as meters
import shire/error.{type Fault}
import shire/port.{type Postgres}
import shire/runtime.{type Erasure, type Outcome, type Store, Erasure}
import shire/workflow.{type Address}
import supplier.{type Supplier, Stores}

pub type Context {
  Context(
    name: String,
    store: Store(Postgres),
    /// Whether the application has rows of the household, and whether it refuses
    /// to delete them now.
    look: fn(String) -> Result(#(Bool, Bool), Fault),
    /// Deletes them, in a turn under this ID.
    close: fn(String, String) -> Result(Outcome(Nil, Nil), Fault),
    /// What `runtime.erase` asks.
    about: fn(String) -> fn(String, String, Timestamp) -> Result(Bool, Nil),
  )
}

pub fn contexts(app: Supplier) -> List(Context) {
  let Stores(metering:, contracts:, billing:) = app.stores
  [
    Context(
      "contracts",
      contracts,
      look: fn(household) {
        use found <- result.map(sales.closing(contracts, Household(household)))
        #(found.0, { found.1 }.is_switching)
      },
      close: fn(id, household) {
        submit(contracts, id, app.contracts.closing, Household(household))
      },
      about: fn(household) { contracts.about(Household(household)) },
    ),
    Context(
      "metering",
      metering,
      look: fn(household) {
        runtime.read(metering, meters.closing(_, household))
      },
      close: fn(id, household) {
        submit(metering, id, app.metering.closing, household)
      },
      about: metering.about,
    ),
    Context(
      "billing",
      billing,
      look: fn(household) {
        use is_known <- result.map({
          use db <- runtime.read(billing)
          bills.is_known(db, household)
        })
        #(is_known, False)
      },
      close: fn(id, household) {
        submit(billing, id, app.billing.closing, household)
      },
      about: billing.about,
    ),
  ]
}

fn submit(
  store: Store(Postgres),
  id: String,
  closing: Address(household, Nil, Nil),
  household: household,
) -> Result(Outcome(Nil, Nil), Fault) {
  use turn <- result.map(runtime.submit(store, id, closing, household))
  turn.1
}

pub type Pass {
  /// In this context something is under way that has to end first. All are asked
  /// before the first one deletes, so nothing was erased anywhere. If it only
  /// began since then, those before it in the list have deleted their rows, and
  /// the next pass goes on.
  Refused(by: String)
  Erased(List(#(String, Erasure)))
}

/// Run it again, each time under another ID, until `is_over`. Before, stop what
/// is new about the household. What waits must be delivered first, and that may
/// bring rows back. The ID must not name the household: it is left as a digest.
pub fn pass(
  contexts: List(Context),
  household: String,
  under id: String,
) -> Result(Pass, Fault) {
  use refused <- result.try(refuses(contexts, household))
  use closed <- result.try(case refused {
    Some(name) -> Ok(Error(name))
    None -> close(contexts, household, id)
  })
  case closed {
    Error(name) -> Ok(Refused(name))
    Ok(Nil) -> {
      use erased <- result.map(
        list.try_map(contexts, fn(context) {
          runtime.erase(context.store, context.about(household))
          |> result.map(fn(erasure) { #(context.name, erasure) })
        }),
      )
      Erased(erased)
    }
  }
}

/// The name of the first context that would refuse now.
fn refuses(
  contexts: List(Context),
  household: String,
) -> Result(Option(String), Fault) {
  use refused, context <- list.try_fold(contexts, None)
  use #(_, refuses) <- result.map(context.look(household))
  case refused, refuses {
    None, True -> Some(context.name)
    _, _ -> refused
  }
}

/// The name of the first context that refuses is the error.
fn close(
  contexts: List(Context),
  household: String,
  id: String,
) -> Result(Result(Nil, String), Fault) {
  case contexts {
    [] -> Ok(Ok(Nil))
    [context, ..others] -> {
      use #(is_known, _) <- result.try(context.look(household))
      use outcome <- result.try(case is_known {
        True -> context.close(id, household)
        False -> Ok(runtime.Accepted(Nil))
      })
      case outcome {
        runtime.Accepted(Nil) -> close(others, household, id)
        runtime.Refused(Nil) | runtime.Owed -> Ok(Error(context.name))
      }
    }
  }
}

/// Nothing was found, and nothing is under way that could bring it back.
pub fn is_over(pass: Pass) -> Bool {
  case pass {
    Refused(_) -> False
    Erased(all) -> list.all(all, fn(one) { one.1 == Erasure(0, [], []) })
  }
}
