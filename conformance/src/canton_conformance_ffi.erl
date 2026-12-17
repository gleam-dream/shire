-module(canton_conformance_ffi).
-export([function_of/1, eunit_test/3, encode_term/1, decode_term/1]).

%% The module and the name of a named function, as {Module, Name}; an
%% anonymous one has no name of its own (its generated name begins "-").
function_of(Fun) ->
    {Module, Name, _Arity} = erlang:fun_info_mfa(Fun),
    case atom_to_list(Name) of
        [$- | _] -> {error, nil};
        _ -> {ok, {atom_to_binary(Module), atom_to_binary(Name)}}
    end.

%% A test as EUnit runs it, located at {Module, Name, 1}: EUnit reports a
%% test by where it is, and gleeunit prints that for a failure.
eunit_test(Module, Name, Run) ->
    {{binary_to_atom(binary:replace(Module, <<"/">>, <<"@">>, [global])),
      binary_to_atom(Name), 1},
     Run}.

%% Any value as a text and back.
encode_term(Value) -> base64:encode(term_to_binary(Value)).
decode_term(Text) ->
    try {ok, binary_to_term(base64:decode(Text))}
    catch _:_ -> {error, nil}
    end.
