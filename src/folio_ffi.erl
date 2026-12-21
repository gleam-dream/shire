-module(folio_ffi).
-export([child_id/2, checkout_guard/1]).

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
