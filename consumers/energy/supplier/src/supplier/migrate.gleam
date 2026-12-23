//// Applies the migrations of the three packages to the one database that
//// `DATABASE_URL` names, or undoes the last one of a package:
////
//// ```sh
//// gleam run -m supplier/migrate
//// gleam run -m supplier/migrate -- down billing
//// ```
////
//// Each package keeps its files in its own `priv/migrations` and has a history
//// of its own, in the table `public.<package>_migrations`. Cigogne refuses a
//// history that names a file which it does not find, so they cannot share one.

import argv
import cigogne.{type CigogneError, type MigrationEngine}
import cigogne/config.{Config, MigrationTableConfig, MigrationsConfig}
import gleam/list
import gleam/option.{None, Some}
import gleam/result

const packages = ["metering", "contracts", "billing"]

pub fn main() -> Nil {
  let done = case argv.load().arguments {
    [] ->
      list.try_each(packages, fn(package) {
        engine(package) |> result.try(cigogne.apply_all)
      })
    ["down", package] -> {
      let assert True = list.contains(packages, package) as "no such package"
      engine(package) |> result.try(cigogne.rollback)
    }
    _ -> panic as "usage: supplier/migrate [down <package>]"
  }
  case done {
    Ok(Nil) -> Nil
    Error(error) -> {
      cigogne.print_error(error)
      panic as "not migrated"
    }
  }
}

fn engine(package: String) -> Result(MigrationEngine, CigogneError) {
  cigogne.create_engine(Config(
    database: config.EnvVarConfig,
    migration_table: MigrationTableConfig(
      schema: None,
      table: Some(package <> "_migrations"),
    ),
    migrations: MigrationsConfig(
      ..config.default_migrations_config,
      application_name: package,
    ),
  ))
}
