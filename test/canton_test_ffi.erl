-module(canton_test_ffi).
-export([getenv/1, port_open/2, remember/2, recall/1, new_table/0, table_put/3,
         table_get/2, table_values/1, encode_term/1, decode_term/1,
         labelled/2, say/1, identity/1, spawn_holder/1, monotonic_ms/0]).

%% An environment variable, if set.
getenv(Name) ->
    case os:getenv(binary_to_list(Name)) of
        false -> {error, nil};
        Value -> {ok, unicode:characters_to_binary(Value)}
    end.

%% Whether something listens on 127.0.0.1:Port.
port_open(Port, Timeout) ->
    case gen_tcp:connect({127, 0, 0, 1}, Port, [binary], Timeout) of
        {ok, Socket} -> gen_tcp:close(Socket), true;
        {error, _} -> false
    end.

%% A value kept for the rest of the run, by key.
remember(Key, Value) -> persistent_term:put({canton_test, Key}, Value), nil.
recall(Key) ->
    try {ok, persistent_term:get({canton_test, Key})}
    catch error:badarg -> {error, nil}
    end.

%% A table of values owned by no test process, so it outlives the test.
new_table() ->
    Self = self(),
    Holder = spawn(fun() ->
        Table = ets:new(canton_test_table, [set, public]),
        Self ! {table, Table},
        receive stop -> ok end
    end),
    receive {table, Table} -> _ = Holder, Table end.
table_put(Table, Key, Value) -> ets:insert(Table, {Key, Value}), nil.
table_get(Table, Key) ->
    case ets:lookup(Table, Key) of
        [{_, Value}] -> {ok, Value};
        [] -> {error, nil}
    end.
table_values(Table) -> [Value || {_, Value} <- ets:tab2list(Table)].

%% Any value as a text and back: a codec for states in tests.
encode_term(Value) -> base64:encode(term_to_binary(Value)).
decode_term(Text) ->
    try {ok, binary_to_term(base64:decode(Text))}
    catch _:_ -> {error, nil}
    end.

%% Run Fun; if it fails, say which label it ran under, then fail the same.
labelled(Label, Fun) ->
    try Fun()
    catch Class:Reason:Stack ->
        io:format(standard_error, "~n  (failed on the ~s backend)~n", [Label]),
        erlang:raise(Class, Reason, Stack)
    end.

say(Text) -> io:format(standard_error, "~s~n", [Text]), nil.

identity(Value) -> Value.

%% Run Start in a process no test owns, and keep that process alive: what
%% it starts and links outlives the test that asked.
spawn_holder(Start) ->
    Self = self(),
    Ref = make_ref(),
    spawn(fun() ->
        Self ! {Ref, Start()},
        receive stop -> ok end
    end),
    receive {Ref, Result} -> Result end.

monotonic_ms() -> erlang:monotonic_time(millisecond).
