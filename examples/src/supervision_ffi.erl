-module(supervision_ffi).
-export([admission/0, supervised/0, kill_admission/0]).

admission() ->
    case whereis(folio_admission) of
        undefined -> {error, nil};
        Pid -> {ok, Pid}
    end.

%% The manager's ancestor is the folio application's supervisor.
supervised() ->
    case whereis(folio_admission) of
        undefined -> false;
        Pid ->
            {dictionary, D} = process_info(Pid, dictionary),
            Sup = whereis(folio_sup),
            Ancestors = proplists:get_value('$ancestors', D, []),
            Sup =/= undefined andalso
                (lists:member(folio_sup, Ancestors) orelse lists:member(Sup, Ancestors))
    end.

kill_admission() ->
    case whereis(folio_admission) of
        undefined -> false;
        Pid -> exit(Pid, kill), true
    end.
