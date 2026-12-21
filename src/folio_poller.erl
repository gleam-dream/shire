%% One supervised worker delivers one bounded page at a time. The page runs
%% in its own process, in lanes it joins before it answers, so the worker
%% stays free to stop: it halts new polls and new items, waits for the page
%% within the shutdown budget, and kills what is left, which stays pending.
%% There is no in-process mailbox of business commands. PostgreSQL holds
%% the backlog.
-module(folio_poller).
-behaviour(gen_server).
-export([start/3, stop/1, safe_delivery/1, protect/1, join/2, call_within/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

%% How long a stopping worker waits for its page. Below the ten-second
%% shutdown timeout of runtime.supervised.
-define(DRAIN_MS, 8000).
%% Events waiting for the observer before further events are dropped.
-define(TELEMETRY_QUEUE, 256).
%% Flags shared with the page and its lanes.
-define(HALT, 1).
-define(DROPPED, 2).

-record(state, {tick, poll, timer, page, flags, observe, sink}).

start(Initial, Observe, Tick) ->
    case gen_server:start_link(?MODULE, {Initial,Observe,Tick}, []) of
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

%% The observer runs in one process of its own, fed through its mailbox, so
%% neither a slow nor a hung observer holds a lane or a page. Once
%% TELEMETRY_QUEUE events wait, further events are dropped and counted; the
%% observer gets the count as {dropped, N} before its next event.
sink(Observe, Flags) ->
    receive
        {folio_event, Event} ->
            case atomics:exchange(Flags, ?DROPPED, 0) of
                0 -> ok;
                N -> observe(Observe, {dropped, N})
            end,
            observe(Observe, Event)
    end,
    sink(Observe, Flags).

observe(Observe, Event) ->
    try Observe(Event) catch _:_ -> nil end.

emitter(Sink, Flags) ->
    fun(Event) ->
        case erlang:process_info(Sink, message_queue_len) of
            {message_queue_len, N} when N < ?TELEMETRY_QUEUE ->
                Sink ! {folio_event, Event};
            _ ->
                atomics:add(Flags, ?DROPPED, 1)
        end,
        nil
    end.

%% The next turn is a tagged timer message, so unrelated messages neither
%% cancel the wait nor force an early database poll.
init({Initial,Observe,Tick}) ->
    process_flag(trap_exit,true),
    Flags = atomics:new(2, []),
    State = #state{tick=Tick, poll=Initial, flags=Flags, observe=Observe},
    {ok,schedule(start_sink(State),0)}.

start_sink(State=#state{observe=Observe, flags=Flags}) ->
    State#state{sink=spawn_link(fun() -> sink(Observe, Flags) end)}.

schedule(State,Delay) ->
    Ref = make_ref(),
    erlang:send_after(Delay,self(),{folio_tick,Ref}),
    State#state{timer=Ref}.

start_page(State=#state{tick=Tick, poll=Poll, flags=Flags, sink=Sink}) ->
    Self = self(),
    Tag = make_ref(),
    Emit = emitter(Sink, Flags),
    Halted = fun() -> atomics:get(Flags, ?HALT) =:= 1 end,
    {Pid, Ref} = spawn_opt(fun() -> Self ! {folio_page, Tag, Tick(Poll, Emit, Halted)} end,
                           [link, monitor]),
    State#state{page={Pid, Ref, Tag}}.

handle_info({folio_tick,Ref},State=#state{timer=Ref,page=undefined}) ->
    {noreply,start_page(State)};
handle_info({folio_page,Tag,{Next,Delay}},State=#state{page={_,Ref,Tag}}) ->
    erlang:demonitor(Ref,[flush]),
    {noreply,schedule(State#state{poll=Next,page=undefined},Delay)};
%% The page died without answering, for instance because a lane was
%% killed: its unfinished items stay pending. Report and try again later.
handle_info({'DOWN',Ref,process,_,_},State=#state{page={_,Ref,_},flags=Flags,sink=Sink}) ->
    (emitter(Sink, Flags))({unavailable,{internal,<<"delivery page">>}}),
    {noreply,schedule(State#state{page=undefined},1000)};
%% The observer's process was killed, or died with something it linked to:
%% replace it. Its queued events are gone; those emitted until now were
%% counted as dropped, and the new process reports them.
handle_info({'EXIT',Sink,_},State=#state{sink=Sink}) ->
    {noreply,start_sink(State)};
handle_info(_,State) -> {noreply,State}.
handle_call(_,_,State) -> {reply,unsupported,State}.
handle_cast(_,State) -> {noreply,State}.

%% The state holds fetched tickets, command bodies included: keep it out of
%% crash reports.
format_status(Status) ->
    maps:map(fun(state, _) -> redacted; (_, Value) -> Value end, Status).

terminate(_,#state{flags=Flags,page=Page,sink=Sink}) ->
    atomics:put(Flags, ?HALT, 1),
    case Page of
        undefined -> ok;
        {Pid, Ref, _} ->
            receive {'DOWN', Ref, process, Pid, _} -> ok
            after ?DRAIN_MS ->
                unlink(Pid),
                exit(Pid, kill),
                receive {'DOWN', Ref, process, Pid, _} -> ok end
            end
    end,
    unlink(Sink),
    exit(Sink, kill),
    ok.
