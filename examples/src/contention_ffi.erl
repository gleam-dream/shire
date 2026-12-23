%% Load for `contention` at a fixed rate, whatever the system does, and one
%% table for what the calls and their events say.
-module(contention_ffi).
-export([reset/0, event/2, offer/4, wait/1, line/2, env/2, md5/1, sha256/1, pad/1]).

reset() ->
    case ets:whereis(?MODULE) of undefined -> ok; _ -> ets:delete(?MODULE) end,
    ets:new(?MODULE, [named_table, public, duplicate_bag, {write_concurrency, true}]),
    nil.

env(Name, Default) ->
    case os:getenv(binary_to_list(Name)) of false -> Default; V -> list_to_binary(V) end.

md5(Text) -> binary:encode_hex(crypto:hash(md5, Text), lowercase).
pad(N) -> iolist_to_binary(io_lib:format("~9..0b", [N])).

%% What the observer of a class of calls is given.
event(_, {called, _, upkeep, _, _, _, _}) -> nil;
event(Class, {called, _, Call, Ending, Attempts, Conflicts, Spent}) ->
    Late = case Call of {deliver, _, _, {some, D}} -> gleam@time@duration:to_milliseconds(D); _ -> none end,
    ets:insert(?MODULE, {{event, Class}, Ending, Attempts, Conflicts, Spent, Late}), nil;
event(Class, {dropped, N}) -> ets:insert(?MODULE, {{dropped, Class}, N}), nil;
event(_, _) -> nil.

now_us() -> erlang:monotonic_time(microsecond).

%% Start Rate calls a second for Ms, each in a process of its own. Work says
%% how the call ended.
offer(Class, Rate, Ms, Work) ->
    N = Rate * Ms div 1000,
    spawn_link(fun() ->
        process_flag(priority, high),
        tick(Class, now_us(), Rate, 0, N, Work)
    end),
    {Class, N}.

tick(_, _, _, N, N, _) -> ok;
tick(Class, From, Rate, I, N, Work) ->
    Due = From + I * 1000000 div Rate,
    case Due - now_us() of
        Early when Early > 200 ->
            timer:sleep(max(1, Early div 1000)),
            tick(Class, From, Rate, I, N, Work);
        _ ->
            spawn(fun() ->
                Began = now_us(),
                Ended = try Work(I) catch _:_ -> <<"raised">> end,
                At = now_us(),
                ets:insert(?MODULE, {{call, Class}, At - Began, Ended, At - From})
            end),
            tick(Class, From, Rate, I + 1, N, Work)
    end.

%% Until every call of the source has an answer.
wait(Source = {Class, N}) ->
    case length(ets:lookup(?MODULE, {call, Class})) >= N of
        true -> nil;
        false -> timer:sleep(50), wait(Source)
    end.

percentile([], _) -> 0;
percentile(L, P) -> lists:nth(max(1, (length(L) * P + 99) div 100), lists:sort(L)).

ms(Us) -> io_lib:format("~.1f", [Us / 1000]).

%% How a class of calls fared: latency, what was served within the window, how
%% it ended otherwise, how late deliveries were, and where the time went.
line(Class, Ms) ->
    Calls = ets:lookup(?MODULE, {call, Class}),
    Served = [L || {_, L, <<"ok">>, _} <- Calls],
    Within = length([1 || {_, _, <<"ok">>, At} <- Calls, At =< Ms * 1000]),
    Events = ets:lookup(?MODULE, {event, Class}),
    Late = [L || {_, accepted, _, _, _, L} <- Events, L =/= none],
    Lost = lists:sum([N || {_, N} <- ets:lookup(?MODULE, {dropped, Class})]),
    Attempts = lists:sum([A || {_, _, A, _, _, _} <- Events]),
    %% Conflicts are serialization, deadlock, lock and overtaken.
    Conflicts = lists:sum([element(I, C) || {_, _, _, C, _, _} <- Events, I <- [2, 3, 4, 5]]),
    Mean = fun(I) -> lists:sum([element(I, S) || {_, _, _, _, S, _} <- Events]) / max(1, length(Events)) end,
    Three = fun(L, F) -> lists:join(" / ", [F(percentile(L, P)) || P <- [50, 95, 99]]) end,
    unicode:characters_to_binary([
        io_lib:format("  ~-13s", [Class]),
        [[" p50/p95/p99 ", Three(Served, fun ms/1), " ms",
          io_lib:format(", ~b/s served, ~b of ~b not", [Within * 1000 div Ms, length(Calls) - length(Served), length(Calls)])]
         || Calls =/= []],
        [[io_lib:format(" ~b delivered, late by ", [length(Late)]), Three(Late, fun integer_to_list/1), " ms"] || Late =/= []],
        io_lib:format("; ~.1f% of ~b attempts lost; place ~s, running ~s, rest ~s ms on the mean",
            [Conflicts * 100 / max(1, Attempts), Attempts, ms(Mean(3)), ms(Mean(5)), ms(Mean(8))]),
        [io_lib:format("; ~b events dropped", [Lost]) || Lost > 0]]).

sha256(Text) -> crypto:hash(sha256, Text).
