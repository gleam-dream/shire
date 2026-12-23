-module(supervision_ffi).
-export([admission/0, supervised/0, kill_admission/0]).

admission() ->
    case whereis(shire_admission) of
        undefined -> {error, nil};
        Pid -> {ok, Pid}
    end.

%% The manager's ancestor is the shire application's supervisor.
supervised() ->
    case whereis(shire_admission) of
        undefined -> false;
        Pid ->
            {dictionary, D} = process_info(Pid, dictionary),
            Sup = whereis(shire_sup),
            Ancestors = proplists:get_value('$ancestors', D, []),
            Sup =/= undefined andalso
                (lists:member(shire_sup, Ancestors) orelse lists:member(Sup, Ancestors))
    end.

kill_admission() ->
    case whereis(shire_admission) of
        undefined -> false;
        Pid -> exit(Pid, kill), true
    end.
