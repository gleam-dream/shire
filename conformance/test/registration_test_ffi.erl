-module(registration_test_ffi).
-export([modules/0, exports/1]).

%% The modules of this package, as Gleam names them, read off its sources
%% (gleam test runs in the package's folder): a module whose source is
%% gone is not one, whatever an earlier build left behind.
modules() ->
    [list_to_binary(filename:rootname(Path))
     || Path <- filelib:wildcard("**/*.gleam", "src")].

%% The functions Module exports, but module_info, in order.
exports(Module) ->
    M = binary_to_atom(binary:replace(Module, <<"/">>, <<"@">>, [global])),
    lists:sort([{atom_to_binary(F), A}
                || {F, A} <- M:module_info(exports), F =/= module_info]).
