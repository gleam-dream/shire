%% One supervised worker delivers one bounded page at a time, in lanes it
%% joins before the next poll. There is no in-process mailbox of business
%% commands. PostgreSQL holds the backlog.
-module(folio_poller).
-behaviour(gen_server).
-export([start/2, stop/1, safe_delivery/1, safe_observe/2, protect/1, join/2]).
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

%% How long one observer call may take before it is abandoned.
-define(OBSERVE_MS, 1000).

%% A failing or hanging observer must never stop, restart or hold delivery.
%% Each call runs in its own monitored process. One that has not returned
%% within OBSERVE_MS is killed, and the caller waits for its exit, so an
%% abandoned call can do nothing more once the lane moves on.
safe_observe(Observe, Event) ->
    {Pid, Ref} = spawn_monitor(fun() ->
        try Observe(Event) catch _:_ -> nil end
    end),
    receive
        {'DOWN', Ref, process, Pid, _} -> nil
    after ?OBSERVE_MS ->
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, _} -> nil end
    end.

%% Run each lane in its own linked process and wait for every one of them,
%% in order, before returning: no lane outlives its page. A lane that exits
%% without answering answers Died.
join(Lanes, Died) ->
    Self = self(),
    Started = [begin
                   Tag = make_ref(),
                   {Pid, Ref} = spawn_opt(fun() -> Self ! {Tag, Lane()} end,
                                          [link, monitor]),
                   {Tag, Pid, Ref}
               end || Lane <- Lanes],
    [receive
         {Tag, Result} ->
             erlang:demonitor(Ref, [flush]),
             Result;
         {'DOWN', Ref, process, Pid, _} ->
             receive {Tag, Result} -> Result after 0 -> Died end
     end || {Tag, Pid, Ref} <- Started].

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
