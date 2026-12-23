import gleam/dict
import gleam/result
import lines
import shire/runtime

pub fn a_state_of_many_rows_test() -> Nil {
  let app = lines.new(lines.memory())
  lines.scenario(runtime.memory(app.definition, dict.new()), app, fn(s) {
    dict.get(runtime.data(s), "o") |> result.unwrap([])
  })
  Nil
}
