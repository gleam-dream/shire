-module(canton_postgres_ffi).
-export([postgres_turn/1, postgres_backend/1]).

%% A native handle, when it is the Postgres backend's.
postgres_turn({postgres_turn, _, _, _, _} = Handle) -> {ok, Handle};
postgres_turn(_) -> {error, nil}.

postgres_backend({postgres_backend, _} = Handle) -> {ok, Handle};
postgres_backend(_) -> {error, nil}.
