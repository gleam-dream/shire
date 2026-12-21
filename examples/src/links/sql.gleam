//// This module contains the code to run the sql queries defined in
//// `./src/links/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/option.{type Option}
import pog

/// A row you get from running the `handles` query
/// defined in `./src/links/sql/handles.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HandlesRow {
  HandlesRow(name: String, owner: String)
}

/// Every handle, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn handles(
  db: pog.Connection,
) -> Result(pog.Returned(HandlesRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    use owner <- decode.field(1, decode.string)
    decode.success(HandlesRow(name:, owner:))
  }

  "-- Every handle, for a reader outside any turn.
SELECT name, owner FROM links.handles
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `held` query
/// defined in `./src/links/sql/held.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HeldRow {
  HeldRow(user: Bool, tag: Option(String), handle: Option(String))
}

/// What a name holds.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn held(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(HeldRow), pog.QueryError) {
  let decoder = {
    use user <- decode.field(0, decode.bool)
    use tag <- decode.field(1, decode.optional(decode.string))
    use handle <- decode.field(2, decode.optional(decode.string))
    decode.success(HeldRow(user:, tag:, handle:))
  }

  "-- What a name holds.
SELECT EXISTS (SELECT 1 FROM links.users WHERE id = $1) AS \"user!\",
  (SELECT owner FROM links.tags WHERE name = $1) AS \"tag?\",
  (SELECT owner FROM links.handles WHERE name = $1) AS \"handle?\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `owns_others` query
/// defined in `./src/links/sql/owns_others.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type OwnsOthersRow {
  OwnsOthersRow(found: Bool)
}

/// Whether a link of another name points at this user.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn owns_others(
  db: pog.Connection,
  owner: String,
) -> Result(pog.Returned(OwnsOthersRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(OwnsOthersRow(found:))
  }

  "-- Whether a link of another name points at this user.
SELECT EXISTS (SELECT 1 FROM links.tags WHERE owner = $1 AND name <> $1)
  OR EXISTS (SELECT 1 FROM links.handles WHERE owner = $1 AND name <> $1)
  AS \"found!\"
"
  |> pog.query
  |> pog.parameter(pog.text(owner))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_handle` query
/// defined in `./src/links/sql/put_handle.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_handle(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO links.handles (name, owner) VALUES ($1, $2)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_tag` query
/// defined in `./src/links/sql/put_tag.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_tag(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO links.tags (name, owner) VALUES ($1, $2)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_user` query
/// defined in `./src/links/sql/put_user.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_user(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO links.users (id) VALUES ($1)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `remove_handle` query
/// defined in `./src/links/sql/remove_handle.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn remove_handle(
  db: pog.Connection,
  name: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "DELETE FROM links.handles WHERE name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `remove_tag` query
/// defined in `./src/links/sql/remove_tag.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn remove_tag(
  db: pog.Connection,
  name: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "DELETE FROM links.tags WHERE name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `remove_user` query
/// defined in `./src/links/sql/remove_user.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn remove_user(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "DELETE FROM links.users WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tags` query
/// defined in `./src/links/sql/tags.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TagsRow {
  TagsRow(name: String, owner: String)
}

/// Every tag, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tags(
  db: pog.Connection,
) -> Result(pog.Returned(TagsRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    use owner <- decode.field(1, decode.string)
    decode.success(TagsRow(name:, owner:))
  }

  "-- Every tag, for a reader outside any turn.
SELECT name, owner FROM links.tags
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `user_exists` query
/// defined in `./src/links/sql/user_exists.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UserExistsRow {
  UserExistsRow(found: Bool)
}

/// Runs the `user_exists` query
/// defined in `./src/links/sql/user_exists.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn user_exists(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(UserExistsRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.bool)
    decode.success(UserExistsRow(found:))
  }

  "SELECT EXISTS (SELECT 1 FROM links.users WHERE id = $1) AS \"found!\"
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `users` query
/// defined in `./src/links/sql/users.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UsersRow {
  UsersRow(id: String)
}

/// Every user, for a reader outside any turn.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn users(
  db: pog.Connection,
) -> Result(pog.Returned(UsersRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UsersRow(id:))
  }

  "-- Every user, for a reader outside any turn.
SELECT id FROM links.users
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}
