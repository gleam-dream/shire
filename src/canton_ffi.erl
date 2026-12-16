-module(canton_ffi).
-export([identity/1, rescue/1, unique/0, new_cell/1, cell_get/1,
         cell_set/2, memory_turn/1, memory_backend/1, postgres_turn/1,
         postgres_backend/1, term_cell/1, term_get/1,
         term_set/2, term_drop/1, holder/0, apply_after/2]).

%% A value as another type: used only where the library itself put the
%% value in under the type it is read back as.
identity(Value) -> Value.

%% Run Fun; a crash of any class comes back as {error, Text}.
rescue(Fun) ->
    try {ok, Fun()}
    catch Class:Reason ->
        {error, unicode:characters_to_binary(
                  io_lib:format("~p: ~0p", [Class, Reason]))}
    end.

%% An integer unique within this node.
unique() -> erlang:unique_integer([positive]).

%% A name for one start of a system, unique across nodes and restarts:
%% sixteen random bytes, in hex.
holder() -> binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).

%% A mutable integer cell, without a process.
new_cell(Value) ->
    Cell = atomics:new(1, [{signed, true}]),
    atomics:put(Cell, 1, Value),
    Cell.

cell_get(Cell) -> atomics:get(Cell, 1).

cell_set(Cell, Value) -> atomics:put(Cell, 1, Value), nil.

%% A native handle, when it is the memory backend's.
memory_turn({memory_turn, _, _, _, _, _} = Handle) -> {ok, Handle};
memory_turn(_) -> {error, nil}.

memory_backend({memory_backend, _} = Handle) -> {ok, Handle};
memory_backend(_) -> {error, nil}.

%% A native handle, when it is the Postgres backend's.
postgres_turn({postgres_turn, _, _, _, _} = Handle) -> {ok, Handle};
postgres_turn(_) -> {error, nil}.

postgres_backend({postgres_backend, _} = Handle) -> {ok, Handle};
postgres_backend(_) -> {error, nil}.

%% A cell holding any value, private to the process that makes it, without
%% a process of its own: an ETS table of one row, dropped with term_drop.
term_cell(Value) ->
    Table = ets:new(canton_term_cell, [set, private]),
    ets:insert(Table, {value, Value}),
    Table.

term_get(Table) ->
    [{value, Value}] = ets:lookup(Table, value),
    Value.

term_set(Table, Value) -> ets:insert(Table, {value, Value}), nil.

term_drop(Table) -> ets:delete(Table), nil.

%% Call Then, with no arguments, once Milliseconds have passed, from a
%% process of the runtime's timer service.
apply_after(Milliseconds, Then) ->
    {ok, _} = timer:apply_after(Milliseconds, erlang, apply, [Then, []]),
    nil.
