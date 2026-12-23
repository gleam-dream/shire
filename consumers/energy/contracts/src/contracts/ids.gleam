//// A type for each kind of ID, so that one in the place of another does not
//// compile.

pub type Household {
  Household(id: String)
}

pub type TariffId {
  TariffId(id: String)
}

pub type OfferId {
  OfferId(id: String)
}
