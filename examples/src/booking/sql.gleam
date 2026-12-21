//// This module contains the code to run the sql queries defined in
//// `./src/booking/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// Runs the `hold` query
/// defined in `./src/booking/sql/hold.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn hold(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO booking.holds (room, guest) VALUES ($1, $2)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `holder` query
/// defined in `./src/booking/sql/holder.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HolderRow {
  HolderRow(guest: String)
}

/// Runs the `holder` query
/// defined in `./src/booking/sql/holder.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn holder(
  db: pog.Connection,
  room: String,
) -> Result(pog.Returned(HolderRow), pog.QueryError) {
  let decoder = {
    use guest <- decode.field(0, decode.string)
    decode.success(HolderRow(guest:))
  }

  "SELECT guest FROM booking.holds WHERE room = $1
"
  |> pog.query
  |> pog.parameter(pog.text(room))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `holds` query
/// defined in `./src/booking/sql/holds.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HoldsRow {
  HoldsRow(room: String, guest: String)
}

/// Every hold, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn holds(
  db: pog.Connection,
) -> Result(pog.Returned(HoldsRow), pog.QueryError) {
  let decoder = {
    use room <- decode.field(0, decode.string)
    use guest <- decode.field(1, decode.string)
    decode.success(HoldsRow(room:, guest:))
  }

  "-- Every hold, for a reader outside any turn.
SELECT room, guest FROM booking.holds
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `notices` query
/// defined in `./src/booking/sql/notices.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type NoticesRow {
  NoticesRow(guest: String, sent: Int)
}

/// Every guest's notices, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn notices(
  db: pog.Connection,
) -> Result(pog.Returned(NoticesRow), pog.QueryError) {
  let decoder = {
    use guest <- decode.field(0, decode.string)
    use sent <- decode.field(1, decode.int)
    decode.success(NoticesRow(guest:, sent:))
  }

  "-- Every guest's notices, for a reader outside any turn.
SELECT guest, sent FROM booking.notices
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `pinned_room` query
/// defined in `./src/booking/sql/pinned_room.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PinnedRoomRow {
  PinnedRoomRow(open: Bool)
}

/// The room as it is, and as it stays until the turn commits.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn pinned_room(
  db: pog.Connection,
  name: String,
) -> Result(pog.Returned(PinnedRoomRow), pog.QueryError) {
  let decoder = {
    use open <- decode.field(0, decode.bool)
    decode.success(PinnedRoomRow(open:))
  }

  "-- The room as it is, and as it stays until the turn commits.
SELECT open FROM booking.rooms WHERE name = $1 FOR SHARE
"
  |> pog.query
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_room` query
/// defined in `./src/booking/sql/put_room.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_room(
  db: pog.Connection,
  arg_1: String,
  arg_2: Bool,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO booking.rooms (name, open) VALUES ($1, $2)
ON CONFLICT (name) DO UPDATE SET open = excluded.open
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.bool(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_sent` query
/// defined in `./src/booking/sql/put_sent.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_sent(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO booking.notices (guest, sent) VALUES ($1, $2)
ON CONFLICT (guest) DO UPDATE SET sent = excluded.sent
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `release` query
/// defined in `./src/booking/sql/release.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn release(
  db: pog.Connection,
  room: String,
  guest: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "DELETE FROM booking.holds WHERE room = $1 AND guest = $2
"
  |> pog.query
  |> pog.parameter(pog.text(room))
  |> pog.parameter(pog.text(guest))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `room` query
/// defined in `./src/booking/sql/room.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RoomRow {
  RoomRow(open: Bool)
}

/// Runs the `room` query
/// defined in `./src/booking/sql/room.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn room(
  db: pog.Connection,
  name: String,
) -> Result(pog.Returned(RoomRow), pog.QueryError) {
  let decoder = {
    use open <- decode.field(0, decode.bool)
    decode.success(RoomRow(open:))
  }

  "SELECT open FROM booking.rooms WHERE name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `rooms` query
/// defined in `./src/booking/sql/rooms.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RoomsRow {
  RoomsRow(name: String, open: Bool)
}

/// Every room, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn rooms(
  db: pog.Connection,
) -> Result(pog.Returned(RoomsRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    use open <- decode.field(1, decode.bool)
    decode.success(RoomsRow(name:, open:))
  }

  "-- Every room, for a reader outside any turn.
SELECT name, open FROM booking.rooms
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `sent` query
/// defined in `./src/booking/sql/sent.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SentRow {
  SentRow(sent: Int)
}

/// Runs the `sent` query
/// defined in `./src/booking/sql/sent.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn sent(
  db: pog.Connection,
  guest: String,
) -> Result(pog.Returned(SentRow), pog.QueryError) {
  let decoder = {
    use sent <- decode.field(0, decode.int)
    decode.success(SentRow(sent:))
  }

  "SELECT sent FROM booking.notices WHERE guest = $1
"
  |> pog.query
  |> pog.parameter(pog.text(guest))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
