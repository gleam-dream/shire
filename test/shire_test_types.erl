%% A type of the application's own for `integer_check`: `pg_lsn`, which the
%% driver does not know, as an integer.
-module(shire_test_types).
-behaviour(pg_types).
-export([init/1, encode/2, decode/2, type_spec/0]).

init(_) -> {[<<"pg_lsn_send">>], []}.
encode(N, _) when is_integer(N) -> <<8:32, N:64>>.
decode(<<N:64>>, _) -> N.
type_spec() -> "integer()".
