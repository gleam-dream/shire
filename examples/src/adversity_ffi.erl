%% Fault injection and measurement for the adversity modules only.
-module(adversity_ffi).
-export([env/1, millis/0, kill_admission/0, admission_alive/0, waiting/0,
         settled_memory/0, process_memory/1, supervisor_worker/1,
         kill/1, write_marker/1, marker_exists/1,
         count_retry/0, retries/0]).

env(Name) ->
    list_to_binary(os:getenv(binary_to_list(Name), "")).

millis() -> erlang:monotonic_time(millisecond).

%% Brutally kill the local admission manager if it is running.
kill_admission() ->
    case whereis(folio_admission) of
        undefined -> false;
        Pid -> exit(Pid, kill), true
    end.

admission_alive() ->
    case whereis(folio_admission) of
        undefined -> false;
        Pid -> is_process_alive(Pid)
    end.

%% Turns in line for a place of their context, beyond those that have one. The
%% record is `lane` in `folio_admission`.
waiting() ->
    {Lanes, _} = sys:get_state(folio_admission),
    lists:sum([length(Queue) - Running
               || {{schema, _}, {lane, _, _, Running, Queue}} <- maps:to_list(Lanes)]).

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
