-module(folio_migration_ffi).
-export([arguments/0, write/2, fail/1]).

arguments() -> [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].

%% Cigogne orders its files by the stamp and knows each by stamp and name.
write(Name, Text) ->
    Suffix = [$-, unicode:characters_to_list(Name), ".sql"],
    Folder = "priv/migrations/",
    Written = filelib:wildcard(lists:flatten([Folder, lists:duplicate(14, $?), Suffix])),
    case {filelib:is_regular("gleam.toml"), Written} of
        {false, _} ->
            {error, <<"There is no gleam.toml here: run this in the application's folder">>};
        {true, [Path | _]} ->
            {error, unicode:characters_to_binary([Path, " already holds this step"])};
        {true, []} ->
            {{Y, Mo, D}, {H, Mi, S}} = calendar:universal_time(),
            Stamp = io_lib:format("~4..0B~2..0B~2..0B~2..0B~2..0B~2..0B", [Y, Mo, D, H, Mi, S]),
            create(unicode:characters_to_binary([Folder, Stamp, Suffix]), Text)
    end.

create(Path, Text) ->
    maybe
        ok ?= filelib:ensure_dir(Path),
        ok ?= file:write_file(Path, Text),
        {ok, Path}
    else
        {error, Reason} ->
            {error, unicode:characters_to_binary([Path, ": ", file:format_error(Reason)])}
    end.

fail(Reason) ->
    io:put_chars(standard_error, [Reason, $\n]),
    halt(1).
