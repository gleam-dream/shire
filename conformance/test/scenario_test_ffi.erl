-module(scenario_test_ffi).
-export([location/1, run/1, rescue/1]).

%% Where EUnit says a test is: its module, its name and its arity, as
%% gleeunit prints them for a failure.
location({{Module, Name, Arity}, _Run}) ->
    {atom_to_binary(Module), atom_to_binary(Name), Arity}.

%% Run a test as EUnit would: Ok, or the reason it failed.
run({_Location, Run}) -> rescue(Run).

rescue(Fun) ->
    try {ok, Fun()}
    catch Class:Reason ->
        {error, unicode:characters_to_binary(
            io_lib:format("~p: ~p", [Class, Reason]))}
    end.
