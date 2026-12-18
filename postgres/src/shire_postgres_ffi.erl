-module(shire_postgres_ffi).
-export([identity/1, rescue/1, postgres_turn/1, postgres_backend/1]).

%% A value as another type: used only where this backend put the value in
%% under the type it is read back as.
identity(Value) -> Value.

%% Run Fun; a crash of any class comes back as {error, Text}.
rescue(Fun) ->
    try {ok, Fun()}
    catch Class:Reason ->
        {error, unicode:characters_to_binary(
                  io_lib:format("~p: ~0p", [Class, Reason]))}
    end.

%% A native handle, when it is this backend's.
postgres_turn({postgres_turn, _, _, _, _, _} = Handle) -> {ok, Handle};
postgres_turn(_) -> {error, nil}.

postgres_backend({postgres_backend, _} = Handle) -> {ok, Handle};
postgres_backend(_) -> {error, nil}.
