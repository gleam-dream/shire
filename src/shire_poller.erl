%% One supervised worker has a loop for each queue it reads, and each has at
%% most one page at a time, whatever the others wait for. A page
%% (`shire/internal/page`) runs in its own process, which may be never done while
%% there is work, and each of its deliveries in another. So the worker stays free
%% to stop: it halts new polls and new items, waits for its pages within one
%% shutdown budget, and has what is left killed, which stays pending.
%% There is no in-process mailbox of business commands. PostgreSQL holds
%% the backlog.
-module(shire_poller).
-behaviour(gen_server).
-export([start/2, stop/1, safe_delivery/1, protect/1, call_within/2]).
-export([begin_task/2, end_task/1, event/1, each/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

%% How long a stopping worker waits for its pages. Below the ten-second
%% shutdown timeout of runtime.supervised.
-define(DRAIN_MS, 8000).
%% Words that a small delivery needs. Else its process grows step by step.
-define(HEAP, 50000).
%% A flag shared with the pages.
-define(HALT, 1).

%% Lost is run when a page's process died without an answer. Loops are kept
%% by number. Those of the worker's own context are woken when a message is gone
%% that another one follows. A page is told, and the loop looks again after it
%% too, because the page may have ended meanwhile.
-record(loop, {tick, poll, timer, page, own, woken=false}).
-record(state, {loops, flags, lost}).

%% Work gives what a page's death runs and the loops of the two kinds.
start(Initial, Work) ->
    case gen_server:start_link(?MODULE, {Initial,Work}, []) of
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

%% The processes of a page (`shire/internal/page`). Each runs application code or
%% waits for the database, and the page only waits for them. So the page hears at
%% once that one ended, in whatever way, and that its worker ends or gives it up.
%%
%% A process is linked to its page and answers with one message. The page traps
%% exits, and keeps the process and the timer of its limit in its dictionary.
begin_task(Work, Limit) ->
    process_flag(trap_exit, true),
    Page = self(),
    Pid = spawn_opt(fun() ->
                        put(shire_page, Page),
                        Page ! {shire_done, self(), Work()}
                    end, [link, {min_heap_size, ?HEAP}]),
    Timer = case Limit of
        none -> none;
        {some, Ms} -> erlang:send_after(Ms, Page, {shire_late, Pid})
    end,
    put({shire_task, Pid}, Timer),
    Pid.

%% What a page hears first: that a process ended, or that it is woken.
event(Within) ->
    receive
        {shire_done, Pid, Outcome} ->
            forget(Pid),
            {ended, Pid, {returned, Outcome}};
        {shire_late, Pid} ->
            receive {shire_done, Pid, Outcome} ->
                forget(Pid),
                {ended, Pid, {returned, Outcome}}
            after 0 ->
                end_task(Pid),
                {ended, Pid, too_late}
            end;
        {'EXIT', Pid, Reason} ->
            case get({shire_task, Pid}) of
                undefined -> give_up(Reason);
                _ -> forget(Pid), {ended, Pid, died_first}
            end;
        shire_wake -> woken
    after case Within of none -> infinity; {some, Ms} -> Ms end -> quiet
    end.

%% Returns once it is gone, and its connection and its place are on their way
%% back.
end_task(Pid) ->
    stop_task(Pid, get({shire_task, Pid})),
    receive {'EXIT', Pid, _} -> ok end,
    forget(Pid),
    receive {shire_done, Pid, _} -> nil after 0 -> nil end.

forget(Pid) ->
    unlink(Pid),
    receive {'EXIT', Pid, _} -> ok after 0 -> ok end,
    case erase({shire_task, Pid}) of
        none -> ok;
        Timer ->
            _ = erlang:cancel_timer(Timer),
            receive {shire_late, Pid} -> ok after 0 -> ok end
    end.

%% The worker has ended or gives the page up.
give_up(Reason) ->
    Tasks = [{Pid, Timer} || {{shire_task, Pid}, Timer} <- get()],
    [stop_task(Pid, Timer) || {Pid, Timer} <- Tasks],
    [receive {'EXIT', Pid, _} -> ok end || {Pid, _} <- Tasks],
    exit(Reason).

%% A delivery's code can trap exits, so it is killed. What has no limit is
%% Shire's own, and may have processes to end.
stop_task(Pid, none) -> exit(Pid, shutdown);
stop_task(Pid, _Timer) -> exit(Pid, kill).

%% The answer of Name for each item, in a process of a page. One process does all
%% of them. If it fails or takes longer than Ms, each has one of its own, so what
%% fails is known, and they are all done after as long again.
each([], _, _) -> [];
each(Items, Name, Ms) ->
    process_flag(trap_exit, true),
    case together([fun() -> [Name(Item) || Item <- Items] end], Ms) of
        [{returned, Names}] -> [{returned, One} || One <- Names];
        _ -> together([fun() -> Name(Item) end || Item <- Items], Ms)
    end.

together(Works, Ms) ->
    Self = self(),
    Until = shire_ffi:clock() + Ms,
    Pids = [spawn_link(fun() -> Self ! {shire_named, self(), Work()} end) || Work <- Works],
    [named(Pid, Pids, Until) || Pid <- Pids].

named(Pid, Pids, Until) ->
    Page = get(shire_page),
    receive
        {shire_named, Pid, Name} -> {returned, Name};
        {'EXIT', Pid, _} -> died_first;
        {'EXIT', Page, Reason} ->
            [begin exit(One, kill), receive {'EXIT', One, _} -> ok end end
             || One <- Pids, is_process_alive(One)],
            exit(Reason)
    after shire_ffi:left(Until) ->
        exit(Pid, kill),
        too_late
    end.

%% Run one receiver call in its own linked, monitored process and wait at
%% most Ms for it: {ok, Result}, or {error, nil} once the deadline passes.
%% An expired call is killed before this returns, and its reply, had it
%% been sent in the meantime, is discarded: a late success acknowledges
%% nothing. Killing it does not undo what it already did elsewhere.
call_within(Work, Ms) ->
    Self = self(),
    Tag = make_ref(),
    {Pid, Ref} = spawn_opt(fun() ->
                               Receiver = self(),
                               spawn(fun() -> ends_with(Self, Receiver) end),
                               Result = try Work()
                                        catch _:_ -> {error,callback_failed}
                                        end,
                               Self ! {Tag, Result}
                           end, [link, monitor]),
    receive
        {Tag, Result} ->
            erlang:demonitor(Ref, [flush]),
            unlink(Pid),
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

%% The link ends a receiver with its caller unless its code traps exits. This
%% ends it then too. The receiver starts it before any code of the application,
%% so there is no moment without it.
ends_with(Caller, Receiver) ->
    Call = monitor(process, Caller),
    Ref = monitor(process, Receiver),
    receive
        {'DOWN', Call, _, _, _} -> exit(Receiver, kill);
        {'DOWN', Ref, _, _, _} -> ok
    end.

%% The next turn is a tagged timer message, so unrelated messages neither
%% cancel the wait nor force an early database poll.
init({Initial,Work}) ->
    process_flag(trap_exit,true),
    {Lost, Ours, Others} = (shared(Work))(),
    Ticks = [{Tick, true} || Tick <- Ours] ++ [{Tick, false} || Tick <- Others],
    Numbered = lists:zip(lists:seq(1, length(Ticks)), Ticks),
    Loops = maps:from_list(
              [{N, schedule(N, #loop{tick=Tick, poll=Initial, own=Own}, 0)}
               || {N, {Tick, Own}} <- Numbered]),
    {ok,#state{loops=Loops, flags=atomics:new(1, []), lost=Lost}, hibernate}.

%% Term, where every process reads it in place. The work holds the store, with
%% all that the application's functions hold, and a process that is started with
%% a function gets a copy of what is in it, without its sharing: a worker starts
%% one for each look and several for each delivery. A term from here is not
%% copied. It is erased when the worker is gone, in whatever way.
%%
%% The loops are made from it afterwards. Each holds the store, so if they were
%% put here themselves, the store would be here once for each of them.
shared(Term) ->
    Worker = self(),
    Key = {?MODULE, Worker},
    spawn(fun() ->
              Ref = monitor(process, Worker),
              receive {'DOWN', Ref, process, _, _} -> persistent_term:erase(Key) end
          end),
    persistent_term:put(Key, Term),
    persistent_term:get(Key).

schedule(N,Loop,Delay) ->
    Ref = make_ref(),
    erlang:send_after(Delay,self(),{shire_tick,N,Ref}),
    Loop#loop{timer=Ref, page=undefined, woken=false}.

start_page(Loop=#loop{tick=Tick, poll=Poll}, Flags) ->
    Self = self(),
    Tag = make_ref(),
    Halted = fun() -> atomics:get(Flags, ?HALT) =:= 1 end,
    Woken = fun() -> Self ! shire_wake, nil end,
    {Pid, Ref} = spawn_opt(fun() -> Self ! {shire_page, Tag, Tick(Poll, Halted, Woken)} end,
                           [link, monitor]),
    Loop#loop{timer=undefined, page={Pid, Ref, Tag}}.

handle_info({shire_tick,N,Ref},State=#state{loops=Loops,flags=Flags}) ->
    case Loops of
        #{N := Loop=#loop{timer=Ref}} ->
            {noreply,State#state{loops=Loops#{N := start_page(Loop, Flags)}}};
        _ -> {noreply,State}
    end;
handle_info({shire_page,Tag,{Next,Delay}},State=#state{loops=Loops}) ->
    case [Found || Found={_,#loop{page={_,_,T}}} <- maps:to_list(Loops), T =:= Tag] of
        [{N, Loop=#loop{page={_,Ref,_}}}] ->
            erlang:demonitor(Ref,[flush]),
            Wait = case Loop#loop.woken of true -> 0; false -> Delay end,
            After = schedule(N, Loop#loop{poll=Next}, Wait),
            {noreply,State#state{loops=Loops#{N := After}}};
        [] -> {noreply,State}
    end;
handle_info(shire_wake,State=#state{loops=Loops}) ->
    Wake = fun(N, Loop=#loop{own=true, page=undefined}) -> schedule(N, Loop, 0);
              (_, Loop=#loop{own=true, page={Pid,_,_}}) ->
                  Pid ! shire_wake,
                  Loop#loop{woken=true};
              (_, Loop) -> Loop
           end,
    {noreply,State#state{loops=maps:map(Wake, Loops)}};
%% The page died without answering, which no delivery can bring about: its
%% unfinished items stay pending. Report and try again later.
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
    %% A page that waits for a look at the queue ends it now.
    [Pid ! shire_wake || #loop{page={Pid, _, _}} <- maps:values(Loops)],
    Until = erlang:monotonic_time(millisecond) + ?DRAIN_MS,
    [begin
         Left = max(0, Until - erlang:monotonic_time(millisecond)),
         receive {'DOWN', Ref, process, Pid, _} -> ok
         after Left ->
             %% It ends its processes, and then itself.
             exit(Pid, shutdown),
             receive {'DOWN', Ref, process, Pid, _} -> ok end
         end
     end || #loop{page={Pid, Ref, _}} <- maps:values(Loops)],
    ok.
