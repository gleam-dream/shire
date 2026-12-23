-module(folio_migration_ffi).
-export([arguments/0, write/2, read/0, has_letter/1, fail/1]).

arguments() -> [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].

%% Cigogne orders its files by the stamp and knows each by stamp and name.
write(Name, Text) ->
    Suffix = [$-, unicode:characters_to_list(Name), ".sql"],
    Folder = "priv/migrations/",
    Written = filelib:wildcard(lists:flatten([Folder, lists:duplicate(14, $?), Suffix])),
    case {filelib:is_regular("gleam.toml"), Written} of
        {false, _} -> elsewhere();
        {true, [Path | _]} ->
            {error, unicode:characters_to_binary([Path, " already holds this step"])};
        {true, []} ->
            {{Y, Mo, D}, {H, Mi, S}} = calendar:gregorian_seconds_to_datetime(later(Folder)),
            Stamp = io_lib:format("~4..0B~2..0B~2..0B~2..0B~2..0B~2..0B", [Y, Mo, D, H, Mi, S]),
            create(unicode:characters_to_binary([Folder, Stamp, Suffix]), Text)
    end.

%% The present second, or the one after the latest stamp in the folder: files of one
%% second would be applied in the order of their names.
later(Folder) ->
    Now = calendar:datetime_to_gregorian_seconds(calendar:universal_time()),
    Names = filelib:wildcard(lists:duplicate(14, $?) ++ "-*.sql", Folder),
    lists:max([Now | [Second + 1 || Name <- Names, {ok, Second} <- [second(Name)]]]).

second(Name) ->
    maybe
        {ok, [Y, Mo, D, H, Mi, S], "-" ++ _} ?= io_lib:fread("~4d~2d~2d~2d~2d~2d", Name),
        true ?= calendar:valid_date(Y, Mo, D) andalso H < 24 andalso Mi < 60 andalso S < 60,
        {ok, calendar:datetime_to_gregorian_seconds({{Y, Mo, D}, {H, Mi, S}})}
    else
        _ -> none
    end.

create(Path, Text) ->
    maybe
        ok ?= filelib:ensure_dir(Path),
        ok ?= file:write_file(Path, Text),
        {ok, Path}
    else
        {error, Reason} -> unread(Path, Reason)
    end.

elsewhere() ->
    {error, <<"There is no gleam.toml here: run this in the application's folder">>}.

%% Cigogne reads every file of the folder and none of a folder in it.
read() ->
    Folder = "priv/migrations",
    maybe
        true ?= filelib:is_regular("gleam.toml"),
        {ok, Names} ?= file:list_dir(Folder),
        texts([{N, filename:join(Folder, N)} || N <- Names], [])
    else
        false -> elsewhere();
        {error, Reason} -> unread(Folder, Reason)
    end.

texts([], Read) -> {ok, Read};
texts([{Name, Path} | Rest], Read) ->
    case filelib:is_dir(Path) orelse file:read_file(Path) of
        true -> texts(Rest, Read);
        {ok, Text} ->
            case unicode:characters_to_binary(Text) of
                Text -> texts(Rest, [{unicode:characters_to_binary(Name), Text} | Read]);
                _ -> {error, unicode:characters_to_binary([Path, ": it is not UTF-8 text"])}
            end;
        {error, Reason} -> unread(Path, Reason)
    end.

unread(Path, Reason) ->
    {error, unicode:characters_to_binary([Path, ": ", file:format_error(Reason)])}.

has_letter(Text) -> re:run(Text, <<"\\p{L}">>, [unicode, {capture, none}]) =:= match.

fail(Reason) ->
    io:put_chars(standard_error, [Reason, $\n]),
    halt(1).
