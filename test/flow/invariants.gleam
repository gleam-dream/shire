//// The reference flow's business invariants, as the reconciliation's own
//// checks: each reads the states of the contexts it is about (and one,
//// the outside issuer's record) and names what is wrong, and where.

import canton/contract.{type Partition}
import canton/system.{type Context, type Invariant}
import canton/workflow.{type Run}
import flow/credit
import flow/ledger
import flow/notifier
import flow/numbers
import flow/order
import flow/outside
import flow/payment
import flow/points
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import support/flows
import support/origin.{type Origin}

pub type Orders =
  Context(
    Run(order.State, order.Command),
    order.Command,
    Nil,
    order.Refusal,
    Origin,
  )

/// What the invariants read: the contexts, and the partitions of each.
pub type Scope {
  Scope(
    /// What the outside issuer authorized, by key.
    authorizations: fn() -> Dict(String, outside.Issue),
    orders: Orders,
    numbers: Context(
      numbers.State,
      numbers.Command,
      numbers.Answer,
      numbers.Refusal,
      Origin,
    ),
    credit: Context(credit.State, credit.Command, Nil, credit.Refusal, Origin),
    payment: Context(
      payment.State,
      payment.Command,
      Nil,
      payment.Refusal,
      Origin,
    ),
    ledger: Context(ledger.State, ledger.Command, Nil, ledger.Refusal, Origin),
    notifier: Context(
      Run(notifier.State, notifier.Command),
      notifier.Command,
      Nil,
      notifier.Refusal,
      Origin,
    ),
    points: Option(
      Context(points.State, points.Command, Nil, points.Refusal, Origin),
    ),
    series: List(String),
    customers: List(String),
    order_keys: List(String),
  )
}

fn parts(keys: List(String)) -> List(Partition) {
  list.map(keys, contract.partition)
}

