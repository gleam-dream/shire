//// The outside systems the reference flow calls, their contracts, and
//// fakes a test steers: the model that recommends, the issuer that issues
//// an order for good (and whose answer may be lost), and the provider that
//// tells a customer. Each fake keeps what it did under its app's tag.

import canton/contract.{type Id, type Outside, Uncertain}
import canton/system.{type Performed, Finished}
import canton_conformance/flow/state
import canton_conformance/support/codecs
import gleam/dict.{type Dict}
import gleam/list
import gleam/time/duration.{type Duration}

// The model.

pub type Asked {
  Asked(order: String, amount: Int)
}

pub type Recommendation {
  Recommend(approve: Bool)
}

pub fn model() -> Outside(Asked, Recommendation, Nil) {
  contract.outside(
    called: "model",
    input: codecs.term(),
    output: codecs.term(),
    patience: duration.minutes(2),
  )
}

pub fn model_up(tag: String, up: Bool) -> Nil {
  state.put(#(tag, "model-down"), !up)
}

pub fn model_says(
  tag: String,
) -> fn(Id, Asked) -> Performed(Recommendation, Nil) {
  fn(_id, _asked) {
    case state.get(#(tag, "model-down"), False) {
      True -> Finished(Error(Uncertain("the model does not answer")))
      False -> Finished(Ok(Recommend(approve: True)))
    }
  }
}

// The issuer.

/// What is issued: the order, under the key it is issued by (the same on
/// every try of one request), with its number.
pub type Issue {
  Issue(
    key: String,
    order: String,
    series: String,
    customer: String,
    number: Int,
    amount: Int,
    /// Which try of the request this is, counted from 1.
    try: Int,
  )
}

pub type Issued {
  Authorized
  IssueRefused(reason: String)
}

pub fn issuer() -> Outside(Issue, Issued, Nil) {
  contract.outside(
    called: "issuer",
    input: codecs.term(),
    output: codecs.term(),
    patience: issuer_patience(),
  )
}

/// How long one issue may take: the longest patience of the flow's
/// outsides, so the longest a call begun by a copy that died holds back
/// its order.
pub fn issuer_patience() -> Duration {
  duration.minutes(5)
}

pub type Mode {
  Authorizes
  /// Refuses, for certain.
  Refuses
  /// Authorizes, and its answer is lost.
  AnswerLost
  /// Answers nothing and authorizes nothing.
  Silent
}

pub fn issuer_mode(tag: String, mode: Mode) -> Nil {
  state.put(#(tag, "issuer-mode"), mode)
}

/// What the issuer authorized, by key.
pub fn authorizations(tag: String) -> Dict(String, Issue) {
  state.get(#(tag, "authorized"), dict.new())
}

/// How many authorizations the issuer gave `order`, under any key.
pub fn authorized(tag: String, order: String) -> Int {
  authorizations(tag)
  |> dict.values
  |> list.count(fn(issue) { issue.order == order })
}

fn authorize(tag: String, issue: Issue) -> Nil {
  let _ =
    state.update(#(tag, "authorized"), dict.new(), fn(done) {
      dict.insert(done, issue.key, issue)
    })
  Nil
}

/// The issuer, as its mode says. Its idempotency key is the request's
/// own key, carried in the input: the call's id differs on every try (see
/// the findings).
pub fn issuer_does(tag: String) -> fn(Id, Issue) -> Performed(Issued, Nil) {
  fn(_id, issue: Issue) {
    case state.get(#(tag, "issuer-mode"), Authorizes) {
      Authorizes -> {
        authorize(tag, issue)
        Finished(Ok(Authorized))
      }
      Refuses -> Finished(Ok(IssueRefused("not issuable")))
      AnswerLost -> {
        authorize(tag, issue)
        Finished(Error(Uncertain("the issuer's answer was lost")))
      }
      Silent -> Finished(Error(Uncertain("the issuer does not answer")))
    }
  }
}

/// The issuer authorizes once more under another key: a second issue
/// outside, as a bug would leave it.
pub fn authorize_again(tag: String, issue: Issue) -> Nil {
  authorize(tag, Issue(..issue, key: issue.key <> "/again"))
}

// The provider that tells customers.

pub type Notice {
  Notice(order: String, customer: String, try: Int)
}

pub type Delivered {
  Delivered
}

pub fn provider() -> Outside(Notice, Delivered, Nil) {
  contract.outside(
    called: "provider",
    input: codecs.term(),
    output: codecs.term(),
    patience: duration.minutes(2),
  )
}

pub fn provider_up(tag: String, up: Bool) -> Nil {
  state.put(#(tag, "provider-down"), !up)
}

pub fn provider_does(
  tag: String,
) -> fn(Id, Notice) -> Performed(Delivered, Nil) {
  fn(_id, _notice) {
    case state.get(#(tag, "provider-down"), False) {
      True -> Finished(Error(Uncertain("the provider does not answer")))
      False -> Finished(Ok(Delivered))
    }
  }
}
