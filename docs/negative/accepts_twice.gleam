// A second inbox.
import account
import canton

pub fn proof() {
  account.accounts()
  |> canton.accepts(account.inbox(), decide: canton.plain(account.decide))
}
