-module(folio_test_ffi).
-export([socket/0, micros/0]).
socket() -> list_to_binary(os:getenv("FOLIO_SOCKET","")).
micros() -> erlang:monotonic_time(microsecond).
