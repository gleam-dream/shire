-module(delivery_faults_ffi).
-export([setup/0, bump/1, count/1]).

setup() ->
    case ets:info(delivery_faults) of
        undefined -> ets:new(delivery_faults, [named_table, public, set]), nil;
        _ -> ets:delete_all_objects(delivery_faults), nil
    end.

bump(Key) -> ets:update_counter(delivery_faults, Key, 1, {Key, 0}).

count(Key) ->
    case ets:lookup(delivery_faults, Key) of
        [{_, N}] -> N;
        [] -> 0
    end.
