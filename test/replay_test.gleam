//// Replay of turns whose proposal was refused, in memory: a breached
//// invariant or a broken reference reproduces only when the current
//// decision proposes the same writes and effects.

import capped.{type Capped, Writer}
import folio/runtime
import gleam/option.{None, Some}
import gleam/string

@external(erlang, "replay_test_ffi", "writer")
fn writer() -> capped.Writer

@external(erlang, "replay_test_ffi", "use_writer")
fn use_writer(writer: capped.Writer) -> Nil

fn fixture() -> #(Capped, runtime.Store(runtime.Memory)) {
  let assert Ok(app) = capped.new("capped", writer)
  #(app, runtime.memory(app.definition))
}

/// A breach recorded with the writer `first`, then replayed with the writer
/// changed to `next`.
fn breach_then(first: capped.Writer, next: capped.Writer) -> runtime.Replay {
  use_writer(first)
  let #(app, s) = fixture()
  let assert Ok(#(s, runtime.InvariantViolation("cap"))) =
    runtime.submit(s, "over", app.set, "a")
  // The rejected write and effect were not applied.
  let assert Ok(None) = runtime.inspect(s, app.level("a"))
  let assert Ok([]) = runtime.ready(s, 10)
  use_writer(next)
  let assert Ok(replayed) = runtime.replay(s, "over")
  replayed
}

pub fn lowered_proposal_diverges_test() -> Nil {
  // The review's case: the same message would now be accepted.
  let assert runtime.Diverged =
    breach_then(Writer(11, "", "n"), Writer(9, "", "n"))
  let #(app, s) = fixture()
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "fresh", app.set, "a")
  let assert Ok(Some(9)) = runtime.inspect(s, app.level("a"))
  Nil
}

pub fn raised_proposal_diverges_test() -> Nil {
  // Still a breach of the same invariant, but of another proposal.
  let assert runtime.Diverged =
    breach_then(Writer(11, "", "n"), Writer(12, "", "n"))
  Nil
}

pub fn changed_effects_diverge_test() -> Nil {
  let assert runtime.Diverged =
    breach_then(Writer(11, "", "n"), Writer(11, "", "m"))
  Nil
}

pub fn unchanged_breach_reproduces_test() -> Nil {
  let assert runtime.Reproduced =
    breach_then(Writer(11, "", "n"), Writer(11, "", "n"))
  Nil
}

/// A broken reference recorded with the writer `first`, then replayed with
/// the writer changed to `next`.
fn broken_then(first: capped.Writer, next: capped.Writer) -> runtime.Replay {
  use_writer(first)
  let #(app, s) = fixture()
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "ann", app.own, "ann")
  let assert Ok(#(s, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "early", app.alias, "x")
  let assert Ok(None) = runtime.inspect(s, app.alias_of("x"))
  let assert Ok([]) = runtime.ready(s, 10)
  use_writer(next)
  let assert Ok(replayed) = runtime.replay(s, "early")
  replayed
}

pub fn unchanged_broken_reference_reproduces_test() -> Nil {
  let assert runtime.ReferenceViolated("aliases") =
    broken_then(Writer(0, "ghost", "n"), Writer(0, "ghost", "n"))
  Nil
}

pub fn repaired_reference_diverges_test() -> Nil {
  // The writer now names an owner that exists: the turn would be accepted.
  let assert runtime.Diverged =
    broken_then(Writer(0, "ghost", "n"), Writer(0, "ann", "n"))
  Nil
}

pub fn broken_reference_with_changed_effects_diverges_test() -> Nil {
  let assert runtime.Diverged =
    broken_then(Writer(0, "ghost", "n"), Writer(0, "ghost", "m"))
  Nil
}

fn trace(s: runtime.Store(m), id: String) -> String {
  let assert Ok(Some(audit)) = runtime.audit(s, id)
  audit.trace
}

pub fn refused_trace_extends_the_previous_format_test() -> Nil {
  use_writer(Writer(11, "ghost", "n"))
  let #(app, s) = fixture()
  let assert Ok(#(s, _)) = runtime.submit(s, "over", app.set, "a")
  let assert Ok(#(s, _)) = runtime.submit(s, "ann", app.own, "ann")
  let assert Ok(#(s, _)) = runtime.submit(s, "early", app.alias, "x")
  // The earlier text is kept, and the rejected proposal follows it as one
  // versioned key.
  let note =
    "\"effects\":[{\"id\":\"work:c09c22d636724f196924eb5e524909da179b210ada3abcdb4848bffcd705c1af\",\"target\":\"note\",\"body\":\"bg.bg\",\"due\":0,\"slot\":null}]}}"
  let assert True =
    trace(s, "over")
    == string.drop_end(capped.breach_before, 1)
    <> ",\"rejected\":{\"version\":1,\"writes\":[{\"table\":\"levels\",\"group\":\"\",\"key\":\"a\",\"value\":\"11\"}],"
    <> note
  let assert True =
    trace(s, "early")
    == string.drop_end(capped.broken_before, 1)
    <> ",\"rejected\":{\"version\":1,\"writes\":[{\"table\":\"aliases\",\"group\":\"\",\"key\":\"x\",\"value\":\"ghost\"}],"
    <> string.replace(
      note,
      "c09c22d636724f196924eb5e524909da179b210ada3abcdb4848bffcd705c1af",
      "3a7e3c5c8bed402f3071244ebcb273bd3653f73c4a13fb9af4bfede3b168cd09",
    )
  // Accepted turns write the format they always did: no rejected key.
  let assert False = string.contains(trace(s, "ann"), "rejected")
  Nil
}
