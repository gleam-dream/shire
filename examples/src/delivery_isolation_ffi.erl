%% Call counters and a schema switch for delivery_isolation only.
-module(delivery_isolation_ffi).
-export([setup/0, bump/1, count/1]).

setup() ->
    case ets:info(delivery_isolation) of
        undefined -> ets:new(delivery_isolation, [named_table, public, set]), nil;
        _ -> ets:delete_all_objects(delivery_isolation), nil
    end.

bump(Key) -> ets:update_counter(delivery_isolation, Key, 1, {Key, 0}).

count(Key) ->
    case ets:lookup(delivery_isolation, Key) of
        [{_, N}] -> N;
        [] -> 0
    end.
