-module(check_ffi).
-export([socket/0, role/0, micros/0]).
socket() -> list_to_binary(os:getenv("FOLIO_SOCKET","")).
role() -> list_to_binary(os:getenv("FOLIO_ROLE","")).
micros() -> erlang:monotonic_time(microsecond).
