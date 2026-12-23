//// A type for each kind of ID, so that a key made from the wrong field does
//// not compile. The lending tutorial quotes it.

import gleam/dict
import shire/codec.{type Codec}
import shire/context
import shire/port
import shire/runtime
import shire/workflow

pub type BookId {
  BookId(String)
}

pub type MemberId {
  MemberId(String)
}

pub type Reserve {
  Reserve(member: MemberId, book: BookId)
}

fn book_id() -> Codec(BookId) {
  codec.map(
    codec.text,
    format: "book-id",
    into: fn(id) {
      let BookId(text) = id
      text
    },
    from: fn(text) { Ok(BookId(text)) },
  )
}

fn member_id() -> Codec(MemberId) {
  codec.map(
    codec.text,
    format: "member-id",
    into: fn(id) {
      let MemberId(text) = id
      text
    },
    from: fn(text) { Ok(MemberId(text)) },
  )
}

fn reserve() -> Codec(Reserve) {
  codec.map(
    codec.pair(member_id(), book_id()),
    format: "reserve",
    into: fn(c: Reserve) { #(c.member, c.book) },
    from: fn(parts) { Ok(Reserve(parts.0, parts.1)) },
  )
}

pub fn main() -> Nil {
  let ctx = context.rooted("shelf", book_id())
  let #(ctx, desk) =
    workflow.at(
      ctx,
      "reserve",
      command: reserve(),
      key: fn(c) { c.book },
      answer: codec.unit,
      refusal: member_id(),
    )
  // The state is who has the book, and so is the change.
  let reserving =
    workflow.define(
      desk,
      port.memory(
        load: fn(shelf, c: Reserve) { #(dict.get(shelf, c.book), Nil) },
        save: fn(shelf, s) { dict.insert(shelf, s.command.book, s.change) },
      ),
      decide: fn(holder, _, c, _) {
        case holder {
          Ok(other) -> workflow.Refuse(other)
          Error(Nil) -> workflow.Accept(Nil, c.member)
        }
      },
      evolve: fn(_, member) { Ok(member) },
      react: fn(_, _) { [] },
    )
  let assert Ok(program) = ctx |> context.workflow(reserving) |> context.build
  let s = runtime.checked(runtime.memory(program, dict.new()))
  let emma = BookId("emma")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "1", desk, Reserve(MemberId("ana"), emma))
  let assert Ok(#(s, runtime.Refused(MemberId("ana")))) =
    runtime.submit(s, "2", desk, Reserve(MemberId("ben"), emma))
  let assert [#(BookId("emma"), MemberId("ana"))] =
    dict.to_list(runtime.data(s))
  Nil
}
