%% Driver faults for boundary_faults only.
%%
%% pog 4.1 converts only a few pgo error shapes; any other, such as the
%% {error, einval} a socket gives when it is read while another process has
%% switched it to active mode during a database restart, raises
%% function_clause in pog_ffi:convert_error/1. That race cannot be timed
%% from a test, so this module reloads pog_ffi in the test VM with a thin
%% wrapper that raises that very exception, from that very function, at one
%% chosen point of one chosen process. Nothing else in pog or pgo changes.
-module(boundary_faults_ffi).
-export([install/0, arm/1, arm_returned/1, outcome/1, sever_after/1]).

-define(FLAG, boundary_faults_fault).

%% Wrap pog_ffi:query/4, which every statement goes through, also BEGIN, COMMIT
%% and ROLLBACK. Idempotent.
install() ->
    case erlang:function_exported(pog_ffi, '$boundary_query', 4) of
        true -> nil;
        false ->
            {_, Beam, _} = code:get_object_code(pog_ffi),
            {ok, {_, [{abstract_code, {raw_abstract_v1, Forms}}]}} =
                beam_lib:chunks(Beam, [abstract_code]),
            Renamed = [rename(F) || F <- Forms],
            {Init, [Eof]} = lists:split(length(Renamed) - 1, Renamed),
            Extra = [form(S) || S <- wrappers()],
            Export = {attribute, 0, export, [{'$boundary_query', 4}]},
            {Head, Body} = lists:splitwith(
                             fun({attribute, _, A, _}) -> A =/= spec andalso A =/= type;
                                (_) -> false end, Init),
            {ok, pog_ffi, Bin} = compile:forms(Head ++ [Export] ++ Body ++ Extra ++ [Eof],
                                               [return_errors, nowarn_unused_function]),
            code:purge(pog_ffi),
            {module, pog_ffi} = code:load_binary(pog_ffi, "pog_ffi.erl", Bin),
            nil
    end.

rename({function, L, query, 4, Cs}) -> {function, L, '$boundary_query', 4, Cs};
rename(F) -> F.

wrappers() ->
    ["query(Pool, Sql, Arguments, Timeout) ->
          case persistent_term:get(boundary_faults_fault, none) of
              {statement, Pid} when Pid =:= self() ->
                  persistent_term:erase(boundary_faults_fault),
                  convert_error(einval);
              {returned, Pid, Error} when Pid =:= self() ->
                  persistent_term:erase(boundary_faults_fault),
                  {error, Error};
              {commit, Pid} when Pid =:= self(), Sql =:= <<\"COMMIT\">> ->
                  persistent_term:erase(boundary_faults_fault),
                  _ = '$boundary_query'(Pool, Sql, Arguments, Timeout),
                  convert_error(einval);
              {rollback, Pid} when Pid =:= self(), Sql =:= <<\"ROLLBACK\">> ->
                  persistent_term:erase(boundary_faults_fault),
                  _ = '$boundary_query'(Pool, Sql, Arguments, Timeout),
                  convert_error(einval);
              {rollback_lost, Pid} when Pid =:= self(), Sql =:= <<\"ROLLBACK\">> ->
                  persistent_term:erase(boundary_faults_fault),
                  _ = '$boundary_query'(Pool, Sql, Arguments, Timeout),
                  {error, query_timeout};
              {'begin', Pid} when Pid =:= self(), binary_part(Sql, 0, 5) =:= <<\"BEGIN\">> ->
                  persistent_term:erase(boundary_faults_fault),
                  convert_error(einval);
              {slow, Pid} when Pid =:= self(), binary_part(Sql, 0, 5) =:= <<\"BEGIN\">> ->
                  persistent_term:erase(boundary_faults_fault),
                  timer:sleep(200),
                  '$boundary_query'(Pool, Sql, Arguments, Timeout);
              _ -> '$boundary_query'(Pool, Sql, Arguments, Timeout)
          end."].

form(Source) ->
    {ok, Tokens, _} = erl_scan:string(Source),
    {ok, Form} = erl_parse:parse_form(Tokens),
    Form.

%% The calling process's next statement raises before it is sent
%% (statement), or its next COMMIT or ROLLBACK is sent and then raises before the
%% answer is read (commit, rollback) or finds the connection closed
%% (rollback_lost), or its next BEGIN raises before it is sent
%% (begin) or takes 200 ms (slow).
arm(starting) -> arm('begin');
arm(Point) ->
    persistent_term:put(?FLAG, {Point, self()}),
    nil.

%% The calling process's next statement is not sent and returns, as pog
%% converts them, the error of a connection closed under it (closed), of a
%% server shutting down (shutdown), or of a session that was idle in its
%% transaction for too long (idle). The connection itself stays usable,
%% so the rollback succeeds.
arm_returned(closed) -> arm_returned_error(query_timeout);
arm_returned(shutdown) ->
    arm_returned_error({postgresql_error, <<"57P01">>, <<"admin_shutdown">>,
                        <<"terminating connection due to administrator command">>});
arm_returned(idle) ->
    arm_returned_error({postgresql_error, <<"25P03">>,
                        <<"idle_in_transaction_session_timeout">>,
                        <<"terminating connection due to idle-in-transaction timeout">>}).

arm_returned_error(Error) ->
    persistent_term:put(?FLAG, {returned, self(), Error}),
    nil.

%% Run Work and report a raise instead of propagating it.
outcome(Work) ->
    try Work() of
        Result -> {ok, Result}
    catch
        Class:Reason:Stack ->
            Top = case Stack of
                      [{M, F, A, _} | _] when is_list(A) -> {M, F, length(A)};
                      [{M, F, A, _} | _] -> {M, F, A};
                      _ -> none
                  end,
            {error, unicode:characters_to_binary(
                      io_lib:format("~p:~0p in ~0p", [Class, Reason, Top]))}
    end.

%% After Ms, kill every pgo connection process in this VM, as a database
%% restart does: a transaction waiting on one of their sockets finds it
%% closed.
sever_after(Ms) ->
    spawn(fun() ->
              timer:sleep(Ms),
              [exit(P, kill) || P <- erlang:processes(), pgo_connection(P)]
          end),
    nil.

pgo_connection(P) ->
    case erlang:process_info(P, dictionary) of
        {dictionary, D} ->
            case proplists:get_value('$initial_call', D) of
                {pgo_connection, _, _} -> true;
                _ -> false
            end;
        _ -> false
    end.
