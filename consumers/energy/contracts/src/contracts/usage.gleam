//// Which version of each month's use is the newest. The amounts are nothing to a
//// contract: an offer's totals come with it.

import contracts/ids.{type Household, type OfferId}
import contracts/month.{type Month}
import gleam/option.{type Option, Some}

pub type Heard {
  Heard(household: Household, month: Month, version: Int)
}

pub type Refusal {
  /// This version or a later one was heard before.
  Older
}

/// The fact: what rests on an older version of the month and is still open.
pub type Resting {
  Resting(offers: List(OfferId), switch: Bool)
}

/// The version that the month has now, and what it corrects.
pub type Newest {
  Newest(version: Int, corrects: Resting)
}

/// The state is the version that the month had before.
pub fn decide(
  known: Option(Int),
  resting: Resting,
  heard: Heard,
) -> Result(Newest, Refusal) {
  case known {
    Some(version) if version >= heard.version -> Error(Older)
    _ -> Ok(Newest(heard.version, corrects: resting))
  }
}
