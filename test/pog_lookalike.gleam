//// A module of an application whose name begins as the driver's do.

/// It raises on an error, and is on top of the stack then.
pub fn checked(result: Result(Nil, String)) -> Nil {
  let assert Ok(Nil) = result
  Nil
}
