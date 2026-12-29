-module(shire_test_ffi).
-export([socket/0, scenario/0, micros/0, raises/1, count/1, quietly/1, raised/1, granted_after/1]).
-export([alone/1, dead/1, pool_shape/2, connection_shape/2, other_pool/0, unknown_pool/0, lead/1]).
-export([driver_raises/0, unstarted/0, statements/1]).
-export([raised_in/1, env/1, exists/1, read/1, os_pid/0, child/3, kill/1, running/1, places/1, one/1, wake/1, linked/1, heap/0, shared/1, kept/1, copied/1]).
env(Name) -> list_to_binary(os:getenv(binary_to_list(Name), "")).
%% Run the test of this module that SHIRE_SCENARIO names.
one(Module) ->
    {ok, _} = application:ensure_all_started(shire),
    apply(binary_to_atom(Module), binary_to_atom(scenario()), []).
%% Words of this process, with what it was started with.
heap() ->
    {total_heap_size, Words} = process_info(self(), total_heap_size),
    Words.
%% Whether a worker's store is still there for all processes.
shared(Worker) -> persistent_term:get({shire_poller, Worker}, none) =/= none.
%% The words that a worker keeps there.
kept(Worker) -> erts_debug:flat_size(persistent_term:get({shire_poller, Worker})).
%% The words that a term has in another process.
copied(Term) -> erts_debug:flat_size(Term).
linked(Pid) ->
    {links, Pids} = process_info(Pid, links),
    Pids.
%% As a loop is told that a message is gone which another one follows.
wake(Page) -> Page ! shire_wake, nil.
%% How many turns of a context have a place, and how many wait for one. The
%% record is `lane` in `shire_admission`.
places(Scope) ->
    {ok, _} = application:ensure_all_started(shire),
    {Lanes, _} = sys:get_state(shire_admission, infinity),
    case Lanes of
        #{{schema, Scope} := Lane} ->
            Running = element(4, Lane),
            {Running, length(element(5, Lane)) - Running};
        _ -> {0, 0}
    end.
exists(Path) -> filelib:is_file(Path).
read(Path) -> {ok, Text} = file:read_file(Path), Text.
os_pid() -> list_to_binary(os:getpid()).

%% Another program with this code, whose environment has Name as Value. It runs
%% `Module:child()`, and its output is dropped. It ends with the process that
%% began it, whose end closes its input, because a check that fails never comes
%% to its `kill`.
child(Module, Name, Value) ->
    Paths = lists:append([["-pa", P] || P <- code:get_path(), filelib:is_dir(P)]),
    Run = "spawn(fun() -> io:get_line([]), halt() end), "
        "{ok, _} = application:ensure_all_started(shire), " ++ binary_to_list(Module) ++ ":child().",
    Port = open_port({spawn_executable, os:find_executable("erl")},
        [{args, ["-noshell"] ++ Paths ++ ["-eval", Run]}, stderr_to_stdout, exit_status, binary,
         {env, [{binary_to_list(Name), binary_to_list(Value)}]}]),
    {os_pid, Pid} = erlang:port_info(Port, os_pid),
    {Port, Pid}.

%% End it at once, and wait until it is gone. `erl` replaces itself by the
%% emulator, so the ID is the emulator's.
kill({Port, Pid}) ->
    os:cmd("kill -9 " ++ integer_to_list(Pid)),
    ended(Port).

running({Port, _}) -> erlang:port_info(Port) =/= undefined.

ended(Port) ->
    receive
        {Port, {exit_status, _}} -> nil;
        {Port, {data, _}} -> ended(Port)
    after 10000 -> erlang:error(child_does_not_end)
    end.
socket() -> list_to_binary(os:getenv("SHIRE_SOCKET","")).
scenario() -> list_to_binary(os:getenv("SHIRE_SCENARIO","")).
%% Lead the address of `start_standby` in `scripts/cluster` to a server.
lead(Server) ->
    Socket = filename:join([socket(), "address", ".s.PGSQL.5432"]),
    Next = <<Socket/binary, ".next">>,
    ok = file:make_symlink(filename:join(["..", Server, ".s.PGSQL.5432"]), Next),
    ok = file:rename(Next, Socket),
    nil.
micros() -> erlang:monotonic_time(microsecond).

raises(Work) ->
    try Work() of _ -> false catch error:_ -> true end.

%% The error of a failed `let assert` that Work raises, as text, and the function
%% on top of the stack it is raised with.
raised_in(Work) ->
    try Work() of _ -> {error, nil}
    catch error:#{gleam_error := let_assert, value := {error, Error}}:Stack ->
        [{_, Name, _, _} | _] = Stack,
        {ok, {gleam@string:inspect(Error), atom_to_binary(Name)}}
    end.

%% How many times this process has counted Key, this time included.
count(Key) ->
    N = case get({count, Key}) of undefined -> 1; M -> M + 1 end,
    put({count, Key}, N),
    N.

quietly(Work) ->
    #{level := Level} = logger:get_primary_config(),
    logger:set_primary_config(level, none),
    try Work() after logger:set_primary_config(level, Level) end.

%% How many connections wait in a pool although their process is dead.
dead(Name) ->
    {_, Queue, _} = sys:get_state(Name),
    length([Holder || {{_, Holder}} <- ets:tab2list(Queue),
                      not is_process_alive(ets:lookup_element(Holder, '__info__', 2))]).

