-module(reservations_ffi).
-export([socket/0, counters/0, bump/1, count/1, remember/2]).

socket() -> list_to_binary(os:getenv("FOLIO_SOCKET", "")).

%% A public named table for counting receiver calls across poller processes.
counters() ->
    case ets:info(reservations_counters) of
        undefined ->
            ets:new(reservations_counters, [named_table, public, set]),
            nil;
        _ -> nil
    end.

bump(Key) -> ets:update_counter(reservations_counters, Key, 1, {Key, 0}).

count(Key) ->
    case ets:lookup(reservations_counters, Key) of
        [{_, N}] -> N;
        [] -> 0
    end.

%% Keep the first value stored under a key and return it.
remember(Key, Value) ->
    ets:insert_new(reservations_counters, {{first, Key}, Value}),
    [{_, First}] = ets:lookup(reservations_counters, {first, Key}),
    First.
