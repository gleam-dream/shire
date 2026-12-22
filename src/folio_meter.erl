%% What one call spends, and where its measurements go.
%%
%% A meter is a fixed array of counters that one call fills. It is a stopwatch
%% with one hand: `stage` adds the time since the last mark to the stage that
%% ends, so the stages always add up to the whole call, also when application
%% code raises. Without an observer there is no meter, and each mark is one
%% function call.
-module(folio_meter).
-export([sqlstate/1, identifier/1, new/1, stage/2, count/2, stamp/2, repeated/1, read/1, measured/2,
         new_drops/0, start_observer/2, emit/3]).

-define(QUEUE, 1000).
-define(SINCE, 1).
-define(STAGE, 2).
-define(STAMP, 3).
-define(REPEATED, 4).
%% 5 to 11: microseconds of each stage. 12 to 17: counts.
-define(SIZE, 17).

index(instance) -> 5;
index(place) -> 6;
index(connection) -> 7;
index(running) -> 8;
index(commit) -> 9;
index(receiver) -> 10;
index(rest) -> 11;
index(attempt) -> 12;
index(serialization) -> 13;
index(deadlock) -> 14;
index(lock) -> 15;
index(overtaken) -> 16;
index(lost) -> 17.

new(false) -> none;
new(true) ->
    M = atomics:new(?SIZE, []),
    atomics:put(M, ?SINCE, micros()),
    atomics:put(M, ?STAGE, index(rest)),
    atomics:put(M, ?STAMP, -1),
    M.

micros() -> erlang:monotonic_time(microsecond).

stage(none, _) -> nil;
stage(M, Next) ->
    Now = micros(),
    atomics:add(M, atomics:get(M, ?STAGE), Now - atomics:get(M, ?SINCE)),
    atomics:put(M, ?SINCE, Now),
    atomics:put(M, ?STAGE, index(Next)),
    nil.

count(none, _) -> nil;
count(M, What) -> atomics:add(M, index(What), 1), nil.

%% The database's clock, as the latest attempt read it.
stamp(none, _) -> nil;
stamp(M, Now) -> atomics:put(M, ?STAMP, Now), nil.

repeated(none) -> nil;
repeated(M) -> atomics:put(M, ?REPEATED, 1), nil.

%% {Spent, Conflicts, Stamp, Repeated}, the first two as Gleam's records.
read(M) ->
    G = fun(I) -> atomics:get(M, I) end,
    {{spent, G(5), G(6), G(7), G(8), G(9), G(10), G(11)},
     G(12),
     {conflicts, G(13), G(14), G(15), G(16), G(17)},
     case G(?STAMP) of -1 -> none; T -> {some, T} end,
     G(?REPEATED) =:= 1}.

%% Run Work, then Report({ok, Result}) or, if application code raised,
%% Report({error, nil}). The exception goes on.
measured(Work, Report) ->
    try Work() of
        Result -> Report({ok, Result}), Result
    catch Class:Reason:Stack ->
        Report({error, nil}),
        erlang:raise(Class, Reason, Stack)
    end.

new_drops() -> atomics:new(1, []).

%% Hand one event over. Never waits for the handler: a full queue, or no
%% process under the name, costs the event and is counted.
emit(Name, Drops, Event) ->
    case whereis(Name) of
        undefined -> atomics:add(Drops, 1, 1);
        Pid ->
            case erlang:process_info(Pid, message_queue_len) of
                {message_queue_len, N} when N < ?QUEUE -> Pid ! {folio_event, Drops, Event};
                _ -> atomics:add(Drops, 1, 1)
            end
    end,
    nil.

start_observer(Name, Handle) ->
    Start = fun() ->
        try register(Name, self()) of
            true -> proc_lib:init_ack({ok, self()}), observe(Handle)
        catch error:badarg -> proc_lib:init_ack({error, taken})
        end
    end,
    case proc_lib:start_link(erlang, apply, [Start, []]) of
        {ok, Pid} -> {ok, {started, Pid, nil}};
        _ -> {error, {init_failed, <<"another process has the observer's name">>}}
    end.

observe(Handle) ->
    receive
        {folio_event, Drops, Event} ->
            case atomics:exchange(Drops, 1, 0) of
                0 -> ok;
                N -> handle(Handle, {dropped, N})
            end,
            handle(Handle, Event);
        _ -> ok
    end,
    observe(Handle).

handle(Handle, Event) ->
    try Handle(Event) catch _:_ -> nil end.

sqlstate(Text) -> matches(Text, "^[0-9A-Z]{5}$").

identifier(Text) -> matches(Text, "^[A-Za-z_][A-Za-z0-9_]{0,62}$").

matches(Text, Shape) ->
    re:run(Text, Shape, [{capture, none}, dollar_endonly]) =:= match.
