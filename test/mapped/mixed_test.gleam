import folio/port
import folio/runtime
import mapped/mixed

pub fn both_forms_in_memory_test() -> Nil {
  let app =
    mixed.new(
      port.memory(load: fn(n, _) { #(n, Nil) }, save: fn(_, s) { s.after }),
    )
  let s = mixed.scenario(runtime.memory(app.definition, 0), app)
  assert runtime.data(s) == 1
  Nil
}
