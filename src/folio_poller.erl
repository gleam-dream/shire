%% One supervised worker has a loop for each queue it reads, and each delivers
%% one bounded page at a time, whatever the others wait for. A page runs in its
%% own process, in lanes it joins before it answers, so the worker stays free
%% to stop: it halts new polls and new items, waits for its pages within one
%% shutdown budget, and kills what is left, which stays pending.
%% There is no in-process mailbox of business commands. PostgreSQL holds
%% the backlog.
-module(folio_poller).
-behaviour(gen_server).
-export([start/4, stop/1, safe_delivery/1, protect/1, join/2, call_within/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

%% How long a stopping worker waits for its pages. Below the ten-second
%% shutdown timeout of runtime.supervised.
-define(DRAIN_MS, 8000).
%% A flag shared with the page and its lanes.
-define(HALT, 1).

%% Lost is run when a page's process died without an answer. Loops are kept
%% by number. Those of the worker's own context are woken when a message is gone
%% that another one follows. A loop that has a page then has looked already, so it
%% looks again after it.
-record(loop, {tick, poll, timer, page, own, woken=false}).
-record(state, {loops, flags, lost}).

start(Initial, Lost, Own, Others) ->
    Ticks = [{Tick, true} || Tick <- Own] ++ [{Tick, false} || Tick <- Others],
    case gen_server:start_link(?MODULE, {Initial,Lost,Ticks}, []) of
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

protect(Fun) ->
    try Fun() of Result -> {ok,Result}
    catch _:_ -> {error,nil}
    end.

%% Run each lane in its own linked, monitored process and wait for every
%% one of them, in order, before returning: no lane outlives its page. Each
%% reply carries a fresh reference, so nothing else can be read as it. A
%% lane that exits without answering answers Died.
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

%% Run one receiver call in its own linked, monitored process and wait at
%% most Ms for it: {ok, Result}, or {error, nil} once the deadline passes.
%% An expired call is killed before this returns, and its reply, had it
%% been sent in the meantime, is discarded: a late success acknowledges
%% nothing. Killing it does not undo what it already did elsewhere.
call_within(Work, Ms) ->
    Self = self(),
    Tag = make_ref(),
    {Pid, Ref} = spawn_opt(fun() ->
                               Result = try Work()
                                        catch _:_ -> {error,callback_failed}
                                        end,
                               Self ! {Tag, Result}
                           end, [link, monitor]),
    receive
        {Tag, Result} ->
            erlang:demonitor(Ref, [flush]),
            {ok, Result};
        {'DOWN', Ref, process, Pid, _} ->
            receive {Tag, Result} -> {ok, Result}
            after 0 -> {ok, {error,callback_failed}}
            end
    after Ms ->
        unlink(Pid),
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, _} -> ok end,
        receive {Tag, _} -> ok after 0 -> ok end,
        {error, nil}
    end.

%% The next turn is a tagged timer message, so unrelated messages neither
%% cancel the wait nor force an early database poll.
init({Initial,Lost,Ticks}) ->
    process_flag(trap_exit,true),
    Numbered = lists:zip(lists:seq(1, length(Ticks)), Ticks),
    Loops = maps:from_list(
              [{N, schedule(N, #loop{tick=Tick, poll=Initial, own=Own}, 0)}
               || {N, {Tick, Own}} <- Numbered]),
    {ok,#state{loops=Loops, flags=atomics:new(1, []), lost=Lost}}.

schedule(N,Loop,Delay) ->
    Ref = make_ref(),
    erlang:send_after(Delay,self(),{folio_tick,N,Ref}),
    Loop#loop{timer=Ref, page=undefined, woken=false}.

start_page(Loop=#loop{tick=Tick, poll=Poll}, Flags) ->
    Self = self(),
    Tag = make_ref(),
    Halted = fun() -> atomics:get(Flags, ?HALT) =:= 1 end,
    Woken = fun() -> Self ! folio_wake, nil end,
    {Pid, Ref} = spawn_opt(fun() -> Self ! {folio_page, Tag, Tick(Poll, Halted, Woken)} end,
                           [link, monitor]),
    Loop#loop{timer=undefined, page={Pid, Ref, Tag}}.

handle_info({folio_tick,N,Ref},State=#state{loops=Loops,flags=Flags}) ->
    case Loops of
        #{N := Loop=#loop{timer=Ref}} ->
            {noreply,State#state{loops=Loops#{N := start_page(Loop, Flags)}}};
        _ -> {noreply,State}
    end;
handle_info({folio_page,Tag,{Next,Delay}},State=#state{loops=Loops}) ->
    case [Found || Found={_,#loop{page={_,_,T}}} <- maps:to_list(Loops), T =:= Tag] of
        [{N, Loop=#loop{page={_,Ref,_}}}] ->
            erlang:demonitor(Ref,[flush]),
            Wait = case Loop#loop.woken of true -> 0; false -> Delay end,
            After = schedule(N, Loop#loop{poll=Next}, Wait),
            {noreply,State#state{loops=Loops#{N := After}}};
        [] -> {noreply,State}
    end;
handle_info(folio_wake,State=#state{loops=Loops}) ->
    Wake = fun(N, Loop=#loop{own=true, page=undefined}) -> schedule(N, Loop, 0);
              (_, Loop=#loop{own=true}) -> Loop#loop{woken=true};
              (_, Loop) -> Loop
           end,
    {noreply,State#state{loops=maps:map(Wake, Loops)}};
%% The page died without answering, for instance because a lane was
%% killed: its unfinished items stay pending. Report and try again later.
handle_info({'DOWN',Ref,process,_,_},State=#state{loops=Loops,lost=Lost}) ->
    case [Found || Found={_,#loop{page={_,R,_}}} <- maps:to_list(Loops), R =:= Ref] of
        [{N, Loop}] ->
            Lost(),
            {noreply,State#state{loops=Loops#{N := schedule(N, Loop, 1000)}}};
        [] -> {noreply,State}
    end;
handle_info(_,State) -> {noreply,State}.
handle_call(_,_,State) -> {reply,unsupported,State}.
handle_cast(_,State) -> {noreply,State}.

%% The state holds fetched tickets, command bodies included: keep it out of
%% crash reports.
format_status(Status) ->
    maps:map(fun(state, _) -> redacted; (_, Value) -> Value end, Status).

terminate(_,#state{flags=Flags,loops=Loops}) ->
    atomics:put(Flags, ?HALT, 1),
    Until = erlang:monotonic_time(millisecond) + ?DRAIN_MS,
    [begin
         Left = max(0, Until - erlang:monotonic_time(millisecond)),
         receive {'DOWN', Ref, process, Pid, _} -> ok
         after Left ->
             unlink(Pid),
             exit(Pid, kill),
             receive {'DOWN', Ref, process, Pid, _} -> ok end
         end
     end || #loop{page={Pid, Ref, _}} <- maps:values(Loops)],
    ok.
