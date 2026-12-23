-module(check_ffi).
-export([socket/0, database/0, role/0, micros/0, kill_poller/1]).
socket() -> list_to_binary(os:getenv("SHIRE_SOCKET","")).
database() -> list_to_binary(os:getenv("SHIRE_DATABASE","")).
role() -> list_to_binary(os:getenv("SHIRE_ROLE","")).
micros() -> erlang:monotonic_time(microsecond).

kill_poller(Sup) ->
    [{_, Pid, worker, _}] = supervisor:which_children(Sup),
    exit(Pid, kill).
