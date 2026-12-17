//// What a test does to a context's storage from outside its rules: the
//// receiver down (its loads fail, as a store that does not answer), its
//// state unreadable (as a bug or a build that is gone would leave it), a
//// load that hangs, or a state rewritten behind the rules' back (a bug's
//// write, for the reconciliation to find). A wrapper around any storage,
//// so the same test runs on both backends.

import canton/contract
import canton/storage.{type Storage, LoadFailed, Storage, Unreadable}
import canton_conformance/flow/state
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/result

pub type Mode {
  Up
  /// Every load fails: the receiver does not answer.
  Down
  /// Every load answers that the stored state does not decode.
  Broken
  /// Every load waits this long first.
  Stalled(ms: Int)
  /// Every load hangs until its process is killed, after telling the
  /// process that waits for it (`await_hang`).
  Hangs
}

/// Set the mode of one partition of a context, or of all its partitions
/// (`partition` "*").
pub fn set(tag: String, context: String, partition: String, mode: Mode) -> Nil {
  state.put(#(tag, "mode|" <> context <> "|" <> partition), mode)
}

/// From now on, the state of `partition` reads as `change` makes it: a
/// write behind the rules' back. It stays so once a turn saves it.
pub fn tamper(
  tag: String,
  context: String,
  partition: String,
  change: fn(s) -> s,
) -> Nil {
  state.put(
    #(tag, "tamper|" <> context <> "|" <> partition),
    Ok(to_dynamic(change)),
  )
}

pub fn wrap(
  inner: Storage(s, c, ch),
  tag: String,
  context: String,
) -> Storage(s, c, ch) {
  Storage(
    runs_on: inner.runs_on,
    load: fn(turn, need) {
      let partition = contract.partition_text(storage.partition(turn))
      let mode = case state.get(#(tag, "mode|" <> context <> "|*"), Up) {
        Up -> state.get(#(tag, "mode|" <> context <> "|" <> partition), Up)
        other -> other
      }
      case mode {
        Down -> Error(LoadFailed("the receiver does not answer"))
        Broken -> Error(Unreadable("the stored state does not decode"))
        Stalled(ms) -> {
          sleep(ms)
          load(inner, tag, context, partition, turn, need)
        }
        Hangs -> hang(#(tag, "hang"))
        Up -> load(inner, tag, context, partition, turn, need)
      }
    },
    save: inner.save,
  )
}

fn load(inner: Storage(s, c, ch), tag, context, partition, turn, need) {
  use loaded <- result.map(inner.load(turn, need))
  case state.get(#(tag, "tamper|" <> context <> "|" <> partition), Error(Nil)) {
    Ok(change) -> from_dynamic(change)(loaded)
    Error(Nil) -> loaded
  }
}

/// From now on, this process is the one told when a turn of `tag` hangs.
pub fn listen(tag: String) -> Nil {
  ffi_listen(#(tag, "hang"))
}

@external(erlang, "canton_conformance_ffi", "listen")
fn ffi_listen(key: #(String, String)) -> Nil

/// Tell the process waiting for a hang under `tag` that this one ended
/// without hanging.
pub fn done(tag: String) -> Nil {
  ffi_done(#(tag, "hang"))
}

@external(erlang, "canton_conformance_ffi", "done")
fn ffi_done(key: #(String, String)) -> Nil

/// Wait up to `ms` for a turn of `tag` to hang (`Hangs`): its process.
pub fn await_hang(tag: String, ms: Int) -> Result(Pid, Nil) {
  ffi_await_hang(#(tag, "hang"), ms)
}

@external(erlang, "canton_conformance_ffi", "await_hang")
fn ffi_await_hang(key: #(String, String), ms: Int) -> Result(Pid, Nil)

@external(erlang, "canton_conformance_ffi", "hang")
fn hang(key: #(String, String)) -> a

@external(erlang, "canton_conformance_ffi", "sleep")
fn sleep(ms: Int) -> Nil

@external(erlang, "canton_conformance_ffi", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "canton_conformance_ffi", "identity")
fn from_dynamic(value: Dynamic) -> a
