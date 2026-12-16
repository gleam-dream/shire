-module(canton_test_ffi).
-export([getenv/1, port_open/2, remember/2, recall/1, new_table/0, table_put/3,
         table_get/2, table_values/1, encode_term/1, decode_term/1,
         labelled/2, say/1, identity/1, spawn_holder/1, monotonic_ms/0,
         proxy_start/1, proxy_arm/2, proxy_sent/1, proxy_stop/1,
         spawn_closable/1, load/0, free_port/0,
         count_new/0, count_up/1, count_of/1]).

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

%% As spawn_holder, with a function that stops the holder, and so what it
%% started linked to it.
spawn_closable(Start) ->
    Self = self(),
    Ref = make_ref(),
    Holder = spawn(fun() ->
        Self ! {Ref, Start()},
        receive stop -> ok end
    end),
    receive {Ref, Result} ->
        {Result, fun() -> Holder ! stop, nil end}
    end.

%% A TCP proxy on 127.0.0.1, in front of 127.0.0.1:Target. It passes
%% everything through until it is armed (proxy_arm): then, at the next
%% `commit` a client sends, it either forwards the commit, waits for the
%% server's reply and closes both sides without passing the reply on
%% (reply_lost), or closes both sides without forwarding it (commit_lost);
%% or, armed with row_garbled, garbles the next data row the server sends
%% (see proxy_garble).
%% Returns {ListenPort, Proxy}: what proxy_arm arms, proxy_sent counts
%% and proxy_stop stops.
proxy_start(Target) ->
    Self = self(),
    Ref = make_ref(),
    Arm = atomics:new(2, []),
    Acceptor = spawn(fun() ->
        {ok, Listen} = gen_tcp:listen(0, [binary, {active, false},
                                          {reuseaddr, true},
                                          {ip, {127, 0, 0, 1}}]),
        {ok, Port} = inet:port(Listen),
        Self ! {Ref, Port},
        proxy_accept(Listen, Target, Arm)
    end),
    receive {Ref, Port} -> {Port, {proxy, Arm, Acceptor}} end.

%% Stop accepting: the listening socket closes with its owner. What it
%% relays closes as its clients close.
proxy_stop({proxy, _, Acceptor}) -> exit(Acceptor, kill), nil.

%% How many times clients sent something through the proxy: each is one
%% round trip, as a pgo connection waits for the answer before it sends
%% again.
proxy_sent({proxy, Arm, _}) -> atomics:get(Arm, 2).

proxy_arm({proxy, Arm, _}, reply_lost) -> atomics:put(Arm, 1, 1), nil;
proxy_arm({proxy, Arm, _}, commit_lost) -> atomics:put(Arm, 1, 2), nil;
proxy_arm({proxy, Arm, _}, row_garbled) -> atomics:put(Arm, 1, 3), nil;
proxy_arm({proxy, Arm, _}, dropping) -> atomics:put(Arm, 1, 4), nil;
proxy_arm({proxy, Arm, _}, passing) -> atomics:put(Arm, 1, 0), nil.

%% A client the server does not take, or that went away before it was
%% relayed, is closed; the proxy goes on accepting.
proxy_accept(Listen, Target, Arm) ->
    case gen_tcp:accept(Listen) of
        {ok, Client} ->
            case gen_tcp:connect({127, 0, 0, 1}, Target,
                                 [binary, {active, false}]) of
                {ok, Server} -> proxy_hand_over(Client, Server, Arm);
                {error, _} -> gen_tcp:close(Client)
            end;
        {error, closed} -> exit(normal);
        {error, _} -> timer:sleep(50)
    end,
    proxy_accept(Listen, Target, Arm).

proxy_hand_over(Client, Server, Arm) ->
    Relay = spawn(fun() -> receive go -> proxy_relay(Client, Server, Arm) end end),
    case {gen_tcp:controlling_process(Client, Relay),
          gen_tcp:controlling_process(Server, Relay)} of
        {ok, ok} -> Relay ! go;
        _ ->
            exit(Relay, kill),
            gen_tcp:close(Client),
            gen_tcp:close(Server)
    end.

proxy_relay(Client, Server, Arm) ->
    ok = inet:setopts(Client, [{active, once}]),
    ok = inet:setopts(Server, [{active, once}]),
    receive
        {tcp, Client, Data} ->
            atomics:add(Arm, 2, 1),
            Armed = atomics:get(Arm, 1),
            IsCommit = binary:match(Data, <<"commit", 0>>) =/= nomatch,
            case {Armed, IsCommit} of
                {1, true} ->
                    atomics:put(Arm, 1, 0),
                    proxy_commit(Client, Server, Data);
                {2, true} ->
                    atomics:put(Arm, 1, 0),
                    gen_tcp:close(Client),
                    gen_tcp:close(Server);
                {4, _} ->
                    gen_tcp:close(Client),
                    gen_tcp:close(Server);
                _ ->
                    ok = gen_tcp:send(Server, Data),
                    proxy_relay(Client, Server, Arm)
            end;
        {tcp, Server, Data} ->
            case atomics:get(Arm, 1) of
                3 -> proxy_garble(Client, Server, Arm, Data);
                _ ->
                    ok = gen_tcp:send(Client, Data),
                    proxy_relay(Client, Server, Arm)
            end;
        {tcp_closed, _} ->
            gen_tcp:close(Client),
            gen_tcp:close(Server)
    end.

