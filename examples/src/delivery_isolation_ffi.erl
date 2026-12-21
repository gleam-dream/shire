%% Call counters and a supervisor stop for delivery_isolation only.
-module(delivery_isolation_ffi).
-export([setup/0, bump/1, count/1, stop/1, kill_caller/0]).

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

%% Stop a supervisor and wait for its workers to finish their page.
stop(Pid) -> gen_server:stop(Pid, normal, 15000), nil.

%% Kill the process this one is linked to: for a receiver call, the
%% delivery lane that is waiting for it.
kill_caller() ->
    {links, [Lane | _]} = erlang:process_info(self(), links),
    exit(Lane, kill),
    nil.
