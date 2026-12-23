//// Errors leave the logical request unacknowledged. Redeliver an uncertain
//// commit with exactly the same id and payload.

pub type Fault {
  /// Nothing was committed until the call's limit (`runtime.within`), or 256
  /// callers were waiting already: contention, no place or connection, or one
  /// that failed before COMMIT was sent. Or an outlet's item had a receipt when
  /// its delivery began, which was erased and forgotten before it ended.
  /// Redeliver later.
  Busy
  Unbound(name: String)
  TraceExpired
  CallbackFailed
  /// The connection failed, by an error or a driver exception, or the call's
  /// limit came, while COMMIT was outstanding: the turn may or may not have
  /// committed, or commits after this answer.
  /// Redeliver with the same id and payload to learn which.
  Uncertain
  /// The address of the database leads to a server that takes no writes: a
  /// standby, for the seconds of a failover, or for good if the address is
  /// wrong. Nothing was committed. Shire closed the connection, so that the
  /// next one looks the address up again. Redeliver later.
  Standby
  /// PostgreSQL refused a statement with this SQLSTATE. A connection
  /// failure (classes 08 and 57P0, 25P03, a closed socket, or a driver raise)
  /// never surfaces here: before COMMIT is sent it is retried within the
  /// limit and then `Busy`, and while COMMIT is outstanding it is
  /// `Uncertain`. Serialization failures, deadlocks and lock timeouts are
  /// retried the same way.
  /// Of the codes that do surface, the delivery worker postpones classes
  /// 40, 53 and 57P instead of counting them towards quarantine.
  Storage(sqlstate: String)
  /// The engine could not complete an attempt for a reason of its own,
  /// such as a row it wrote that it cannot read back. The reason is
  /// diagnostic text, not a contract.
  Internal(reason: String)
  Constraint(String)
  /// A port broke its contract: a query gave an unexpected number of
  /// rows or a value the driver cannot read, an integer does not fit its
  /// column, or a statement was no query. Under `runtime.checked` also: what it
  /// saved does not load as the evolved state, or a rule gave something else
  /// the second time. The turn recorded nothing and its message ID is unused.
  /// The reason is diagnostic text, not a contract.
  ///
  /// "the port ended the turn's transaction" says that a query function did
  /// that with the connection it was given. What the function wrote afterwards
  /// may have committed by itself.
  Port(reason: String)
  /// Stored text or a stored row cannot be read. What a port says of it, with
  /// `port.unexpected`, stands behind `port: `.
  Corrupt(resource: String)
  Invalid(resource: String)
  Mismatch(resource: String)
  DuplicateDeadline(name: String)
  ReusedId
  /// This ID was decided before, and `runtime.erase` has removed what its
  /// turn recorded. Nothing ran, and nothing says whether the command was the
  /// same or what it came to. Sending it again changes nothing.
  Erased
  Obsolete
  /// The item is not due yet, or a message that `workflow.in_order` put before
  /// it is still in the queue.
  TooEarly
  /// More than 100 turns led to this item, each at once by a message, a reply
  /// or an event of the one before: most likely a chain without an end. The
  /// worker pauses the item, and `runtime.resume` lets the chain go on for
  /// another 100.
  LongChain
  /// This process has linked the subscriber, `order_placed/billing`, and the
  /// database has no subscription of that name, not even one that ended: another
  /// one took its place, restored from an older backup for example. The event was
  /// not copied for anybody and waits, because other subscriptions can be missing
  /// too. Link again: restart every process that delivers for this context.
  Unlinked(subscriber: String)
  SchemaChanged
  /// An outlet's receiver did not acknowledge the delivery. Only a
  /// delivery returns it, carrying the receiver's own answer.
  Unacknowledged(declined: Declined)
  /// An outlet's receiver, or the other context of a link, gave no answer in the
  /// 5 seconds that a delivery has for it, or what was left of its limit. The
  /// call was ended, but what it did elsewhere stays done, and nobody here knows
  /// whether it did. Deliver again later: the receiver gets the same ID. Only a
  /// delivery and `runtime.send_again` return it.
  Unanswered
}

/// What an outlet's receiver answers when it did not durably accept a
/// command. A receiver returns `Ok(Nil)` once it did, or one of these; it
/// never returns a `Fault`, so nothing it answers can be read as the
/// source context's own failure.
///
/// The reason is kept with the item and shown to operators: write no data of a
/// person into it.
pub type Declined {
  /// Not accepted now: call again later with the same ID. The worker
  /// postpones the item with a growing delay and never quarantines it.
  RetryLater(reason: String)
  /// Not accepted: counted like any failed delivery. The third rejection
  /// quarantines the item with reason `rejected <reason>`.
  Rejected(reason: String)
}
