%% Process-level helpers for the pilot CLI. No business data passes here.
-module(pilot_ffi).
-behaviour(gen_event).
-export([args/0, getenv/1, halt/1, await_stop/1, stop_supervisor/1, unique/0]).
-export([init/1, handle_event/2, handle_call/2, handle_info/2, terminate/2]).

args() -> [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].

getenv(Name) ->
    case os:getenv(binary_to_list(Name)) of
        false -> {error, nil};
        "" -> {error, nil};
        V -> {ok, unicode:characters_to_binary(V)}
    end.

halt(Code) -> erlang:halt(Code).

unique() -> integer_to_binary(erlang:system_time(microsecond)).

%% Block until SIGTERM (or the optional timeout in ms, <= 0 means forever).
%% Replaces the default handler, which would call init:stop/0 and kill the
%% unsupervised tree before in-flight turns drain.
await_stop(Ms) ->
    Self = self(),
    _ = gen_event:delete_handler(erl_signal_server, erl_signal_handler, []),
    ok = gen_event:add_handler(erl_signal_server, ?MODULE, Self),
    os:set_signal(sigterm, handle),
    Timeout = case Ms > 0 of true -> Ms; false -> infinity end,
    receive {pilot_signal, sigterm} -> <<"SIGTERM">>
    after Timeout -> <<"timeout">>
    end.

%% Children stop in reverse start order: the delivery worker finishes its
%% current turn (shutdown timeout 10s), then the pool closes.
stop_supervisor(Pid) ->
    try gen_server:stop(Pid, normal, 30000) of
        ok -> {ok, nil}
    catch
        exit:noproc -> {ok, nil};
        exit:_ -> {error, nil}
    end.

init(Pid) -> {ok, Pid}.
handle_event(sigterm, Pid) -> Pid ! {pilot_signal, sigterm}, {ok, Pid};
handle_event(_, Pid) -> {ok, Pid}.
handle_call(_, Pid) -> {ok, ok, Pid}.
handle_info(_, Pid) -> {ok, Pid}.
terminate(_, _) -> ok.
