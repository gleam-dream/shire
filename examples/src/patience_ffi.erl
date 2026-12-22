-module(patience_ffi).
-export([signal/2]).

%% Stop or continue server processes of the disposable cluster.
signal(Pids, Signal) ->
    [os:cmd("kill -" ++ binary_to_list(Signal) ++ " " ++ integer_to_list(P)) || P <- Pids],
    nil.
