-module(shire_conformance_ffi).
-export([function_of/1, eunit_test/3, encode_term/1, decode_term/1,
         identity/1, unique/0, rescue/1, sleep/1, count_new/0, count_up/1,
         count_of/1, put/2, get/1, update/3, hang/1, done/1, listen/1,
         await_hang/2, stop_process/1, mailbox/1]).

%% The module and the name of a named function, as {Module, Name}; an
%% anonymous one has no name of its own (its generated name begins "-").
function_of(Fun) ->
    {Module, Name, _Arity} = erlang:fun_info_mfa(Fun),
    case atom_to_list(Name) of
        [$- | _] -> {error, nil};
        _ -> {ok, {atom_to_binary(Module), atom_to_binary(Name)}}
    end.

%% A test as EUnit runs it, located at {Module, Name, 1}: EUnit reports a
%% test by where it is, and gleeunit prints that for a failure.
eunit_test(Module, Name, Run) ->
    {{binary_to_atom(binary:replace(Module, <<"/">>, <<"@">>, [global])),
      binary_to_atom(Name), 1},
     Run}.

%% Any value as a text and back.
encode_term(Value) -> base64:encode(term_to_binary(Value)).
decode_term(Text) ->
    try {ok, binary_to_term(base64:decode(Text))}
    catch _:_ -> {error, nil}
    end.

%% A value as another type: used only where the value was put in under the
%% type it is read back as.
identity(Value) -> Value.

unique() -> erlang:unique_integer([positive]).

rescue(Fun) ->
    try {ok, Fun()}
    catch Class:Reason -> {error, unicode:characters_to_binary(
        io_lib:format("~p: ~p", [Class, Reason]))}
    end.

sleep(Ms) -> timer:sleep(Ms), nil.

%% A counter shared by the processes of one scenario.
count_new() -> atomics:new(1, [{signed, false}]).
count_up(Count) -> atomics:add_get(Count, 1, 1).
count_of(Count) -> atomics:get(Count, 1).

%% One table for the reference flow's state (switches, the fakes of the
%% outside), owned by a process no scenario owns, so a value outlives the
%% process that wrote it and any process may read it. Keys are scoped by
%% the caller (an app's tag).
table() ->
    case ets:whereis(shire_conformance_flow) of
        undefined ->
            Self = self(),
            Ref = make_ref(),
            spawn(fun() ->
                try ets:new(shire_conformance_flow,
                            [set, public, named_table]) of
                    _ -> Self ! {Ref, ok}, receive stop -> ok end
                catch error:badarg -> Self ! {Ref, ok}
                end
            end),
            receive {Ref, ok} -> ok end,
            shire_conformance_flow;
        _ -> shire_conformance_flow
    end.

put(Key, Value) -> ets:insert(table(), {Key, Value}), nil.

get(Key) ->
    case ets:lookup(table(), Key) of
        [{_, Value}] -> {ok, Value};
        [] -> {error, nil}
    end.

%% Apply Fun to the value under Key (Default if none) and keep the result,
%% under a global lock so concurrent updaters do not lose one another.
update(Key, Default, Fun) ->
    global:trans({{shire_conformance_flow, Key}, self()}, fun() ->
        Value = case ets:lookup(table(), Key) of
            [{_, Found}] -> Found;
            [] -> Default
        end,
        New = Fun(Value),
        ets:insert(table(), {Key, New}),
        New
    end).

%% Tell the process waiting on Key that this one hangs, then hang until
%% killed: a turn stopped mid-way, for a scenario to kill.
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

%% Stop a process started by proc_lib, a supervisor among them, as its
%% parent shutting it down would: it stops its children in order first.
stop_process(Pid) -> proc_lib:stop(Pid), nil.

%% How many messages wait in the mailbox of Pid, a live process.
mailbox(Pid) ->
    {message_queue_len, Length} = erlang:process_info(Pid, message_queue_len),
    Length.
