-module(ledger_ffi).
-export([socket/0, env/1]).
socket() -> list_to_binary(os:getenv("FOLIO_SOCKET", "")).
env(Name) -> list_to_binary(os:getenv(binary_to_list(Name), "")).
