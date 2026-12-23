//// Makes the schema that Shire's own queries are generated and checked
//// against, run by `scripts/cluster`: as `shire/migration` writes it, and
//// found by an unqualified name, as in a turn.

import installed

const database = "generate_shire"

pub fn main() -> Nil {
  let pool = installed.connect(database, fn(config) { config })
  installed.new(pool, "queried", 1, [
    "ALTER DATABASE " <> database <> " SET search_path = queried",
  ])
}
