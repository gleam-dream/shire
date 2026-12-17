-module(support_ffi).
-export([getenv/1, monotonic_microseconds/0]).

%% An environment variable of the test run, if set.
getenv(Name) ->
    case os:getenv(unicode:characters_to_list(Name)) of
        false -> {error, nil};
        Value -> {ok, unicode:characters_to_binary(Value)}
    end.

%% The test run's monotonic clock, to measure how fast the simulation runs.
monotonic_microseconds() -> erlang:monotonic_time(microsecond).
