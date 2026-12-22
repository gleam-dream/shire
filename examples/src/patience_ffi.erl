-module(patience_ffi).
-export([signal/2, one_thread/0]).

%% Stop or continue server processes of the disposable cluster.
signal(Pids, Signal) ->
    [os:cmd("kill -" ++ binary_to_list(Signal) ++ " " ++ integer_to_list(P)) || P <- Pids],
    nil.

%% Run every process of this program on one thread of the operating system.
one_thread() ->
    erlang:system_flag(schedulers_online, 1),
    nil.
