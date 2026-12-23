%% Another module of the driver's setting that takes integer types for itself,
%% for `integer_check`: `claim` says which. It drops the bits that do not fit,
%% as the driver's own modules do.
-module(shire_test_claims).
-behaviour(pg_types).
-include_lib("pg_types/include/pg_types.hrl").
-export([claim/1, with_modules/2, init/1, encode/2, decode/2, type_spec/0]).

claim(Send) -> persistent_term:put(?MODULE, Send).

%% Run Work while the driver's setting holds these modules. A pool reads the
%% setting when it connects.
with_modules(Modules, Work) ->
    Before = application:get_env(pg_types, modules, []),
    application:set_env(pg_types, modules, [binary_to_existing_atom(M) || M <- Modules]),
    try Work() after application:set_env(pg_types, modules, Before) end.

init(_) -> {[persistent_term:get(?MODULE)], []}.

encode(N, #type_info{typlen = Bytes}) when is_integer(N) ->
    <<Bytes:32, N:(Bytes * 8)>>.

decode(Bin, _) ->
    Bits = bit_size(Bin),
    <<N:Bits/signed>> = Bin,
    N.

type_spec() -> "integer()".
