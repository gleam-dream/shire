-module(folio_ffi).
-export([child_id/2, checkout_guard/1, contend/0, attempt/1]).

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

attempt(Work) ->
    try Work() of
        Result -> {done, Result}
    catch
        throw:folio_contention -> contended
    end.