%% Armed with row_garbled: pass the server's messages on whole, until the
%% first data row, which is replaced by one whose only value is three bytes
%% long, a value no column the library reads has: the driver crashes
%% decoding it. Then relay as before. Armed with dropping, it closes both
%% sides of every connection at the next thing its client sends, until it
%% is armed with passing.
proxy_garble(Client, Server, Arm, <<Type, Length:32, Rest/binary>>)
  when byte_size(Rest) >= Length - 4 ->
    Size = Length - 4,
    <<Payload:Size/binary, After/binary>> = Rest,
    case Type of
        $D ->
            atomics:put(Arm, 1, 0),
            Garbled = <<$D, 13:32, 1:16, 3:32, "abc">>,
            ok = gen_tcp:send(Client, <<Garbled/binary, After/binary>>),
            proxy_relay(Client, Server, Arm);
        _ ->
            ok = gen_tcp:send(Client, <<Type, Length:32, Payload/binary>>),
            proxy_garble(Client, Server, Arm, After)
    end;
proxy_garble(Client, Server, Arm, Buffer) ->
    ok = inet:setopts(Client, [{active, once}]),
    ok = inet:setopts(Server, [{active, once}]),
    receive
        {tcp, Server, Data} ->
            proxy_garble(Client, Server, Arm, <<Buffer/binary, Data/binary>>);
        {tcp, Client, Data} ->
            atomics:add(Arm, 2, 1),
            ok = gen_tcp:send(Server, Data),
            proxy_garble(Client, Server, Arm, Buffer);
        {tcp_closed, _} ->
            gen_tcp:close(Client),
            gen_tcp:close(Server)
    end.

%% The client sends the commit in parts (pgo first asks the server to
%% describe it, then runs it): pass everything on both ways until the
%% client's part that ends in Sync, which runs it; from then on, keep the
%% server's answer from the client.
proxy_commit(Client, Server, Data) ->
    ok = gen_tcp:send(Server, Data),
    case binary:match(Data, <<"S", 0, 0, 0, 4>>) of
        nomatch -> proxy_describe(Client, Server);
        _ -> proxy_swallow(Client, Server, <<>>)
    end.

proxy_describe(Client, Server) ->
    ok = inet:setopts(Client, [{active, once}]),
    ok = inet:setopts(Server, [{active, once}]),
    receive
        {tcp, Client, Data} -> proxy_commit(Client, Server, Data);
        {tcp, Server, Data} ->
            ok = gen_tcp:send(Client, Data),
            proxy_describe(Client, Server);
        {tcp_closed, _} ->
            gen_tcp:close(Client),
            gen_tcp:close(Server)
    end.

%% Keep from the client everything the server answers, and close both
%% sides once the server says it is ready again, which it says only after
%% the commit is done.
proxy_swallow(Client, Server, Seen) ->
    ok = inet:setopts(Server, [{active, once}]),
    receive
        {tcp, Server, Data} ->
            All = <<Seen/binary, Data/binary>>,
            case binary:match(All, <<"Z", 0, 0, 0, 5>>) of
                nomatch -> proxy_swallow(Client, Server, All);
                _ ->
                    gen_tcp:close(Client),
                    gen_tcp:close(Server)
            end;
        {tcp_closed, _} ->
            gen_tcp:close(Client),
            gen_tcp:close(Server)
    after 5000 ->
        gen_tcp:close(Client),
        gen_tcp:close(Server)
    end.

%% A port on 127.0.0.1 that nothing listens on (it did, a moment ago).
free_port() ->
    {ok, Listen} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    gen_tcp:close(Listen),
    Port.

%% A count any process may add to, without a process of its own.
count_new() -> atomics:new(1, [{signed, false}]).
count_up(Count) -> atomics:add_get(Count, 1, 1).
count_of(Count) -> atomics:get(Count, 1).

%% The machine's load averages, as `uptime` says them.
load() ->
    Line = unicode:characters_to_binary(os:cmd("uptime")),
    case binary:split(Line, <<"load average">>) of
        [_, Rest] -> <<"load average", Rest/binary>>;
        _ -> Line
    end.