%% Run Work, and end what it has started and linked to this process: its pools.
alone(Work) ->
    {links, Before} = process_info(self(), links),
    Value = Work(),
    {links, After} = process_info(self(), links),
    lists:foreach(fun(Pid) ->
        unlink(Pid),
        Ref = monitor(process, Pid),
        exit(Pid, shutdown),
        receive {'DOWN', Ref, _, _, _} -> ok
        after 10000 -> erlang:error({does_not_end, Pid}) end
    end, [Pid || Pid <- After -- Before, is_pid(Pid)]),
    Value.

raised(Work) ->
    try {returned, Work()} catch _:Reason -> Reason end.

%% Compare with what `shire_ffi:with_connection` reads and makes. A mismatch
%% raises with what was found.
pool_shape({pool, Name}, Name) -> nil;
pool_shape(Other, _) -> erlang:error({pog_writes_a_pool_as, Other}).

%% The connection that pog holds, and one that pgo's checkout gives with the
%% options Shire uses. Its holder is a table that the caller owns.
connection_shape({single_connection, Conn}, Name) ->
    Until = erlang:monotonic_time(millisecond) + 5000,
    case pgo:checkout(Name, [{timeout, infinity}, {deadline, Until}]) of
        {ok, {_, _, _, Holder} = Held, Other}
          when element(1, Other) =:= element(1, Conn), tuple_size(Other) =:= tuple_size(Conn) ->
            Self = self(),
            Self = ets:info(Holder, owner),
            pgo:checkin(Held, Other),
            nil;
        Found -> erlang:error({pgo_answers_a_checkout_with, Found})
    end;
connection_shape(Other, _) -> erlang:error({pog_writes_a_connection_as, Other}).

%% What `shire_ffi:driver` makes of an exception in a module of each package of the
%% driver, and of one in a module that is only named like them.
driver_raises() ->
    Made = fun(Work) ->
        try shire_ffi:driver(Work) of {error, nil} -> lost catch _:_ -> raised end
    end,
    {[Made(fun() -> pog_ffi:query(nothing, <<>>, [], 1) end),
      Made(fun() -> pgo_handler:extended_query(nothing, <<>>, [], none) end),
      Made(fun() -> pg_int8:encode(none, none, none), nil end)],
     Made(fun() -> pog_lookalike:checked({error, <<>>}) end)}.

%% The same in a program that has started and loaded no application.
unstarted() ->
    Paths = lists:append([["-pa", P] || P <- code:get_path(), filelib:is_dir(P)]),
    Run = "undefined = application:get_key(pog, modules), "
        "io:format(\"~p.\", [shire_test_ffi:driver_raises()]), halt().",
    Port = open_port({spawn_executable, os:find_executable("erl")},
        [{args, ["-noshell"] ++ Paths ++ ["-eval", Run]}, stderr_to_stdout, exit_status, binary]),
    printed(Port, <<>>).

printed(Port, Text) ->
    receive
        {Port, {data, More}} -> printed(Port, <<Text/binary, More/binary>>);
        {Port, {exit_status, _}} -> Text
    after 20000 -> erlang:error(child_does_not_end)
    end.

other_pool() -> {pool_of_another_version, shire}.
unknown_pool() -> {shire_unknown_driver, {pool, other_pool()}}.

%% How many attempts run beside each other in a context, after six that ended
%% as First says. One holds its place all the time, so the lane is not a new one.
granted_after(First) ->
    Scope = {test_scope, make_ref()},
    Until = erlang:monotonic_time(millisecond) + 5000,
    Self = self(),
    Hold = fun() ->
        spawn_link(fun() ->
            shire_admission:with_slot(Scope, caller, false, 16, Until, fun() ->
                Self ! {Scope, self()},
                receive go -> {done, {ok, nil}} end
            end)
        end)
    end,
    Held = Hold(),
    receive {Scope, Held} -> ok end,
    Ended = case First of
        <<"broken">> -> broken;
        <<"contended">> -> {contended, lock}
    end,
    [Ended = shire_admission:with_slot(Scope, caller, true, 16, Until, fun() -> Ended end)
     || _ <- lists:seq(1, 6)],
    Others = [Hold() || _ <- lists:seq(1, 12)],
    N = granted(Scope, 1),
    [begin unlink(P), exit(P, kill) end || P <- [Held | Others]],
    N.

granted(Scope, N) ->
    receive {Scope, _} -> granted(Scope, N + 1)
    after 200 -> N
    end.

%% What Work returns, and the first 60 characters of each statement that this
%% process gave to the driver meanwhile.
statements(Work) ->
    Self = self(),
    Heard = spawn_link(fun() -> heard([]) end),
    Sent = {pgo_handler, extended_query, 6},
    erlang:trace_pattern(Sent, true, [local]),
    erlang:trace(Self, true, [call, {tracer, Heard}]),
    Result = Work(),
    erlang:trace(Self, false, [call]),
    erlang:trace_pattern(Sent, false, [local]),
    Delivered = erlang:trace_delivered(Self),
    receive {trace_delivered, Self, Delivered} -> ok end,
    Heard ! {give, Self},
    receive {Heard, Queries} -> {Result, Queries} end.

heard(Queries) ->
    receive
        {trace, _, call, {_, _, [_, Query | _]}} ->
            heard([string:slice(unicode:characters_to_binary(Query), 0, 60) | Queries]);
        {give, To} -> To ! {self(), lists:reverse(Queries)}
    end.
