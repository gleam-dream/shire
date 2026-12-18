import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire
import shire/contract.{type Reply, Answered, Codec, DecodeError}
import shire/memory
import shire/system
import shire/workflow.{AnswerAtRest, Keep, Rest, Wait}

// A task: started, it waits an hour to be finished, and answers at rest.
pub type Task {
  Idle
  Working
  Finished
  Missed
}

pub type TaskCommand {
  Start(task: String)
  Finish(task: String)
}

pub type Late {
  Late
}

pub fn tasks() {
  contract.inbox(
    of: contract.name("tasks"),
    commands: Codec(
      encode: fn(command) {
        case command {
          Start(task) -> "start|" <> task
          Finish(task) -> "finish|" <> task
        }
      },
      decode: fn(text) {
        case string.split_once(text, "|") {
          Ok(#("start", task)) -> Ok(Start(task))
          Ok(#("finish", task)) -> Ok(Finish(task))
          _ -> Error(DecodeError("not a task command: " <> text))
        }
      },
    ),
    key: fn(command: TaskCommand) { contract.partition(command.task) },
  )
  |> contract.answering(
    Codec(
      encode: fn(task) {
        case task {
          Finished -> "finished"
          _ -> "missed"
        }
      },
      decode: fn(text) {
        case text {
          "finished" -> Ok(Finished)
          _ -> Ok(Missed)
        }
      },
    ),
  )
}

pub fn task_state_machine() {
  shire.state_machine(
    named: contract.inbox_name(tasks()),
    storage: memory.storage(fn(_) { Idle }),
    evolve: workflow.evolve,
  )
  |> shire.accepts_answering(
    tasks(),
    decide: workflow.deciding(fn(task, at, command) {
      case task, command {
        Idle, Start(_) -> {
          let late = timestamp.add(at, duration.hours(1))
          Ok(
            AnswerAtRest(
              Wait(
                Working,
                until: workflow.deadline(at: late, fires: Late),
                effects: [],
              ),
            ),
          )
        }
        Working, Finish(_) -> Ok(AnswerAtRest(Rest(Finished, [])))
        _, _ -> Ok(AnswerAtRest(Keep(task, [])))
      }
    }),
    answer: fn(_command, task, _changes) { task },
  )
  |> shire.timers(
    codec: Codec(encode: fn(_) { "late" }, decode: fn(_) { Ok(Late) }),
    fire: workflow.reacting(fn(task, _at, _late) {
      case task {
        Working -> Ok(Rest(Missed, []))
        _ -> Ok(Keep(task, []))
      }
    }),
  )
}

// A job: one move asks every task to start (the fan-out), and the job
// waits a day; the last answer to arrive rests it (the join), which
// answers whoever ran it.
pub type Job {
  New
  Waiting(on: List(String), finished: Int)
  Done(finished: Int)
  GaveUp
}

pub type Run {
  Run(job: String, tasks: List(String))
}

pub type TaskAnswered {
  TaskAnswered(task: String, reply: Reply(Task, Nil))
}

pub type GiveUp {
  GiveUp
}

pub fn jobs() {
  contract.inbox(
    of: contract.name("jobs"),
    commands: Codec(
      encode: fn(run: Run) { string.join([run.job, ..run.tasks], "|") },
      decode: fn(text) {
        case string.split(text, "|") {
          [job, ..tasks] -> Ok(Run(job, tasks))
          [] -> Error(DecodeError("not a run: " <> text))
        }
      },
    ),
    key: fn(run: Run) { contract.partition(run.job) },
  )
  |> contract.answering(
    Codec(encode: int.to_string, decode: fn(text) {
      case int.parse(text) {
        Ok(finished) -> Ok(finished)
        Error(Nil) -> Error(DecodeError("not a count: " <> text))
      }
    }),
  )
}

fn run_job(job: Job, at: Timestamp, run: Run) {
  case job {
    New -> {
      let give_up = timestamp.add(at, duration.hours(24))
      Ok(
        AnswerAtRest(Wait(
          Waiting(on: run.tasks, finished: 0),
          until: workflow.deadline(at: give_up, fires: GiveUp),
          effects: list.map(run.tasks, fn(task) {
            shire.ask(tasks(), Start(task))
          }),
        )),
      )
    }
    _ -> Ok(AnswerAtRest(Keep(job, [])))
  }
}

fn hear_task(job: Job, _at: Timestamp, heard: TaskAnswered) {
  case job {
    Waiting(on:, finished:) -> {
      let on = list.filter(on, fn(task) { task != heard.task })
      let finished = case heard.reply {
        Answered(Finished) -> finished + 1
        _ -> finished
      }
      case on {
        [] -> Ok(Rest(Done(finished), []))
        _ -> Ok(Keep(Waiting(on:, finished:), []))
      }
    }
    _ -> Ok(Keep(job, []))
  }
}

pub fn job_state_machine() {
  shire.state_machine(
    named: contract.inbox_name(jobs()),
    storage: memory.storage(fn(_) { New }),
    evolve: workflow.evolve,
  )
  |> shire.accepts_answering(
    jobs(),
    decide: workflow.deciding(run_job),
    answer: fn(_run, job, _changes) {
      case job {
        Done(finished) -> finished
        _ -> 0
      }
    },
  )
  |> shire.hears(
    [
      shire.on_answer(tasks(), fn(asked: TaskCommand, reply) {
        TaskAnswered(asked.task, reply)
      }),
    ],
    react: workflow.reacting(hear_task),
  )
  |> shire.timers(
    codec: Codec(encode: fn(_) { "give up" }, decode: fn(_) { Ok(GiveUp) }),
    fire: workflow.reacting(fn(job, _at, _give_up) {
      case job {
        Waiting(..) -> Ok(Rest(GaveUp, []))
        _ -> Ok(Keep(job, []))
      }
    }),
  )
}

pub fn run() -> List(shire.Answer(Int, Nil)) {
  let origins = Codec(encode: fn(by: String) { by }, decode: Ok)
  let #(plan, task_handle) =
    system.plan(origins:) |> system.add(task_state_machine())
  let #(plan, job_handle) = system.add(plan, job_state_machine())
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(task_runs) = system.get(running, task_handle)
  let assert Ok(job_runs) = system.get(running, job_handle)

  let run = fn() {
    system.send(job_runs, contract.id("r1"), "ana", Run("j1", ["a", "b"]))
  }
  let finish = fn(task) {
    system.send(task_runs, contract.id(task), "ana", Finish(task))
  }
  // Owed while the job waits; the same id sent again reads where it stands.
  let started = run()
  let assert Ok(_) = system.settle(running)
  let assert shire.Applied(Finished) = finish("a")
  let assert Ok(_) = system.settle(running)
  let one_back = run()
  let assert shire.Applied(Finished) = finish("b")
  let assert Ok(_) = system.settle(running)
  [started, one_back, run()]
}
