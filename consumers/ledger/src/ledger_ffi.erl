-module(ledger_ffi).
-export([socket/0, monotonic_ms/0]).
socket() -> list_to_binary(os:getenv("FOLIO_SOCKET", "")).
monotonic_ms() -> erlang:monotonic_time(millisecond).
