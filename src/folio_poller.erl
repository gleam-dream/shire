%% One supervised worker does one bounded delivery at a time. There is no
%% in-process mailbox of business commands. PostgreSQL holds the backlog.
-module(folio_poller).
-behaviour(gen_server).
-export([start/2, stop/1, safe_delivery/1, safe_observe/2, protect/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start(Initial, Tick) ->
    case gen_server:start_link(?MODULE, {Initial,Tick}, []) of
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
    catch _:_ -> {error,callback_failed}
    end.

%% A failing observer must never stop or restart delivery.
safe_observe(Observe, Event) ->
    try Observe(Event) of _ -> nil
    catch _:_ -> nil
    end.

protect(Fun) ->
    try Fun() of Result -> {ok,Result}
    catch _:_ -> {error,nil}
    end.



%% The next turn is a tagged timer message, so unrelated messages neither
%% cancel the wait nor force an early database poll.
init({Initial,Tick}) ->
    process_flag(trap_exit,true),
    {ok,schedule({Tick,Initial,undefined},0)}.

schedule({Tick,Poll,_},Delay) ->
    Ref = make_ref(),
    erlang:send_after(Delay,self(),{folio_tick,Ref}),
    {Tick,Poll,Ref}.

handle_info({folio_tick,Ref},{Tick,Poll,Ref}) ->
    {Next,Delay} = try Tick(Poll)
                   catch _:_ -> {Poll,1000}
                   end,
    {noreply,schedule({Tick,Next,Ref},Delay)};
handle_info(_,State) -> {noreply,State}.
handle_call(_,_,State) -> {reply,unsupported,State}.
handle_cast(_,State) -> {noreply,State}.
terminate(_,_) -> ok.
