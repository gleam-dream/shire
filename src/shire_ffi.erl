-module(shire_ffi).
-export([child_id/3, with_connection/3, contend/1, lose/0, broke/0, astray/0, attempt/1, driver/1, after_raise/2,
         digest/1, clock/0, left/1, watch/2, remember/1, standing/1, locked/0,
         flag/0, raise_flag/1, raised/1]).

%% Constant-size keys even for a chain of thousands of deliveries.
child_id(Origin, Parent, Index) ->
    Named = case Origin of
        <<>> -> Parent;
        _ -> <<Origin/binary, 0, Parent/binary>>
    end,
    Digest = crypto:hash(sha256, <<Index:64, Named/binary>>),
    <<"work:", (binary:encode_hex(Digest, lowercase))/binary>>.

%% Run Work on a connection of the pool: {ok, Result}, or {error, nil} if none
%% was to be had by Until. The driver closes the connection at Until if it is
%% still out then, whatever it is waiting for, COMMIT included.
%%
%% pog's own checkout takes no limit, and pgo's has none for its queue: it
%% waits for the pool's answer. So a process of its own waits there, and gives
%% the connection's holder to the caller. Killed while it waits, it leaves an
%% entry that the pool skips. From then on the caller owns the holder, as after
%% pog's checkout: if the caller dies, the pool closes the connection.
%%
%% This knows how pog 4.1 writes a pool and a connection, and what pgo 0.20
%% gives for a checkout. Another version of either must not look like a pool
%% that is always busy: a shape that is not known raises, through `driver` too.
%% `test/driver_check` compares the shapes with the driver's own.
with_connection({pool, Name}, Until, Work) ->
    case checkout(Name, Until) of
        {ok, Held, Conn} ->
            try Work({single_connection, Conn}) of
                Value -> pgo:checkin(Held, Conn), {ok, Value}
            catch
                throw:shire_standby ->
                    pgo_pool:disconnect(Held, {error, standby}, Conn, []),
                    throw(shire_standby);
                Class:Reason:Stack ->
                    pgo:checkin(Held, Conn),
                    erlang:raise(Class, Reason, Stack)
            end;
        error -> {error, nil}
    end;
with_connection(Pool, _, _) -> unknown({pool, Pool}).

unknown(Shape) -> erlang:error({shire_unknown_driver, Shape}).

checkout(Name, Until) ->
    Self = self(),
    Tag = make_ref(),
    {Pid, Ref} = spawn_monitor(fun() -> fetch(Name, Until, Self, Tag) end),
    receive
        {'ETS-TRANSFER', _, _, {Tag, Held, Conn}} ->
            erlang:demonitor(Ref, [flush]),
            {ok, Held, Conn};
        {'DOWN', Ref, process, Pid, {{shire_unknown_driver, Shape}, _}} -> unknown(Shape);
        {'DOWN', Ref, process, Pid, _} -> error
    after left(Until) ->
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, _} -> ok end,
        receive {'ETS-TRANSFER', _, _, {Tag, Held, Conn}} -> pgo:checkin(Held, Conn)
        after 0 -> ok
        end,
        error
    end.

%% The process of an idle connection dies with its socket, but pgo leaves the
%% connection in the pool, takes it back after each failure, and tests only a
%% pool that rests. So after a restart of the server a busy pool would keep all
%% of its dead connections. One that comes up here is thrown away for the next.
fetch(Name, Until, Caller, Tag) ->
    try pgo:checkout(Name, [{timeout, infinity}, {deadline, Until}]) of
        {ok, {_, _, _, Holder} = Held, Conn} when is_pid(element(2, Conn)) ->
            case is_process_alive(element(2, Conn)) of
                true ->
                    try ets:give_away(Holder, Caller, {Tag, Held, Conn})
                    catch error:badarg -> pgo:checkin(Held, Conn)
                    end;
                false ->
                    pgo_pool:disconnect(Held, {error, closed}, Conn, []),
                    fetch(Name, Until, Caller, Tag)
            end;
        {error, _} -> ok;
        Other -> unknown({checkout, Other})
    catch exit:_ -> ok
    end.

%% Contention ends a transaction attempt: PostgreSQL has already aborted it.
%% It is thrown as a private term and caught only where the attempt ends, so
%% no returned fault can be mistaken for it. The driver rolls back first.
contend(Conflict) -> throw({shire_contention, Conflict}).

%% The connection failed before COMMIT was sent: nothing was committed.
lose() -> throw(shire_lost).

%% The save broke a constraint that the decision named, in an attempt that
%% cannot undo it.
broke() -> throw(shire_broken).

%% The server takes no writes. The address can lead to another one a moment later,
%% but a connection stays with its server, so this one is not given back.
astray() -> throw(shire_standby).

