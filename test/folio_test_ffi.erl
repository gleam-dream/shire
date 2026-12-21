-module(folio_test_ffi).
-export([socket/0, micros/0, raises/1, count/1, quietly/1]).
socket() -> list_to_binary(os:getenv("FOLIO_SOCKET","")).
micros() -> erlang:monotonic_time(microsecond).

raises(Work) ->
    try Work() of _ -> false catch error:_ -> true end.

%% How many times this process has counted Key, this time included.
count(Key) ->
    N = case get({count, Key}) of undefined -> 1; M -> M + 1 end,
    put({count, Key}, N),
    N.

quietly(Work) ->
    #{level := Level} = logger:get_primary_config(),
    logger:set_primary_config(level, none),
    try Work() after logger:set_primary_config(level, Level) end.