fn by_key(read: List(#(Partition, a))) -> Dict(String, a) {
  list.map(read, fn(one) { #(contract.partition_text(one.0), one.1) })
  |> dict.from_list
}

fn states(ctx, keys) {
  system.view(of: ctx, partitions: parts(keys), by: system.read)
}

/// Where each order stands, by its key.
pub fn runs(
  scope: Scope,
) -> system.View(List(#(Partition, Run(order.State, order.Command)))) {
  states(scope.orders, scope.order_keys)
}

/// The order an order key ended as, if it ended.
fn ended(runs: Dict(String, Run(order.State, order.Command)), key: String) {
  case dict.get(runs, key) {
    Ok(workflow.Run(state: order.Done(outcome), ..)) -> Some(outcome)
    _ -> None
  }
}

/// Every invariant. `settled`: nothing is in flight, so the money of
/// every customer adds up.
pub fn all(scope: Scope, settled settled: Bool) -> List(Invariant) {
  list.flatten([
    [
      credit_within_limit(scope),
      numbers_used_once(scope),
      issued_number_is_its_hold(scope),
      confirmed_never_undone(scope),
      issued_once_outside(scope),
      flows.deadlines_armed(scope.orders, parts(scope.order_keys)),
      flows.deadlines_armed(scope.notifier, parts(scope.order_keys)),
    ],
    case settled {
      True -> [
        orders_settled(scope),
        customers_add_up(scope),
        listeners_apply_once(scope),
      ]
      False -> []
    },
  ])
}

/// Held and used credit never exceed the limit, unless a lowered limit
/// left only used credit above it.
pub fn credit_within_limit(scope: Scope) -> Invariant {
  system.invariant(
    named: "credit held and used never exceed the limit",
    over: states(scope.credit, scope.customers),
    check: fn(read) {
      list.filter_map(read, fn(one) {
        let #(customer, line) = one
        let over = credit.held(line) + credit.used(line) > line.limit
        case over && credit.held(line) > 0 {
          True ->
            Ok(
              contract.partition_text(customer)
              <> ": limit "
              <> int.to_string(line.limit)
              <> ", held "
              <> int.to_string(credit.held(line))
              <> ", used "
              <> int.to_string(credit.used(line)),
            )
          False -> Error(Nil)
        }
      })
    },
  )
}

/// Every number held or used belongs to a live order or to the order that
/// issued it; a voided one to an order abandoned.
pub fn numbers_used_once(scope: Scope) -> Invariant {
  system.invariant(
    named: "a number is used once or released",
    over: system.both(states(scope.numbers, scope.series), runs(scope)),
    check: fn(read) {
      let #(series, runs) = read
      let runs = by_key(runs)
      list.flat_map(series, fn(one) {
        dict.to_list({ one.1 }.taken)
        |> list.filter_map(fn(taken) {
          let #(n, numbers.Entry(order:, status:)) = taken
          let wrong = case status, ended(runs, order) {
            numbers.Voided, Some(order.Abandoned(..)) -> False
            numbers.Voided, _ -> True
            numbers.Used, Some(order.Issued(m)) -> m != n
            _, Some(_) -> True
            _, None -> !dict.has_key(runs, order)
          }
          case wrong {
            True ->
              Ok(
                "number "
                <> int.to_string(n)
                <> " "
                <> status_text(status)
                <> " by "
                <> order
                <> ", which stands otherwise",
              )
            False -> Error(Nil)
          }
        })
      })
    },
  )
}

fn status_text(status: numbers.Status) -> String {
  case status {
    numbers.Held -> "held"
    numbers.Used -> "used"
    numbers.Voided -> "voided"
  }
}

/// An order issued with number n: its series used n for it.
pub fn issued_number_is_its_hold(scope: Scope) -> Invariant {
  system.invariant(
    named: "an issued number is its hold's",
    over: system.both(states(scope.numbers, scope.series), runs(scope)),
    check: fn(read) {
      let #(series, runs) = read
      // Numbers of every series: an order's number is in its own series.
      let taken =
        list.flat_map(series, fn(one) { dict.to_list({ one.1 }.taken) })
      list.filter_map(runs, fn(one) {
        let key = contract.partition_text(one.0)
        case { one.1 }.state {
          order.Done(order.Issued(n)) ->
            case
              list.any(taken, fn(entry) {
                entry == #(n, numbers.Entry(order: key, status: numbers.Used))
              })
            {
              True -> Error(Nil)
              False ->
                Ok(
                  key
                  <> " issued number "
                  <> int.to_string(n)
                  <> ", not its own",
                )
            }
          _ -> Error(Nil)
        }
      })
    },
  )
}

/// Used credit and captured money are given back only to an order a
/// person abandoned.
pub fn confirmed_never_undone(scope: Scope) -> Invariant {
  system.invariant(
    named: "what is confirmed is never undone but by a person",
    over: system.both(
      system.both(
        states(scope.credit, scope.customers),
        states(scope.payment, scope.customers),
      ),
      runs(scope),
    ),
    check: fn(read) {
      let #(#(lines, methods), runs) = read
      let runs = by_key(runs)
      let restored =
        list.flat_map(lines, fn(one) {
          list.filter_map({ one.1 }.holds, fn(hold) {
            case hold.status {
              credit.Restored -> Ok(#("credit", hold.order))
              _ -> Error(Nil)
            }
          })
        })
      let refunded =
        list.flat_map(methods, fn(one) {
          list.filter_map({ one.1 }.charges, fn(charge) {
            case charge.status {
              payment.Refunded -> Ok(#("payment", charge.order))
              _ -> Error(Nil)
            }
          })
        })
      list.filter_map(list.append(restored, refunded), fn(one) {
        case ended(runs, one.1) {
          Some(order.Abandoned(..)) -> Error(Nil)
          _ ->
            Ok(one.0 <> " gave back " <> one.1 <> ", which no person abandoned")
        }
      })
    },
  )
}

/// The issuer authorized each order at most once, and every order issued
/// exactly once; an order a person recorded as never issued, never.
pub fn issued_once_outside(scope: Scope) -> Invariant {
  // An outside system is not a context: the view reads it through a
  // context's handle it never uses (see the findings).
  let issuer =
    system.view(
      of: scope.orders,
      partitions: [contract.partition("issuer")],
      by: fn(_, _) { Ok(scope.authorizations()) },
    )
  system.invariant(
    named: "issue authorizations are one per order issued",
    over: system.both(issuer, runs(scope)),
    check: fn(read) {
      let #(issuer, runs) = read
      let authorized =
        list.flat_map(issuer, fn(one) { dict.values(one.1) })
        |> list.map(fn(issue) { issue.order })
      list.filter_map(runs, fn(one) {
        let key = contract.partition_text(one.0)
        let count = list.count(authorized, fn(order) { order == key })
        let wrong = case { one.1 }.state {
          order.Done(order.Issued(_)) -> count != 1
          _ -> count > 1
        }
        case wrong {
          True -> Ok(key <> " authorized " <> int.to_string(count) <> " times")
          False -> Error(Nil)
        }
      })
    },
  )
}

/// Every order ended in one outcome or waits on a person; an order issued
/// holds its money where it says, posted once, its points once, its
/// customer told or with a person; an order that ended otherwise holds
/// nothing.
pub fn orders_settled(scope: Scope) -> Invariant {
  let listeners = case scope.points {
    Some(points) ->
      system.view(
        of: points,
        partitions: parts(scope.customers),
        by: fn(ctx, p) { system.read(ctx, p) |> result.map(Some) },
      )
    None ->
      system.view(
        of: scope.orders,
        partitions: parts(scope.customers),
        by: fn(_, _) { Ok(None) },
      )
  }
  system.invariant(
    named: "every order holds its money where its outcome says",
    over: system.both(
      system.both(
        system.both(
          states(scope.credit, scope.customers),
          states(scope.payment, scope.customers),
        ),
        system.both(states(scope.ledger, scope.customers), listeners),
      ),
      system.both(runs(scope), states(scope.notifier, scope.order_keys)),
    ),
    check: fn(read) {
      let #(#(#(lines, methods), #(books, points)), #(runs, notices)) = read
      let lines = by_key(lines)
      let methods = by_key(methods)
      let books = by_key(books)
      let points = by_key(points)
      let notices = by_key(notices)
      list.flat_map(runs, fn(one) {
        let key = contract.partition_text(one.0)
        case { one.1 }.state {
          order.Done(outcome) ->
            settled_order(key, outcome, lines, methods, books, points, notices)
          order.Approving(..)
          | order.Resolving(..)
          | order.Unsure(..)
          | order.IssueRefusedWait(..) -> []
          order.New -> []
          _ -> [key <> " neither ended nor waits on a person"]
        }
      })
    },
  )
}

fn settled_order(key, outcome, lines, methods, books, points, notices) {
  let customer_of = fn(found: Dict(String, a), holds: fn(a) -> Bool) {
    dict.values(found) |> list.any(holds)
  }
  let credit_status =
    dict.values(lines)
    |> list.flat_map(fn(line: credit.State) { line.holds })
    |> list.find(fn(hold) { hold.order == key })
    |> result.map(fn(hold) { hold.status })
  let payment_status =
    dict.values(methods)
    |> list.flat_map(fn(method: payment.State) { method.charges })
    |> list.find(fn(charge) { charge.order == key })
    |> result.map(fn(charge) { charge.status })
  let posted =
    customer_of(books, fn(books: ledger.State) {
      dict.has_key(books.posted, key)
    })
  let pointed =
    customer_of(points, fn(found: Option(points.State)) {
      case found {
        Some(state) -> dict.has_key(state.by_order, key)
        None -> True
      }
    })
  let has_points = case dict.values(points) {
    [None, ..] -> False
    _ -> True
  }
  let told = case dict.get(notices, key) {
    Ok(workflow.Run(state: notifier.New, ..)) | Error(Nil) -> False
    Ok(_) -> True
  }
  case outcome {
    order.Issued(_) ->
      list.flatten([
        case credit_status {
          Ok(credit.Used) -> []
          _ -> [key <> ": issued, its credit not used"]
        },
        case payment_status {
          Ok(payment.Captured) -> []
          Ok(payment.Held) -> [key <> ": a hold outlives its act"]
          _ -> [key <> ": issued, its charge not captured"]
        },
        case posted {
          True -> []
          False -> [key <> ": issued, not posted"]
        },
        case pointed || !has_points {
          True -> []
          False -> [key <> ": issued, no points"]
        },
        case told {
          True -> []
          False -> [key <> ": issued, its customer never told"]
        },
      ])
    _ ->
      list.flatten([
        case credit_status {
          Ok(credit.Held) | Ok(credit.Used) -> [
            key <> ": a hold outlives its act",
          ]
          _ -> []
        },
        case payment_status {
          Ok(payment.Held) | Ok(payment.Captured) -> [
            key <> ": a hold outlives its act",
          ]
          _ -> []
        },
        case posted {
          True -> [key <> ": posted, never issued"]
          False -> []
        },
      ])
  }
}

/// Per customer: what credit used, what payment charged and what the
/// ledger posted are the same, and each posted order its charge. An order
/// still waiting on a person may have used credit and not yet charged:
/// only what is not in its hands counts.
pub fn customers_add_up(scope: Scope) -> Invariant {
  system.invariant(
    named: "posted is charged is credit used",
    over: system.both(
      system.both(
        states(scope.credit, scope.customers),
        states(scope.payment, scope.customers),
      ),
      system.both(states(scope.ledger, scope.customers), runs(scope)),
    ),
    check: fn(read) {
      let #(#(lines, methods), #(books, runs)) = read
      let runs = by_key(runs)
      let settled = fn(order: String) {
        case dict.get(runs, order) {
          Ok(workflow.Run(state: order.Done(_), ..)) | Error(Nil) -> True
          _ -> False
        }
      }
      let methods = by_key(methods)
      let books = by_key(books)
      list.flat_map(lines, fn(one) {
        let customer = contract.partition_text(one.0)
        let used =
          list.fold({ one.1 }.holds, 0, fn(sum, hold) {
            case hold.status == credit.Used && settled(hold.order) {
              True -> sum + hold.amount
              False -> sum
            }
          })
        let charged =
          dict.get(methods, customer)
          |> result.map(fn(method: payment.State) {
            list.fold(method.charges, 0, fn(sum, charge) {
              case charge.status == payment.Captured && settled(charge.order) {
                True -> sum + charge.amount
                False -> sum
              }
            })
          })
          |> result.unwrap(0)
        let posted =
          dict.get(books, customer)
          |> result.map(ledger.total)
          |> result.unwrap(0)
        let per_order = case
          dict.get(methods, customer),
          dict.get(books, customer)
        {
          Ok(method), Ok(books) ->
            dict.to_list(books.posted)
            |> list.filter_map(fn(posting) {
              case payment.charge_of(method, posting.0) {
                Ok(payment.Charge(amount:, status: payment.Captured, ..))
                  if amount == posting.1
                -> Error(Nil)
                _ -> Ok(posting.0 <> ": an order posted is not its charge")
              }
            })
          _, _ -> []
        }
        case used == charged && charged == posted {
          True -> per_order
          False -> [
            customer
              <> ": posted is not charged: credit used "
              <> int.to_string(used)
              <> ", charged "
              <> int.to_string(charged)
              <> ", posted "
              <> int.to_string(posted),
            ..per_order
          ]
        }
      })
    },
  )
}

/// Every listener of `issued` applied each issued order, and only those:
/// the ledger and the points (when the plan has them) hold it once under
/// the customer, and the notifier has a run for it.
pub fn listeners_apply_once(scope: Scope) -> Invariant {
  let points = case scope.points {
    Some(points) -> states(points, scope.customers)
    None ->
      system.view(of: scope.ledger, partitions: [], by: fn(_, _) {
        Ok(points.Points(dict.new()))
      })
  }
  system.invariant(
    named: "each listener applies each issued order once",
    over: system.both(
      system.both(states(scope.ledger, scope.customers), points),
      system.both(
        system.view(
          of: scope.notifier,
          partitions: parts(scope.order_keys),
          by: system.read,
        ),
        runs(scope),
      ),
    ),
    check: fn(read) {
      let #(#(books, points), #(notices, runs)) = read
      let issued =
        list.filter_map(runs, fn(one) {
          case { one.1 }.state {
            order.Done(order.Issued(_)) -> Ok(contract.partition_text(one.0))
            _ -> Error(Nil)
          }
        })
      let posted = list.flat_map(books, fn(one) { dict.keys({ one.1 }.posted) })
      let awarded =
        list.flat_map(points, fn(one: #(Partition, points.State)) {
          dict.keys({ one.1 }.by_order)
        })
      let told =
        list.filter_map(notices, fn(one) {
          case { one.1 }.state {
            notifier.New -> Error(Nil)
            _ -> Ok(contract.partition_text(one.0))
          }
        })
      let check = fn(listener, applied: List(String)) {
        list.append(
          list.filter_map(issued, fn(order) {
            case list.count(applied, fn(one) { one == order }) {
              1 -> Error(Nil)
              n ->
                Ok(
                  listener
                  <> " applied "
                  <> order
                  <> " "
                  <> int.to_string(n)
                  <> " times",
                )
            }
          }),
          list.filter_map(applied, fn(order) {
            case list.contains(issued, order) {
              True -> Error(Nil)
              False -> Ok(listener <> " applied " <> order <> ", not issued")
            }
          }),
        )
      }
      list.flatten([
        check("the ledger", posted),
        case scope.points {
          Some(_) -> check("the points", awarded)
          None -> []
        },
        check("the notifier", told),
      ])
    },
  )
}
