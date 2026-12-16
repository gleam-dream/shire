//// Test support: a chain of three contexts, one partition per chain. The
//// context "a" takes a ping and tells "b" to hop; "b" hops and announces
//// it; "c" hears the hop, echoes it, and, below the chain's bound, tells
//// "a" the next ping. Each keeps every number it took, in the order it
//// took them, so a number taken twice or out of order shows.

import canton.{Accept, Decider, Reaction}
import canton/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import canton/storage.{type Storage}
import gleam/int
import gleam/list
import gleam/string
import support/rig.{type Rig}

/// A number of a chain, and the chain's bound.
pub type Link {
  Link(chain: String, n: Int, bound: Int)
}

/// Every number a context took, in the order it took them.
pub type State =
  List(Int)

pub type Change {
  Took(Int)
}

pub type Refusal {
  Never
}

pub fn initial() -> State {
  []
}

fn link() -> Codec(Link) {
  Codec(
    encode: fn(link: Link) {
      string.join(
        [link.chain, int.to_string(link.n), int.to_string(link.bound)],
        "|",
      )
    },
    decode: fn(text) {
      case string.split(text, "|") {
        [chain, n, bound] ->
          case int.parse(n), int.parse(bound) {
            Ok(n), Ok(bound) -> Ok(Link(chain, n, bound))
            _, _ -> Error(DecodeError("not a link: " <> text))
          }
        _ -> Error(DecodeError("not a link: " <> text))
      }
    },
  )
}

pub fn inbox(name: String) -> Inbox(Link, Nil, Refusal) {
  contract.inbox(of: contract.name(name), commands: link(), key: fn(link: Link) {
    contract.partition(link.chain)
  })
  |> contract.refusing(
    with: Codec(encode: fn(_) { "never" }, decode: fn(_) { Ok(Never) }),
  )
}

/// What "b" announces of each hop.
pub fn hopped() -> Topic(Link) {
  contract.topic(of: contract.name("b"), kind: "hopped", codec: link())
}

fn took(state: State, change: Change) -> State {
  let Took(n) = change
  list.append(state, [n])
}

/// A context of the chain: a link told, or a hop heard, is taken alike.
fn context(
  name: String,
  storage: Storage(State, Link, Change),
  then: fn(Link) -> List(canton.Effect(Link)),
  hears: List(canton.Hearing(Link)),
) -> canton.Definition(State, Link, Link, Nil, Refusal) {
  canton.context(
    decider: Decider(
      decide: fn(_, _at, link: Link) { Accept([Took(link.n)], then(link)) },
      react: fn(_, _at, link: Link) { Reaction([Took(link.n)], then(link)) },
      evolve: took,
    ),
    storage:,
    accepts: inbox(name),
    signals: link(),
    answer: canton.no_answer,
    hears:,
  )
}

/// "a": a ping tells "b" to hop.
pub fn a(storage: Storage(State, Link, Change)) {
  context("a", storage, fn(link) { [canton.tell(inbox("b"), link)] }, [])
}

/// "b": a hop is announced.
pub fn b(storage: Storage(State, Link, Change)) {
  context("b", storage, fn(link) { [canton.announce(hopped(), link)] }, [])
}

/// "c": a hop heard is echoed, and below the bound, tells "a" the next
/// ping.
pub fn c(storage: Storage(State, Link, Change)) {
  context(
    "c",
    storage,
    fn(link: Link) {
      case link.n < link.bound {
        True -> [canton.tell(inbox("a"), Link(..link, n: link.n + 1))]
        False -> []
      }
    },
    [
      canton.on_fact(
        hopped(),
        from: canton.FromBeginning,
        as_signals: fn(heard) {
          let link = heard.fact
          [#(contract.partition(link.chain), link)]
        },
      ),
    ],
  )
}

/// A memory storage for any of the three: only its `evolve` is used.
pub fn storage(rig: Rig) -> Storage(State, Link, Change) {
  rig.storage(rig, initial())
}
