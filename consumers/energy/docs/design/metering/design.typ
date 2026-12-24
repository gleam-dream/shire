#import "../.render/designlib.typ": *
#let title = [Metering]

#let meter = workflow(
  id: "meter", title: "Meter", key: (at: "household"),
  overview: [Knows whether a household's meter counts the night apart, and has it exchanged when somebody asks for that.],
  commands: (
    (id: "install", from: "clerk"),
    (id: "ask-night", from: "contracts", answer: [yes, owed until the exchange; a refusal is no]),
    (id: "exchanged", from: "visitor"),
    (id: "missed", from: ("visitor", "meter")),
  ),
  states: ("none", "basic", "booked", "ready", "unable"), initial: "none", ends: (),
  rules: (
    (from: "none", on: "install", when: [it counts the night apart], to: "ready"),
    (from: "none", on: "install", when: [it counts day and night together], to: "basic"),
    (from: ("basic", "unable"), on: "ask-night", change: [a visit; the answer is owed], to: "booked", react: ("unreported",)),
    (from: ("basic", "unable"), on: "exchanged", to: "ready"),
    (from: "booked", on: "ask-night", change: [nothing; this answer is owed too], to: "booked"),
    (from: "booked", on: "exchanged", change: [the new meter; all who asked hear yes], to: "ready"),
    (from: "booked", on: "missed", when: [this visit, the first time], change: [a second visit], to: "booked", react: ("unreported",)),
    (from: "booked", on: "missed", when: [this visit, the second time], change: [no visit; all who asked hear no], to: "unable"),
    (from: "ready", on: "ask-night", change: [nothing; the answer is yes at once], to: "ready"),
  ),
  refusals: (
    (id: "no-meter", when: [none was installed yet]),
    (id: "has-meter", when: [one is installed already]),
    (id: "already-ready", when: [it counts the night apart already]),
    (id: "no-such-visit", when: [the visit is over, or was never booked]),
    (id: "not-exchanged", when: [nobody was at home twice; whoever asked is told]),
  ),
  saves: ("meters",), facts: (),
  effects: ((arm: "unreported", command: "missed", due: [1 day after the visit]),),
  invariants: ([Somebody is owed an answer exactly while a visit is booked.],),
  verification: [`gleam test`], paths: (),
)

#let reading = workflow(
  id: "reading", title: "Reading", key: (under: ("household", "month")),
  overview: [Holds what a household used in a month: measured, or estimated if nobody read the meter in time, and then corrected any number of times.],
  commands: (
    (id: "expect", from: "supplier"),
    (id: "record", from: "visitor", answer: [the version]),
    (id: "correct", from: ("clerk", "visitor"), answer: [the version]),
    (id: "verify", from: "billing", answer: [confirmed, changed, or cannot tell; owed until somebody has looked]),
    (id: "confirm", from: "visitor"),
    (id: "estimate", from: "reading"),
    (id: "give-up", from: "reading"),
  ),
  states: ("none", "missing", "known", "verifying"), initial: "none", ends: (),
  rules: (
    (from: "none", on: "expect", to: "missing", react: ("estimate",)),
    (from: ("none", "missing"), on: "record", change: [the first version, measured], to: "known", react: ("use-known",)),
    (from: "missing", on: "estimate", change: [the first version, the mean of up to twelve earlier months], to: "known", react: ("use-known",)),
    (from: "known", on: "record", when: [it was estimated], change: [the next version], to: "known", react: ("use-known",)),
    (from: "known", on: "correct", when: [the use differs], change: [the next version], to: "known", react: ("use-known",)),
    (from: "known", on: "verify", change: [the doubt; the answer is owed], to: "verifying", react: ("give up",)),
    (from: "verifying", on: "verify", change: [nothing; this answer is owed too], to: "verifying"),
    (from: "verifying", on: "record", when: [it was estimated], change: [the next version; all who asked hear changed], to: "known", react: ("use-known",)),
    (from: "verifying", on: "correct", when: [the use differs], change: [the next version; all who asked hear changed], to: "known", react: ("use-known",)),
    (from: "verifying", on: "confirm", change: [no doubt; all who asked hear confirmed], to: "known"),
    (from: "verifying", on: "give-up", change: [no doubt; all who asked hear cannot tell], to: "known"),
  ),
  refusals: (
    (id: "no-meter", when: [the household has none]),
    (id: "invalid-month", when: [it is out of range]),
    (id: "invalid-use", when: [an amount is negative or too large]),
    (id: "already-expected", when: [the month is expected or known]),
    (id: "already-recorded", when: [it was read before; a new number is a correction]),
    (id: "not-recorded", when: [there is no use to correct or to doubt]),
    (id: "unchanged", when: [the correction is what we have]),
    (id: "not-verifying", when: [nobody waits for a visitor]),
  ),
  saves: ("readings",), facts: ("meters",),
  effects: (
    (announce: "use-known", key: [household, month, and version]),
    (arm: "estimate", command: "estimate", due: [10 days after the month ends]),
    (arm: "give up", command: "give-up", due: [14 days after the first doubt]),
  ),
  invariants: ([Each version is announced once.], [An expected month does not stay unknown.]),
  verification: [`gleam test`], paths: (),
)

#let closing = workflow(
  id: "metering-closing", title: "Closing", key: (at: "household"),
  overview: [Deletes everything the context holds about a household.],
  commands: ((id: "close-household", from: "clerk"),),
  states: (),
  rules: ((on: "close-household", when: [nobody is owed an answer], change: [every row of the household, deleted]),),
  refusals: ((id: "owes-an-answer", when: [a visit is to come, for the meter or after a doubt]),),
  saves: ("meters", "readings"), facts: (), effects: (),
  invariants: (), verification: [`gleam test`], paths: (),
)

#let body = [
  #bounded-context(
    id: "metering", title: "Metering context",
    overview: [Knows what a household used in each month, and whether its meter counts the night apart.],
    root: "household",
    outside: (
      (id: "clerk", role: [Installs meters, corrects readings, and closes households.]),
      (id: "visitor", role: [Reads and exchanges meters, and looks again after a doubt.]),
      (id: "supplier", role: [Expects a reading of each household when a month begins.]),
      (id: "contracts", role: [Asks whether a meter can do night prices.]),
      (id: "billing", role: [Asks whether a disputed month is right.]),
    ),
    data: (
      (id: "meters", key: ("household",), holds: [Its state, and the visit if one is booked]),
      (id: "readings", key: ("household", "month"), holds: [Use by day and night, how it is known, its version, and whether it is in doubt],
        refers: ((to: "meters", cardinality: "0..n : 1", on: ("household",), by: "foreign-key"),)),
    ),
    shared-rules: (
      (rule: [A month is read only for a household with a meter.], over: ("meters", "readings"), enforcement: "mechanism", by: [a foreign key]),
      (rule: [A household is not deleted while somebody is owed an answer about it.], over: ("meters", "readings"), enforcement: "partial", by: [`closing` loads the visit and the doubts, and refuses]),
    ),
    workflows: (meter, closing, reading),
    verification: [`gleam test`, and `metering_postgres` compares the two stores], paths: ("metering",),
  )
]
