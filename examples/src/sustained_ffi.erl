-module(sustained_ffi).
-export([memory_kb/0, processes/0, windows/0, window_ms/0, require_settled/0, collect/0]).

memory_kb() -> erlang:memory(total) div 1024.
processes() -> erlang:system_info(process_count).

windows() ->
    case string:to_integer(os:getenv("SHIRE_WINDOWS", "6")) of
        {N, _} when is_integer(N), N > 0 -> N;
        _ -> 6
    end.

window_ms() ->
    case string:to_integer(os:getenv("SHIRE_WINDOW_MS", "10000")) of
        {N, _} when is_integer(N), N > 0 -> N;
        _ -> 10000
    end.

require_settled() -> os:getenv("SHIRE_REQUIRE_SETTLED", "0") =:= "1".

%% Collect every process so memory reflects what is retained.
collect() ->
    [erlang:garbage_collect(P) || P <- erlang:processes()],
    nil.
