-module(postgres_test_ffi).
-export([getenv/1, port_open/2, remember/2, recall/1, new_table/0,
         table_put/3, table_get/2, table_values/1,
         table_schema_put/2, table_schema_get/1, labelled/2, say/1,
         identity/1, spawn_holder/1, monotonic_ms/0, spawn_closable/1,
         proxy_start/1, proxy_stop/1, proxy_sent/1, proxy_arm/2,
         free_port/0, load/0, unique/0, rescue/1, monotonic_us/0,
         spawn_copy/4, kill_copy/1, stop_copy/1, quiet_logger/0,
         run_eunit/0, exit_with_parent/0,
         read_file/1, write_file/2, list_dir/1]).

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
remember(Key, Value) -> persistent_term:put({shire_test, Key}, Value), nil.
recall(Key) ->
    try {ok, persistent_term:get({shire_test, Key})}
    catch error:badarg -> {error, nil}
    end.

%% A table of values owned by no test process, so it outlives the test.
new_table() ->
    Self = self(),
    Holder = spawn(fun() ->
        Table = ets:new(shire_test_table, [set, public]),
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
table_values(Table) ->
    [Value || {Key, Value} <- ets:tab2list(Table), Key =/= {shire_test, schema}].
%% The one schema a table's backend keeps every state machine in.
table_schema_put(Table, Schema) ->
    ets:insert(Table, {{shire_test, schema}, Schema}), nil.
table_schema_get(Table) -> table_get(Table, {shire_test, schema}).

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
    %% A buffer larger than any statement the library sends, so that what
    %% the client sends at once is counted once, however long.
    ok = inet:setopts(Client, [{active, once}, {buffer, 1 bsl 20}]),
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
%% The host's load averages, as `uptime` says them.
load() ->
    Line = unicode:characters_to_binary(os:cmd("uptime")),
    case binary:split(Line, <<"load average">>) of
        [_, Rest] -> <<"load average", Rest/binary>>;
        _ -> Line
    end.

unique() -> erlang:unique_integer([positive]).

rescue(Fun) ->
    try {ok, Fun()}
    catch Class:Reason -> {error, unicode:characters_to_binary(
        io_lib:format("~p: ~p", [Class, Reason]))}
    end.

monotonic_us() -> erlang:monotonic_time(microsecond).

%% A copy of the flow as an OS process of its own: `erl` running
%% flow_chaos with CHAOS_ROLE=copy. Its output is printed as it comes.
%% Returns {Relay, OsPid}.
spawn_copy(Name, ProxyPort, Schemas, DbPort) ->
    Erl = os:find_executable("erl"),
    Paths = filelib:wildcard("build/dev/erlang/*/ebin"),
    Args = lists:flatmap(fun(P) -> ["-pa", P] end, Paths) ++
        ["-noshell", "-eval",
         "application:ensure_all_started(pgo), flow_chaos:main(), halt()."],
    Env = [{"CHAOS_ROLE", "copy"},
           {"CHAOS_NAME", binary_to_list(Name)},
           {"CHAOS_PORT", integer_to_list(ProxyPort)},
           {"CHAOS_SCHEMAS", binary_to_list(Schemas)},
           {"SHIRE_TEST_PGPORT", integer_to_list(DbPort)}],
    Self = self(),
    Relay = spawn(fun() ->
        Port = open_port({spawn_executable, Erl},
                         [{args, Args}, {env, Env}, {line, 4096},
                          exit_status, stderr_to_stdout]),
        {os_pid, OsPid} = erlang:port_info(Port, os_pid),
        Self ! {copy_started, self(), OsPid},
        copy_relay(Port)
    end),
    receive {copy_started, Relay, OsPid} -> {Relay, OsPid} end.

copy_relay(Port) ->
    receive
        {Port, {data, {_, Line}}} ->
            io:format("  ~s~n", [Line]),
            copy_relay(Port);
        {Port, {exit_status, _}} -> ok
    end.

kill_copy({_Relay, OsPid}) ->
    os:cmd("kill -9 " ++ integer_to_list(OsPid)), nil.

stop_copy(Copy) -> kill_copy(Copy).

%% Crash reports of connections the chaos kills on purpose drown the log.
quiet_logger() -> logger:set_primary_config(level, emergency), nil.

%% What gleeunit:main/0 does, without its halt: every module under test,
%% run by EUnit with gleeunit's options and reporter; whether all passed.
run_eunit() ->
    Modules = [module_of(File)
               || File <- filelib:wildcard("**/*.{erl,gleam}", "test")],
    Options = [verbose, no_tty,
               {report, {gleeunit_progress, [{colored, true}]}},
               {scale_timeouts, 10}],
    gleeunit_ffi:run_eunit(Modules, Options) =:= {ok, nil}.

module_of(File) ->
    Name = case filename:extension(File) of
        ".gleam" -> string:replace(filename:rootname(File), "/", "@", all);
        _ -> filename:basename(File, ".erl")
    end,
    list_to_atom(lists:flatten(Name)).

%% A copy started by spawn_copy reads nothing on its standard input, which
%% is a pipe from the run that started it: when that run's VM stops, for
%% whatever reason, the pipe closes, and the copy halts with it.
exit_with_parent() ->
    spawn(fun() -> wait_eof() end),
    nil.

wait_eof() ->
    case io:get_line(standard_io, "") of
        eof -> erlang:halt(1);
        {error, _} -> erlang:halt(1);
        _ -> wait_eof()
    end.

%% A file's text, if it can be read.
read_file(Path) ->
    case file:read_file(Path) of
        {ok, Text} -> {ok, Text};
        {error, _} -> {error, nil}
    end.

%% Write Text to a new file at Path; never over an existing one.
write_file(Path, Text) ->
    ok = file:write_file(Path, Text, [exclusive]),
    nil.

%% The names of a directory's files.
list_dir(Path) ->
    {ok, Names} = file:list_dir(Path),
    [unicode:characters_to_binary(Name) || Name <- Names].