attempt(Work) ->
    try Work() of
        Result -> {done, Result}
    catch
        throw:{shire_contention, Conflict} -> {contended, Conflict};
        throw:shire_lost -> lost;
        throw:shire_standby -> {done, {error, standby}};
        throw:shire_broken -> broken
    end.

%% What Then raises takes the place of the first exception.
after_raise(Work, Then) ->
    try Work()
    catch Class:Reason:Stack ->
        Then(),
        erlang:raise(Class, Reason, Stack)
    end.

%% Run one transaction through the driver: {ok, Result}, or {error, nil}
%% if the driver itself raised. pog 4.1 raises for pgo errors it cannot
%% convert (function_clause in pog_ffi:convert_error/1, for instance on
%% einval or enotconn after a restart). Exceptions raised by application code, Shire's
%% private signals and a driver of an unknown version pass through unchanged.
driver(Work) ->
    try Work() of
        Result -> {ok, Result}
    catch
        Class:Reason:Stack ->
            case driver_fault(Class, Reason, Stack) of
                true -> {error, nil};
                false -> erlang:raise(Class, Reason, Stack)
            end
    end.

driver_fault(throw, _, _) -> false;
driver_fault(error, {shire_unknown_driver, _}, _) -> false;
driver_fault(error, #{gleam_error := _, module := <<"pog">>}, _) -> true;
driver_fault(_, _, Stack) ->
    case [M || {M, _, _, _} <- Stack, not plumbing(M)] of
        [M | _] -> lists:any(fun(Package) -> lists:member(M, modules(Package)) end,
                             [pog, pgo, pg_types]);
        [] -> false
    end.

%% A module is the driver's by its package: an application may give a name that
%% begins in the same way. A program that did not start the driver as an
%% application has not loaded the list either.
modules(Package) ->
    case application:get_key(Package, modules) of
        {ok, Modules} -> Modules;
        undefined ->
            case application:load(Package) of
                {error, {already_loaded, _}} -> modules(Package);
                ok -> modules(Package);
                {error, _} -> []
            end
    end.

%% Library frames that may sit above the driver's own.
plumbing(M) ->
    lists:member(M, [erlang, prim_inet, inet, gen_tcp, ssl, gen, gen_server,
                     gen_statem, proc_lib, lists, maps, proplists, io_lib,
                     unicode, binary]).

%% One bit that all processes of the node share, for as long as somebody holds it.
flag() -> atomics:new(1, []).
raise_flag(Flag) -> atomics:put(Flag, 1, 1), nil.
raised(Flag) -> atomics:get(Flag, 1) =:= 1.

digest(Text) -> binary:encode_hex(crypto:hash(sha256, Text), lowercase).

clock() -> erlang:monotonic_time(millisecond).

%% Milliseconds until a time of `clock`, as a wait: never below 0, and within
%% what a timer takes.
left(Until) -> min(max(Until - clock(), 0), 16#ffffffff).

%% Run a port's function: {returned, Result, FirstFailure, Locked}, or unreadable
%% if the driver raised on a value. Work is given a reference that names this
%% call. The first failure a port helper makes and the number of locking reads are
%% kept in the process dictionary while the function runs, so a port that
%% drops a failure cannot commit. Raised(FirstFailure, AssertedError) may throw to
%% end the attempt; if it returns, the exception goes on unchanged.
watch(Work, Raised) ->
    Call = make_ref(),
    Outer = put(shire_port, {Call, none, 0}),
    try Work(Call) of
        Result ->
            {_, Failure, Locked} = get(shire_port),
            {returned, Result, Failure, Locked}
    catch
        error:Reason:Stack ->
            case unreadable(Stack) of
                true -> unreadable;
                false ->
                    {_, Failure, _} = get(shire_port),
                    Raised(Failure, asserted(Reason)),
                    erlang:raise(error, Reason, Stack)
            end
    after
        put(shire_port, Outer)
    end.

%% Outside a port's function nothing is kept.
remember(Failure) ->
    case get(shire_port) of
        {Call, none, Locked} -> put(shire_port, {Call, {some, Failure}, Locked});
        _ -> ok
    end,
    Failure.

%% The failure kept so far, or an error if this is not the call that Call names.
standing(Call) ->
    case get(shire_port) of
        {Call, Kept, _} -> {ok, Kept};
        _ -> {error, nil}
    end.

%% One more read of this call that locks rows.
locked() ->
    {Call, Kept, Locked} = get(shire_port),
    put(shire_port, {Call, Kept, Locked + 1}),
    nil.

asserted(#{gleam_error := let_assert, value := {error, Error}}) -> {some, Error};
asserted(_) -> none.

%% pgo raises while it decodes a row whose type it cannot read, such as
%% void, after it has read the rest of the answer. It returns the bare
%% `badarg` of a parameter it cannot encode, which pog cannot convert.
unreadable([{pog_ffi, convert_error, [badarg], _} | _]) -> true;
unreadable(Stack) -> lists:keymember(pgo_protocol, 1, Stack).
