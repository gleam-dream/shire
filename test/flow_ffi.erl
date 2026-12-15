-module(flow_ffi).
-export([put/2, get/1, delete/1, update/3, sleep/1, unique/0, rescue/1,
         monotonic_us/0, hang/1, done/1, listen/1, await_hang/2, kill/1]).

%% One table for the reference flow's test state (switches, the fakes of
%% the outside), owned by a process no test owns, so a value outlives the
%% test process that wrote it and any process may read it. Keys are
%% scoped by the caller (an app's tag).
table() ->
    case ets:whereis(flow_state) of
        undefined ->
            Self = self(),
            Ref = make_ref(),
            spawn(fun() ->
                try ets:new(flow_state, [set, public, named_table]) of
                    _ -> Self ! {Ref, ok}, receive stop -> ok end
                catch error:badarg -> Self ! {Ref, ok}
                end
            end),
            receive {Ref, ok} -> ok end,
            flow_state;
        _ -> flow_state
    end.

put(Key, Value) -> ets:insert(table(), {Key, Value}), nil.

get(Key) ->
    case ets:lookup(table(), Key) of
        [{_, Value}] -> {ok, Value};
        [] -> {error, nil}
    end.

delete(Key) -> ets:delete(table(), Key), nil.

%% Apply Fun to the value under Key (Default if none) and keep the result,
%% under a global lock so concurrent updaters do not lose one another.
update(Key, Default, Fun) ->
    global:trans({{flow_state, Key}, self()}, fun() ->
        Value = case ets:lookup(table(), Key) of
            [{_, Found}] -> Found;
            [] -> Default
        end,
        New = Fun(Value),
        ets:insert(table(), {Key, New}),
        New
    end).

sleep(Ms) -> timer:sleep(Ms), nil.

unique() -> erlang:unique_integer([positive]).

rescue(Fun) ->
    try {ok, Fun()}
    catch Class:Reason -> {error, unicode:characters_to_binary(
        io_lib:format("~p: ~p", [Class, Reason]))}
    end.

monotonic_us() -> erlang:monotonic_time(microsecond).

%% Tell the process waiting on Key that this one hangs, then hang until
%% killed: a turn stopped mid-way, for a test to kill.
hang(Key) ->
    case ets:lookup(table(), Key) of
        [{_, Waiter}] -> Waiter ! {flow_hanging, Key, self()};
        [] -> ok
    end,
    receive never_sent -> nil end.

%% Tell the process waiting on Key that this one ended without hanging.
done(Key) ->
    case ets:lookup(table(), Key) of
        [{_, Waiter}] -> Waiter ! {flow_hanging, Key, self()}, nil;
        [] -> nil
    end.

%% This process is the one told of a hang under Key.
listen(Key) -> ets:insert(table(), {Key, self()}), nil.

%% Wait up to Ms for a process to hang under Key: the process, or nil.
await_hang(Key, Ms) ->
    receive {flow_hanging, Key, Pid} -> {ok, Pid}
    after Ms -> {error, nil}
    end.

kill(Pid) -> exit(Pid, kill), nil.
