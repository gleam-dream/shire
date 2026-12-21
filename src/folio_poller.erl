%% One supervised worker does one bounded delivery at a time. There is no
%% in-process mailbox of business commands. PostgreSQL holds the backlog.
-module(folio_poller).
-behaviour(gen_server).
-export([start/1, stop/1, safe_delivery/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start(Tick) ->
    case gen_server:start_link(?MODULE, Tick, []) of
        {ok,Pid} -> {ok,{started,Pid,nil}};
        _ -> {error,{init_failed,<<"cannot start delivery worker">>}}
    end.

stop(Pid) ->
    try gen_server:stop(Pid, normal, 15000) of
        ok -> {ok,nil}
    catch
        exit:noproc -> {ok,nil};
        exit:_ -> {error,busy}
    end.

%% Only around a single automatic delivery, after the driver's rollback.
%% The worker never exports exception terms or command bodies to logs.
safe_delivery(Fun) ->
    try Fun()
    catch error:_ -> {error,callback_failed}
    end.

init(Tick) ->
    process_flag(trap_exit,true),
    {ok,{Tick,none},0}.

handle_info(timeout,{Tick,Cursor}) ->
    {Next,Delay} = Tick(Cursor),
    {noreply,{Tick,Next},Delay};
handle_info(_,State) -> {noreply,State,0}.
handle_call(_,_,State) -> {reply,unsupported,State,0}.
handle_cast(_,State) -> {noreply,State,0}.
terminate(_,_) -> ok.
