//// This module contains the code to run the sql queries defined in
//// `./src/adversity_memory/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import pog

/// A row you get from running the `counted` query
/// defined in `./src/adversity_memory/sql/counted.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountedRow {
  CountedRow(found: Int)
}

/// How many items a batch has, counting no further than a limit.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn counted(
  db: pog.Connection,
  batch: String,
  arg_2: Int,
) -> Result(pog.Returned(CountedRow), pog.QueryError) {
  let decoder = {
    use found <- decode.field(0, decode.int)
    decode.success(CountedRow(found:))
  }

  "-- How many items a batch has, counting no further than a limit.
SELECT count(*) AS \"found!\"
FROM (SELECT FROM adv_memory.items WHERE batch = $1 LIMIT $2) AS counted
"
  |> pog.query
  |> pog.parameter(pog.text(batch))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `hops` query
/// defined in `./src/adversity_memory/sql/hops.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HopsRow {
  HopsRow(hops: Int)
}

/// Runs the `hops` query
/// defined in `./src/adversity_memory/sql/hops.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn hops(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(HopsRow), pog.QueryError) {
  let decoder = {
    use hops <- decode.field(0, decode.int)
    decode.success(HopsRow(hops:))
  }

  "SELECT hops FROM adv_memory.chains WHERE id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `items` query
/// defined in `./src/adversity_memory/sql/items.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ItemsRow {
  ItemsRow(item: String, amount: Int)
}

/// Runs the `items` query
/// defined in `./src/adversity_memory/sql/items.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn items(
  db: pog.Connection,
  batch: String,
) -> Result(pog.Returned(ItemsRow), pog.QueryError) {
  let decoder = {
    use item <- decode.field(0, decode.string)
    use amount <- decode.field(1, decode.int)
    decode.success(ItemsRow(item:, amount:))
  }

  "SELECT item, amount FROM adv_memory.items WHERE batch = $1 ORDER BY item
"
  |> pog.query
  |> pog.parameter(pog.text(batch))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `put_hops` query
/// defined in `./src/adversity_memory/sql/put_hops.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_hops(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "INSERT INTO adv_memory.chains (id, hops) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET hops = excluded.hops
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
