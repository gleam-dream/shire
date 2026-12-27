%% The tables of one file of results: the median of the rounds, and their range.
-module(bench_report).
-export([main/1]).

main(File) ->
    {ok, Runs} = file:consult(File),
    [table(W, F, [R || R <- Runs, element(3, R) == W, flush(R) == F])
     || W <- [guarantee, rule, transfer], F <- lists:usort([flush(R) || R <- Runs])],
    ok.

flush(Run) -> maps:get(flush, element(6, Run)).

table(_, _, []) -> ok;
table(Name, Flush, Runs) ->
    Systems = [S || S <- [sql, shire, shire_keyed, commanded, commanded_tuned, sql_unlocked],
                    lists:keymember(S, 2, Runs)],
    Commits = lists:sort([maps:get(commit, element(6, R)) || R <- Runs]),
    io:format("~n## ~s, flush waits ~b us, a commit takes ~b us~n~n"
        "| System | Data | Commands/s, 32 callers | Carried through/s | Left at the end | p50 ms, one caller | p50 / p99 ms at the fixed rate | WAL bytes | Attempts | DB / client CPU us |~n"
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |~n",
        [Name, Flush, middle(Commits)]),
    [row(S, [R || R <- Runs, element(2, R) == S]) || S <- Systems].

row(System, Runs) ->
    Of = fun(Phase, Key) ->
        lists:sort([maps:get(Key, proplists:get_value(Phase, element(7, R), #{}), 0) || R <- Runs])
    end,
    Verdicts = lists:usort([element(5, R) || R <- Runs]),
    io:format("| ~s | ~s | ~s | ~s | ~b | ~s | ~s / ~s | ~b | ~.2f | ~b / ~b |~n",
        [System, lists:join(", ", [atom_to_list(V) || V <- Verdicts]),
         range(Of(many, per_second)), range(Of(many, done_per_second)), middle(Of(many, left)),
         ms(Of(one, p50)), ms(Of(fixed, p50)), ms(Of(fixed, p99)), middle(Of(many, wal)),
         float(middle(Of(many, attempts))), middle(Of(many, db_cpu)), middle(Of(many, client_cpu))]).

range(Sorted) ->
    io_lib:format("~b (~b to ~b)", [middle(Sorted), hd(Sorted), lists:last(Sorted)]).

middle(Sorted) -> lists:nth((length(Sorted) + 1) div 2, Sorted).

ms(Sorted) -> io_lib:format("~.1f", [middle(Sorted) / 1000]).
