%% Fault injection and measurement for the adversity modules only.
-module(adversity_ffi).
-export([dead/1, env/1, millis/0, kill_admission/0, admission_alive/0, waiting/0,
         settled_memory/0, process_memory/1, supervisor_worker/1,
         kill/1, write_marker/1, marker_exists/1,
         count_retry/0, retries/0, beside/3, hear/2]).

env(Name) ->
    list_to_binary(os:getenv(binary_to_list(Name), "")).

millis() -> erlang:monotonic_time(millisecond).

%% Brutally kill the local admission manager if it is running.
kill_admission() ->
    case whereis(shire_admission) of
        undefined -> false;
        Pid -> exit(Pid, kill), true
    end.

admission_alive() ->
    case whereis(shire_admission) of
        undefined -> false;
        Pid -> is_process_alive(Pid)
    end.

%% Turns in line for a place of their context, beyond those that have one. The
%% record is `lane` in `shire_admission`.
waiting() ->
    {Lanes, _} = sys:get_state(shire_admission),
    lists:sum([length(Queue) - Running
               || {{schema, _}, {lane, _, _, Running, Queue, _, _}} <- maps:to_list(Lanes)]).

%% Total VM memory after a full collection of every process.
settled_memory() ->
    [erlang:garbage_collect(P) || P <- erlang:processes()],
    erlang:memory(total).

process_memory(Pid) ->
    case erlang:process_info(Pid, memory) of
        {memory, Bytes} -> Bytes;
        undefined -> 0
    end.

supervisor_worker(Sup) ->
    [{_, Pid, worker, _}] = supervisor:which_children(Sup),
    Pid.

kill(Pid) -> exit(Pid, kill), nil.

write_marker(Path) ->
    ok = file:write_file(Path, <<"1">>), nil.

marker_exists(Path) -> filelib:is_regular(Path).

%% Redeliveries on expected faults in this VM, counted by adversity_support.
retry_counter() ->
    case persistent_term:get(adversity_retries, undefined) of
        undefined ->
            C = counters:new(1, [atomics]),
            persistent_term:put(adversity_retries, C),
            C;
        C -> C
    end.

count_retry() -> counters:add(retry_counter(), 1, 1), nil.

retries() -> counters:get(retry_counter(), 1).

%% Run Work beside another program of this code, `Module:main()` with these
%% variables in its environment. Work gets the program and its process ID. The
%% program is killed at the end, also if it was stopped or Work raised.
beside(Module, Variables, Work) ->
    Code = [P || P <- code:get_path(), not lists:prefix(code:lib_dir(), P)],
    Run = "logger:set_primary_config(level, none), {ok, _} = application:ensure_all_started(shire_examples), "
        ++ binary_to_list(Module) ++ ":main(), halt().",
    Port = open_port({spawn_executable, os:find_executable("erl")},
                     [{args, ["-noshell", "-pa" | Code] ++ ["-eval", Run]},
                      {env, [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Variables]},
                      {line, 4096}, binary, exit_status, use_stdio]),
    {os_pid, Pid} = erlang:port_info(Port, os_pid),
    try Work(Port, Pid)
    after patience_ffi:signal([Pid], <<"KILL">>)
    end.

%% The next line that the program says, within Ms.
hear(Port, Ms) ->
    receive
        {Port, {data, {_, Line}}} -> {ok, Line};
        {Port, {exit_status, _}} -> {error, nil}
    after Ms -> {error, nil}
    end.

%% How many connections wait in a pool although their process is dead.
dead(Name) ->
    {_, Queue, _} = sys:get_state(Name),
    length([Holder || {{_, Holder}} <- ets:tab2list(Queue),
                      not is_process_alive(ets:lookup_element(Holder, '__info__', 2))]).
