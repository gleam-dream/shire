//// One test VM is dedicated to intentional driver disconnects. Keep
//// administrative fault injection on a separate pool.

import check
import faults
import pog

pub fn main() -> Nil {
  let admin = pog.named_connection(check.connect())
  faults.disconnect(check.connect())
  faults.cut_commit(check.connect(), admin)
}
