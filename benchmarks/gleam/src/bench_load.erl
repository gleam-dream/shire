%% The load that every system gets, and the check of what it left behind. The
%% Gleam and the Elixir client compile this same file.
%%
%% Step(Id, Key) sends one command: {accepted, Integer}, refused, busy (send it
%% again) or {failed, Text}. Query(Sql) gives the single text that the SQL returns.
%% Settled is SQL for two numbers: how many accepted commands are not carried
%% through yet, and how far what follows them is behind. The second may go on
%% after the first is 0, and would then slow the next phase.
-module(bench_load).
-export([run/4, env/1]).

env(Name) -> list_to_binary(os:getenv(binary_to_list(Name), "")).

number(Name) -> list_to_integer(os:getenv(Name)).

run(Step, Query, Check, Settled) ->
    Workload = os:getenv("BENCH_WORKLOAD"),
    Seconds = number("BENCH_SECONDS"),
    Counter = atomics:new(1, []),
    Send = fun(N) -> send(Step, Workload, N) end,
    Commit = commit(Query),
    Query(<<"CHECKPOINT">>),
    Warm = closed(Send, Counter, 32, 3),
    drained(Query, Settled),
    Work = fun
        (one) -> closed(Send, Counter, 1, max(1, Seconds div 2));
        (many) -> closed(Send, Counter, 32, Seconds);
        (fixed) -> open(Send, Counter, 128, number("BENCH_RATE"), Seconds)
    end,
    Phases = [{P, measured(Query, Settled, fun() -> Work(P) end)}
              || P <- [list_to_atom(X) || X <- string:lexemes(os:getenv("BENCH_PHASES"), " ")]],
    All = [Warm | [Raw || {_, {Raw, _}} <- Phases]],
    Accepted = lists:sum([maps:get(accepted, R) || R <- All]),
    Failed = lists:append([maps:get(failed, R) || R <- All]),
    Wrong = lists:sum([maps:get(wrong, R) || R <- All]),
    Found = [binary_to_integer(X) || X <- binary:split(Query(Check), <<",">>, [global])],
    Verdict = verdict(Workload, atomics:get(Counter, 1), Accepted, Failed, Wrong, Found),
    Line = {result, list_to_atom(os:getenv("BENCH_SYSTEM")), list_to_atom(Workload),
            number("BENCH_ROUND"), Verdict,
            #{flush => number("BENCH_FLUSH_US"), commit => Commit,
              accepted => Accepted, failed => length(Failed),
              sample => lists:sublist(Failed, 3), wrong_answers => Wrong, found => Found},
            [{Name, figures(P)} || {Name, P} <- Phases]},
    io:format("~0p.~n", [Line]).

%% `guarantee`: 1,000 accounts at random. `rule`: 20 commands for each customer,
%% whose limit has room for ten. Eight customers are served side by side, so 32
%% callers meet about four to a customer. Their names are far apart: neighbours
%% share a page of an index, and serializable turns then conflict for that alone.
key("guarantee", _) -> rand:uniform(1000);
%% `transfer`: from one account to another, both at random.
key("transfer", _) ->
    From = rand:uniform(1000),
    To = (From + rand:uniform(999) - 1) rem 1000 + 1,
    <<(integer_to_binary(From))/binary, " k", (integer_to_binary(To))/binary>>;
key("rule", N) -> ((N div 160) * 8 + N rem 8) * 61803 rem 100000 + 1.

send(Step, Workload, N) ->
    Id = <<"id-", (integer_to_binary(N))/binary>>,
    Key = case key(Workload, N) of
        Text when is_binary(Text) -> <<"k", Text/binary>>;
        Number -> <<"k", (integer_to_binary(Number))/binary>>
    end,
    Go = fun() -> until(Step, Id, Key, 0) end,
    {Go, N rem 50 == 0}.

until(Step, Id, Key, Busy) ->
    case Step(Id, Key) of
        busy when Busy < 50 -> timer:sleep(1), until(Step, Id, Key, Busy + 1);
        busy -> {{failed, <<"busy">>}, Busy};
        Reply -> {Reply, Busy}
    end.

now_us() -> erlang:monotonic_time(microsecond).

empty() -> #{latencies => [], accepted => 0, failed => [], busy => 0, wrong => 0}.

%% Each caller sends its next command as soon as it has an answer.
closed(Send, Counter, Callers, Seconds) ->
    Start = now_us(),
    Stop = Start + Seconds * 1000000,
    Next = fun() ->
        case now_us() >= Stop of
            true -> stop;
            false -> {atomics:add_get(Counter, 1, 1), now_us()}
        end
    end,
    crew(Send, Callers, Next, Start).

%% Commands are due at a fixed rate, whatever the answers do, and a latency
%% counts from the moment a command was due. So a system that stalls pays for
%% all that waited.
open(Send, Counter, Callers, Rate, Seconds) ->
    Start = now_us(),
    Places = atomics:new(1, []),
    Next = fun() ->
        Place = atomics:add_get(Places, 1, 1),
        case Place > Rate * Seconds of
            true -> stop;
            false ->
                Due = Start + Place * 1000000 div Rate,
                wait(Due),
                {atomics:add_get(Counter, 1, 1), Due}
        end
    end,
    crew(Send, Callers, Next, Start).

wait(Due) ->
    case Due - now_us() of
        Left when Left > 2000 -> timer:sleep(Left div 1000 - 1), wait(Due);
        Left when Left > 0 -> erlang:yield(), wait(Due);
        _ -> ok
    end.

