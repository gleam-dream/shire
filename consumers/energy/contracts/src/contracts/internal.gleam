/// Marks a command that only this package sends: a deadline, or what one of its
/// workflows tells another. It stands in an internal module, so an application
/// that names it reaches past the package's surface.
pub type Ours {
  Ours
}

/// The most that an `integer` column holds.
pub const most = 2_147_483_647
