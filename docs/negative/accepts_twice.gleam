// A second inbox.
import account
import shire

pub fn proof() {
  account.accounts()
  |> shire.accepts(account.inbox(), decide: shire.plain(account.decide))
}