crew(Send, Callers, Next, Start) ->
    Self = self(),
    Refs = [begin
        Ref = make_ref(),
        spawn_link(fun() -> Self ! {Ref, caller(Send, Next, empty())} end),
        Ref
    end || _ <- lists:seq(1, Callers)],
    Parts = [receive {Ref, Part} -> Part end || Ref <- Refs],
    Sum = fun(Name) -> lists:sum([maps:get(Name, P) || P <- Parts]) end,
    Join = fun(Name) -> lists:append([maps:get(Name, P) || P <- Parts]) end,
    #{elapsed => now_us() - Start, latencies => Join(latencies), failed => Join(failed),
      accepted => Sum(accepted), busy => Sum(busy), wrong => Sum(wrong)}.

caller(Send, Next, Acc) ->
    case Next() of
        stop -> Acc;
        {N, From} ->
            {Go, Again} = Send(N),
            {Reply, Busy} = Go(),
            Took = now_us() - From,
            %% One in 50 is sent again, and has to get the same answer.
            Wrong = case Again of
                true -> case Go() of {Reply, _} -> 0; _ -> 1 end;
                false -> 0
            end,
            #{latencies := L, accepted := A, failed := F, busy := B, wrong := W} = Acc,
            Counted = Acc#{latencies := [Took | L], busy := B + Busy, wrong := W + Wrong},
            caller(Send, Next, case Reply of
                {accepted, _} -> Counted#{accepted := A + 1};
                refused -> Counted;
                {failed, Why} -> Counted#{failed := [Why | F]}
            end)
    end.

%% The least write there is, and its commit: the median of 100, in us.
commit(Query) ->
    Took = [begin
        From = now_us(),
        Query(<<"SELECT pg_logical_emit_message(true, 'bench', 'x')::text">>),
        now_us() - From
    end || _ <- lists:seq(1, 100)],
    lists:nth(50, lists:sort(Took)).

behind(Query, Settled) ->
    [Left, Lag] = binary:split(Query(Settled), <<",">>),
    {binary_to_integer(Left), binary_to_integer(Lag)}.

drained(Query, Settled) ->
    until(fun() -> behind(Query, Settled) == {0, 0} end).

until(Done) ->
    case Done() of
        true -> ok;
        false -> timer:sleep(100), until(Done)
    end.

measured(Query, Settled, Work) ->
    Before = usage(Query),
    Raw = Work(),
    From = now_us(),
    {Left, _} = behind(Query, Settled),
    until(fun() -> element(1, behind(Query, Settled)) == 0 end),
    Late = now_us() - From,
    drained(Query, Settled),
    After = usage(Query),
    {Raw#{left => Left, late => Late}, [A - B || {A, B} <- lists:zip(After, Before)]}.

%% WAL bytes, transaction numbers used (one for each attempt that wrote), and
%% the processor time of the two containers.
usage(Query) ->
    Text = Query(<<"SELECT concat_ws(',',
        pg_wal_lsn_diff(pg_current_wal_insert_lsn(), '0/0')::bigint,
        pg_snapshot_xmax(pg_current_snapshot())::text,
        substring(pg_read_file('/sys/fs/cgroup/cpu.stat') from 'usage_usec ([0-9]+)'))">>),
    {ok, Own} = file:read_file("/sys/fs/cgroup/cpu.stat"),
    {match, [Cpu]} = re:run(Own, "usage_usec ([0-9]+)", [{capture, all_but_first, binary}]),
    [binary_to_integer(X) || X <- binary:split(Text, <<",">>, [global]) ++ [Cpu]].

figures({#{latencies := L, accepted := Accepted, elapsed := Elapsed, busy := Busy, left := Left, late := Late}, [Wal, Xids, Db, Client]}) ->
    Sorted = list_to_tuple(lists:sort(L)),
    N = tuple_size(Sorted),
    At = fun(P) -> element(max(1, ceil(N * P / 100)), Sorted) end,
    #{commands => N, per_second => N * 1000000 div Elapsed,
      accepted_per_second => Accepted * 1000000 div Elapsed,
      done_per_second => Accepted * 1000000 div (Elapsed + Late), left => Left, p50 => At(50), p95 => At(95),
      p99 => At(99), wal => Wal div N, attempts => round(100 * Xids / N) / 100,
      db_cpu => Db div N, client_cpu => Client div N, busy => Busy}.

%% Every accepted command is there once, and no other.
verdict("guarantee", _, Accepted, [], 0, [Accepted, Accepted, 0]) when Accepted > 0 -> ok;
%% Each customer has what the limit leaves room for, also one who has nothing.
verdict("rule", Commands, Accepted, [], 0, [Accepted, 0, _]) when Accepted > 0 ->
    case room(Commands) of Accepted -> ok; _ -> wrong end;
%% Money is moved as often as was said, none is made or lost, and none is owed.
verdict("transfer", _, Accepted, [], 0, [Accepted, 0, 0]) when Accepted > 0 -> ok;
verdict("transfer", _, _, _, _, [_, Made, Below]) when Made =/= 0; Below > 0 -> rule_broken;
verdict("rule", _, _, _, _, [_, Over, _]) when Over > 0 -> rule_broken;
verdict(_, _, _, _, _, _) -> wrong.

%% How many of the first so many commands of `rule` are to be accepted: for each
%% customer the first ten, whichever these are.
room(Commands) ->
    Each = lists:foldl(fun(N, Sent) ->
        maps:update_with(key("rule", N), fun(S) -> S + 1 end, 1, Sent)
    end, #{}, lists:seq(1, Commands)),
    lists:sum([min(10, Sent) || Sent <- maps:values(Each)]).
