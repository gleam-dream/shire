-module(trial_ffi).
-export([child/1, running/1, end_child/1, kill/1, kill_worker/1]).

%% Another program with this code and environment. It runs `Module:child()`.
child(Module) ->
    Paths = lists:append([["-pa", P] || P <- code:get_path(), filelib:is_dir(P)]),
    Run = "{ok, _} = application:ensure_all_started(supplier), " ++ binary_to_list(Module) ++ ":child(), halt().",
    Port = open_port({spawn_executable, os:find_executable("erl")},
        [{args, ["-noshell"] ++ Paths ++ ["-eval", Run]}, stderr_to_stdout, exit_status, binary]),
    {os_pid, Pid} = erlang:port_info(Port, os_pid),
    {Port, Pid}.

%% `erl` replaces itself by the emulator, so the ID is the emulator's.
kill({Port, Pid}) ->
    os:cmd("kill -9 " ++ integer_to_list(Pid)),
    end_child({Port, Pid}).

running({Port, _}) -> erlang:port_info(Port) =/= undefined.

%% Wait for its end. Gives its exit status and what it said.
end_child({Port, _}) -> ended(Port, <<>>).
ended(Port, Said) ->
    receive
        {Port, {data, More}} -> ended(Port, <<Said/binary, More/binary>>);
        {Port, {exit_status, Status}} -> {Status, Said}
    after 60000 -> {-1, Said}
    end.

%% End what `runtime.start` has started, without a chance to finish anything.
kill_worker(Supervisor) ->
    unlink(Supervisor),
    Workers = [P || {_, P, _, _} <- supervisor:which_children(Supervisor), is_pid(P)],
    [begin
        Ref = monitor(process, P),
        exit(P, kill),
        receive {'DOWN', Ref, _, _, _} -> ok end
    end || P <- [Supervisor | Workers]],
    nil.
