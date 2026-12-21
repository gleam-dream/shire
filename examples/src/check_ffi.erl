-module(check_ffi).
-export([socket/0, role/0, micros/0, kill_poller/1, file/1]).
socket() -> list_to_binary(os:getenv("FOLIO_SOCKET","")).
role() -> list_to_binary(os:getenv("FOLIO_ROLE","")).
file(Path) -> {ok, Text} = file:read_file(Path), Text.
micros() -> erlang:monotonic_time(microsecond).

kill_poller(Sup) ->
    [{_, Pid, worker, _}] = supervisor:which_children(Sup),
    exit(Pid, kill).
