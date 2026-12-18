//// Test support: a chain of three state machines, one partition per chain. The
//// state machine "a" takes a ping and tells "b" to hop; "b" hops and announces
//// it; "c" hears the hop, echoes it, and, below the chain's bound, tells
//// "a" the next ping. Each keeps every number it took, in the order it
//// took them, so a number taken twice or out of order shows.

import gleam/int
import gleam/list
import gleam/string
import shire.{Accept, Reaction}
import shire/contract.{type Codec, type Inbox, type Topic, Codec, DecodeError}
import shire/storage.{type Storage}
import shire_conformance/rig.{type Rig}

/// A number of a chain, and the chain's bound.
pub type Link {
  Link(chain: String, n: Int, bound: Int)
}

/// Every number a state machine took, in the order it took them.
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

/// A state machine of the chain: a link told, or a hop heard, is taken alike.
fn state_machine(
  name: String,
  storage: Storage(State, Link, Change),
  then: fn(Link) -> List(shire.Effect(shire.NoTimer)),
  hears: List(shire.Hearing(Link)),
) -> shire.Defined(State, Change, Link, shire.NoTimer, Nil, Refusal) {
  shire.state_machine(named: contract.name(name), storage:, evolve: took)
  |> shire.accepts(inbox(name), decide: fn(_, _at, link: Link) {
    Accept([Took(link.n)], then(link))
  })
  |> shire.hears(hears, react: fn(_, _at, link: Link) {
    Reaction([Took(link.n)], then(link))
  })
}

/// "a": a ping tells "b" to hop.
pub fn a(storage: Storage(State, Link, Change)) {
  state_machine("a", storage, fn(link) { [shire.tell(inbox("b"), link)] }, [])
}

/// "b": a hop is announced.
pub fn b(storage: Storage(State, Link, Change)) {
  state_machine("b", storage, fn(link) { [shire.announce(hopped(), link)] }, [])
}

/// "c": a hop heard is echoed, and below the bound, tells "a" the next
/// ping.
pub fn c(storage: Storage(State, Link, Change)) {
  state_machine(
    "c",
    storage,
    fn(link: Link) {
      case link.n < link.bound {
        True -> [shire.tell(inbox("a"), Link(..link, n: link.n + 1))]
        False -> []
      }
    },
    [
      shire.on_fact(hopped(), from: shire.FromBeginning, as_heard: fn(heard) {
        let link = heard.fact
        [#(contract.partition(link.chain), link)]
      }),
    ],
  )
}

/// A memory storage for any of the three: only its `evolve` is used.
pub fn storage(rig: Rig) -> Storage(State, Link, Change) {
  rig.storage(rig, fn(_) { initial() })
}
