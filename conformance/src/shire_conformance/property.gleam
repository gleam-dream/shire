//// For random command sequences, from a seeded generator: what `read`
//// gives is the fold of `evolve` over the accepted changes, and sending
//// every command twice changes nothing.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/time/timestamp
import shire.{type Answer, Accept, Applied, NotWritten, Refuse, Refused}
import shire/contract
import shire/memory
import shire/system
import shire_conformance/rig.{type Rig}
import shire_conformance/scenario
import shire_conformance/support/ledger
import shire_conformance/support/origin
import shire_conformance/support/random.{type Random, Random, next, pick}
import shire_conformance/support/reads
import shire_conformance/support/tabs.{
  type Command, type Refusal, type Tab, Add, Close, Open,
}

/// The scenarios of this module, each a promise every backend keeps.
pub fn scenarios() -> List(scenario.Scenario) {
  [
    scenario.of(
      read_is_the_fold_of_the_accepted_changes_and_duplicates_change_nothing,
    ),
  ]
}

const partitions = ["t1", "t2", "t3"]

/// Seeds per backend: any backend but memory runs fewer, as each costs
/// real round trips.
fn seeds(rig: Rig) -> Int {
  case rig.name(rig) == memory.kind {
    True -> 60
    False -> 10
  }
}

const length = 40

fn command(random: Random) -> #(Command, Random) {
  let #(tab, random) = pick(random, partitions)
  let #(kind, random) = next(random, 10)
  case kind {
    0 | 1 -> #(Open(tab), random)
    2 | 3 -> #(Close(tab), random)
    _ -> {
      let #(amount, random) = next(random, 13)
      #(Add(tab, amount - 3), random)
    }
  }
}

fn commands(random: Random, left: Int, acc: List(Command)) -> List(Command) {
  case left {
    0 -> list.reverse(acc)
    _ -> {
      let #(one, random) = command(random)
      commands(random, left - 1, [one, ..acc])
    }
  }
}

/// What the rules alone say: the answer, and each partition's state.
fn model(
  states: Dict(String, Tab),
  command: Command,
) -> #(Answer(Nil, Refusal), Dict(String, Tab)) {
  let state = dict.get(states, command.tab) |> unwrap(tabs.initial())
  case tabs.decide(state, timestamp.from_unix_seconds(0), command) {
    Accept(changes, _) -> #(
      Applied(Nil),
      dict.insert(states, command.tab, list.fold(changes, state, tabs.evolve)),
    )
    Refuse(refusal) -> #(Refused(refusal), states)
    // A tab answers every command at once.
    shire.Owe(..) -> panic as "a tab owes no answer"
  }
}

fn unwrap(result: Result(a, Nil), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

fn read_is_the_fold_of_the_accepted_changes_and_duplicates_change_nothing(
  rig: Rig,
) {
  int.range(from: 1, to: seeds(rig) + 1, with: [], run: fn(acc, seed) {
    [seed, ..acc]
  })
  |> list.each(fn(seed) {
    let backend =
      rig.backend(rig, memory.clock(at: timestamp.from_unix_seconds(0)))
    let #(plan, handle) =
      system.plan(origins: origin.codec())
      |> system.add(tabs.definition(
        "tabs",
        rig.storage(rig, fn(_) { tabs.initial() }),
      ))
    let plan = ledger.joins(plan, rig.storage(rig, fn(_) { [] }))
    let assert Ok(system) = system.start(plan, on: backend)
    let assert Ok(state_machine) = system.get(system, handle)
    let written = fn() {
      list.map(partitions, fn(tab) {
        let assert Ok(snapshot) =
          rig.snapshot(
            rig,
            of: backend,
            state_machine: contract.name("tabs"),
            partition: contract.partition(tab),
          )
        #(snapshot, reads.state(state_machine, contract.partition(tab)))
      })
    }
    let sequence =
      commands(Random(seed), length, [])
      |> list.index_map(fn(command, i) {
        #(
          contract.id("s" <> int.to_string(seed) <> "c" <> int.to_string(i)),
          command,
        )
      })
    let #(decided, states) =
      list.fold(sequence, #([], dict.new()), fn(acc, sent) {
        let #(decided, states) = acc
        let #(id, command) = sent
        let #(expected, states) = model(states, command)
        let answer = system.send(state_machine, id, origin.a_test(), command)
        assert answer == expected
        // The same command again, at once: the same answer, nothing new.
        let before = written()
        assert system.send(state_machine, id, origin.a_test(), command)
          == answer
        assert written() == before
        #([#(id, command, answer), ..decided], states)
      })
    list.each(partitions, fn(tab) {
      assert reads.state(state_machine, contract.partition(tab))
        == Ok(dict.get(states, tab) |> unwrap(tabs.initial()))
    })
    // Every decided command again, later: the same answers, nothing new.
    let before = written()
    list.each(list.reverse(decided), fn(one) {
      let #(id, command, answer) = one
      case answer {
        NotWritten(_) -> Nil
        _ -> {
          assert system.send(state_machine, id, origin.a_test(), command)
            == answer
          Nil
        }
      }
    })
    assert written() == before
  })
}
