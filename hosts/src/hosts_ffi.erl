%% What the two programs need of the system: the environment, lines in and out,
%% and other programs.
-module(hosts_ffi).
-export([env/1, read_line/0, halt/1, millis/0, host_clock/0, set/2, get/2, timed/1,
         start/2, tell/2, receive_line/2, run/2, log_nothing/0]).

env(Name) ->
    list_to_binary(os:getenv(binary_to_list(Name), "")).

%% The next line of the standard input, or an error at its end.
read_line() ->
    case io:get_line("") of
        Line when is_list(Line); is_binary(Line) ->
            {ok, string:trim(unicode:characters_to_binary(Line))};
        _ -> {error, nil}
    end.

log_nothing() -> logger:set_primary_config(level, none), nil.

halt(Code) -> erlang:halt(Code).

millis() -> erlang:monotonic_time(millisecond).

host_clock() -> os:system_time(millisecond).

%% What Work gave, how many milliseconds it took, and the most by which a
%% process beside it that only slept was woken too late.
timed(Work) ->
    Beside = spawn_link(fun() -> sleeping(0) end),
    From = millis(),
    Result = Work(),
    Took = millis() - From,
    Beside ! {over, self()},
    receive {late, Beside, Late} -> {Result, Took, Late} end.

sleeping(Most) ->
    From = millis(),
    Late = fun() -> max(Most, millis() - From - 10) end,
    receive {over, To} -> To ! {late, self(), Late()}
    after 10 -> sleeping(Late())
    end.

set(Key, Value) -> persistent_term:put({hosts, Key}, Value), nil.
get(Key, Default) -> persistent_term:get({hosts, Key}, Default).

%% A program whose standard input and output are ours. When we end, its input
%% ends.
start(Program, Arguments) ->
    open_port({spawn_executable, binary_to_list(Program)},
              [{args, Arguments}, {line, 65536}, binary, exit_status, use_stdio]).

tell(Port, Line) ->
    try port_command(Port, [Line, $\n]) of true -> nil
    catch error:badarg -> nil
    end.

%% The next line of that program: `line`, `exited` or `silent`.
receive_line(Port, Timeout) ->
    receive
        {Port, {data, {_, Line}}} -> {line, Line};
        {Port, {exit_status, Status}} -> {exited, Status}
    after Timeout -> silent
    end.

%% Run a program to its end: its status and what it printed.
run(Program, Arguments) ->
    Port = open_port({spawn_executable, binary_to_list(Program)},
                     [{args, Arguments}, binary, exit_status, use_stdio, stderr_to_stdout]),
    collect(Port, []).

collect(Port, Said) ->
    receive
        {Port, {data, Data}} -> collect(Port, [Said, Data]);
        {Port, {exit_status, Status}} -> {Status, iolist_to_binary(Said)}
    end.
