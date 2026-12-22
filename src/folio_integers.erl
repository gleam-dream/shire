%% The driver's integer types, refusing a number that does not fit.
%%
%% `pg_types` 0.6 writes an integer into 64, 32 or 16 bits and drops the rest,
%% so a larger one is stored as another number. It takes further modules from
%% its setting `modules`, after its own, whenever a pool connects. With this
%% module there the driver answers `UnexpectedArgumentType` before it sends the
%% statement. The setting is the node's: it holds for every pool that starts
%% after Folio, and `runtime.open` refuses a pool without it.
-module(folio_integers).
-behaviour(pg_types).
-export([install/0, init/1, encode/2, decode/2, type_spec/0]).
-include_lib("pg_types/include/pg_types.hrl").

%% The last module that takes a type keeps it.
install() ->
    Others = lists:delete(?MODULE, application:get_env(pg_types, modules, [])),
    application:set_env(pg_types, modules, Others ++ [?MODULE]).

init(_) -> {[<<"int8send">>, <<"int4send">>, <<"int2send">>], []}.

%% The driver reports a call that no clause takes as a wrong argument.
encode(N, #type_info{typsend = <<"int8send">>})
  when is_integer(N), N >= -16#8000000000000000, N =< 16#7FFFFFFFFFFFFFFF ->
    <<8:32, N:64>>;
encode(N, #type_info{typsend = <<"int4send">>})
  when is_integer(N), N >= -16#80000000, N =< 16#7FFFFFFF ->
    <<4:32, N:32>>;
encode(N, #type_info{typsend = <<"int2send">>})
  when is_integer(N), N >= -16#8000, N =< 16#7FFF ->
    <<2:32, N:16>>.

decode(<<N:64/signed>>, _) -> N;
decode(<<N:32/signed>>, _) -> N;
decode(<<N:16/signed>>, _) -> N.

type_spec() -> "integer()".
