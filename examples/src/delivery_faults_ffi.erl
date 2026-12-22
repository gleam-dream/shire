-module(delivery_faults_ffi).
-export([setup/0, bump/1, count/1, times/1]).

setup() ->
    case ets:info(delivery_faults) of
        undefined -> ets:new(delivery_faults, [named_table, public, set]), nil;
        _ -> ets:delete_all_objects(delivery_faults), nil
    end.

%% Count a call, and keep when it came.
bump(Key) ->
    N = ets:update_counter(delivery_faults, Key, 1, {Key, 0}),
    ets:insert(delivery_faults, {{Key, N}, erlang:monotonic_time(millisecond)}),
    N.

count(Key) ->
    case ets:lookup(delivery_faults, Key) of
        [{_, N}] -> N;
        [] -> 0
    end.

%% When each call came, in milliseconds, the first one first.
times(Key) ->
    [ets:lookup_element(delivery_faults, {Key, N}, 2) || N <- lists:seq(1, count(Key))].
