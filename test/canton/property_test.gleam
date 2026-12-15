//// For random command sequences, from a seeded generator: what `read`
//// gives is the fold of `evolve` over the accepted changes, and sending
//// every command twice changes nothing.

import canton.{type Answer, Accept, Applied, Defer, NotWritten, Refuse, Refused}
import canton/contract
import canton/memory
import canton/system
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/time/timestamp
import support/tabs.{
  type Command, type Refusal, type Tab, Add, Close, Open, Remind,
}

const partitions = ["t1", "t2", "t3"]

const seeds = 60

const length = 40

/// A seeded generator: a linear congruential one, enough to vary the
/// sequences and to replay one from its seed.
type Random {
  Random(seed: Int)
}

fn next(random: Random, below: Int) -> #(Int, Random) {
  let seed = { random.seed * 1_103_515_245 + 12_345 } % 2_147_483_648
  #({ seed / 65_536 } % below, Random(seed))
}

fn pick(random: Random, from: List(a)) -> #(a, Random) {
  let #(index, random) = next(random, list.length(from))
  let assert Ok(one) = list.drop(from, index) |> list.first
  #(one, random)
}

fn command(random: Random) -> #(Command, Random) {
  let #(tab, random) = pick(random, partitions)
  let #(kind, random) = next(random, 10)
  case kind {
    0 | 1 -> #(Open(tab), random)
    2 -> #(Close(tab), random)
    3 -> #(Remind(tab), random)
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
) -> #(Answer(Refusal), Dict(String, Tab)) {
  let state = dict.get(states, command.tab) |> unwrap(tabs.initial())
  case tabs.decide(state, command) {
    Accept(changes, _) -> #(
      Applied,
      dict.insert(states, command.tab, list.fold(changes, state, tabs.evolve)),
    )
    Refuse(refusal) -> #(Refused(refusal), states)
    Defer(reason) -> #(NotWritten(canton.Deferred(reason)), states)
  }
}

fn unwrap(result: Result(a, Nil), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

pub fn read_is_the_fold_of_the_accepted_changes_and_duplicates_change_nothing_test() {
  int.range(from: 1, to: seeds + 1, with: [], run: fn(acc, seed) {
    [seed, ..acc]
  })
  |> list.each(fn(seed) {
    let backend =
      memory.backend(memory.clock(at: timestamp.from_unix_seconds(0)))
    let #(plan, handle) =
      system.system()
      |> system.add(tabs.definition(
        "tabs",
        memory.storage(tabs.initial(), tabs.decider()),
      ))
    let assert Ok(system) = system.start(plan, on: backend)
    let assert Ok(ctx) = system.get(system, handle)
    let written = fn() {
      list.map(partitions, fn(tab) {
        let assert Ok(snapshot) =
          memory.snapshot(
            of: backend,
            context: contract.name("tabs"),
            partition: contract.partition(tab),
          )
        #(snapshot, system.read(ctx, contract.partition(tab)))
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
        let answer = system.send(ctx, id, command)
        assert answer == expected
        // The same command again, at once: the same answer, nothing new.
        let before = written()
        assert system.send(ctx, id, command) == answer
        assert written() == before
        #([#(id, command, answer), ..decided], states)
      })
    list.each(partitions, fn(tab) {
      assert system.read(ctx, contract.partition(tab))
        == Ok(dict.get(states, tab) |> unwrap(tabs.initial()))
    })
    // Every decided command again, later: the same answers, nothing new.
    let before = written()
    list.each(list.reverse(decided), fn(one) {
      let #(id, command, answer) = one
      case answer {
        NotWritten(_) -> Nil
        _ -> {
          assert system.send(ctx, id, command) == answer
          Nil
        }
      }
    })
    assert written() == before
  })
}
