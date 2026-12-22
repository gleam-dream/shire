-module(folio_ffi).
-export([child_id/2, checkout_guard/1, contend/0, lose/0, attempt/1, driver/1,
         digest/1, clock/0, watch/2, remember/1, standing/0]).

%% Constant-size keys even for a chain of thousands of deliveries.
child_id(Parent, Index) ->
    Digest = crypto:hash(sha256, <<Index:64, Parent/binary>>),
    <<"work:", (binary:encode_hex(Digest, lowercase))/binary>>.

%% PGO exits if its supervised pool disappears before checkout. Restrict
%% recovery to checkout itself. Do not translate a panic in application code.
checkout_guard(Work) ->
    try Work()
    catch
        exit:{noproc,{pgo_pool,checkout,_}} -> {error,busy};
        exit:{timeout,{pgo_pool,checkout,_}} -> {error,busy}
    end.

%% Contention ends a transaction attempt: PostgreSQL has already aborted it.
%% It is thrown as a private term and caught only where the attempt ends, so
%% no returned fault can be mistaken for it. The driver rolls back first.
contend() -> throw(folio_contention).

%% The connection failed before COMMIT was sent: nothing was committed.
lose() -> throw(folio_lost).

attempt(Work) ->
    try Work() of
        Result -> {done, Result}
    catch
        throw:folio_contention -> contended;
        throw:folio_lost -> lost
    end.

%% Run one transaction through the driver: {ok, Result}, or {error, nil}
%% if the driver itself raised. pog 4.1 raises for pgo errors it cannot
%% convert (function_clause in pog_ffi:convert_error/1, for instance on
%% einval or enotconn after a restart) and when its own rollback fails
%% (a let assert in pog). Exceptions raised by application code, Folio's
%% private signals and checkout exits pass through unchanged.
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
driver_fault(exit, {_, {pgo_pool, checkout, _}}, _) -> false;
driver_fault(error, #{gleam_error := _, module := <<"pog">>}, _) -> true;
driver_fault(_, _, Stack) ->
    case [M || {M, _, _, _} <- Stack, not plumbing(M)] of
        [M | _] -> driver_module(atom_to_binary(M));
        [] -> false
    end.

driver_module(<<"pog", _/binary>>) -> true;
driver_module(<<"pgo", _/binary>>) -> true;
driver_module(<<"pg_types", _/binary>>) -> true;
driver_module(_) -> false.

%% Library frames that may sit above the driver's own.
plumbing(M) ->
    lists:member(M, [erlang, prim_inet, inet, gen_tcp, ssl, gen, gen_server,
                     gen_statem, proc_lib, lists, maps, proplists, io_lib,
                     unicode, binary]).

digest(Text) -> binary:encode_hex(crypto:hash(sha256, Text), lowercase).

clock() -> erlang:monotonic_time(millisecond).

%% Run a port's function: {returned, Result, FirstFailure}, or unreadable if
%% the driver raised on a value. The first failure a port helper makes is
%% kept in the process dictionary while the function runs, so a port that
%% drops one cannot commit. Raised(FirstFailure, AssertedError) may throw to
%% end the attempt; if it returns, the exception goes on unchanged.
watch(Work, Raised) ->
    Outer = put(folio_port_failure, none),
    try Work() of
        Result -> {returned, Result, get(folio_port_failure)}
    catch
        error:Reason:Stack ->
            case unreadable(Stack) of
                true -> unreadable;
                false ->
                    Raised(get(folio_port_failure), asserted(Reason)),
                    erlang:raise(error, Reason, Stack)
            end
    after
        put(folio_port_failure, Outer)
    end.

%% Outside a port's function nothing is kept.
remember(Failure) ->
    case get(folio_port_failure) of
        none -> put(folio_port_failure, {some, Failure});
        _ -> ok
    end,
    Failure.

%% The failure kept so far, or an error outside a port's function.
standing() ->
    case get(folio_port_failure) of
        undefined -> {error, nil};
        Kept -> {ok, Kept}
    end.

asserted(#{gleam_error := let_assert, value := {error, Error}}) -> {some, Error};
asserted(_) -> none.

%% pgo raises while it decodes a row whose type it cannot read, such as
%% void, after it has read the rest of the answer. It returns the bare
%% `badarg` of a parameter it cannot encode, which pog cannot convert.
unreadable([{pog_ffi, convert_error, [badarg], _} | _]) -> true;
unreadable(Stack) -> lists:keymember(pgo_protocol, 1, Stack).
