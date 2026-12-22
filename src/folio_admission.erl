%% Admission runs before checkout. PostgreSQL remains the authority across
%% VMs. No command payload or pool connection is sent to the queue manager.
-module(folio_admission).
-behaviour(gen_server).
-export([start_link/0, with_key/3, with_slot/3, init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).

-record(lane, {limit, clean = 0, running = 0, queue = []}).

%% A key lane wraps a Result; a schema lane wraps one transaction attempt,
%% {done, Result}, contended, whose contention narrows the lane, or lost, a
%% connection failure before COMMIT, or broken, a constraint that the decision
%% named. The last two leave the lane as it is.
%% Until is when the caller's limit ends, in monotonic milliseconds.
with_key(Key, Until, Work) -> enter({key,Key}, Until, Work, {error,busy}).
with_slot(Scope, Until, Work) -> enter({schema,Scope}, Until, Work, {done,{error,busy}}).

enter(Key, Until, Work, Busy) ->
    Token = make_ref(),
    case acquire(Key,Token,folio_ffi:left(Until)) of
        {ok,Server} ->
            try Work() of
                Result ->
                    Feedback = case Result of
                        {contended,_} -> conflict;
                        {done,{ok,_}} -> success;
                        {ok,_} -> success;
                        _ -> neutral
                    end,
                    gen_server:cast(Server,{remove,Key,Token,Feedback}),
                    Result
            catch Class:Reason:Stack ->
                gen_server:cast(Server,{remove,Key,Token,neutral}),
                erlang:raise(Class,Reason,Stack)
            end;
        busy -> Busy
    end.

%% The manager lives under the folio application's supervisor. Code that
%% did not start the application starts it here, once. While the supervisor
%% is restarting a crashed manager, admission is a transient busy fault.
manager() ->
    case whereis(?MODULE) of
        undefined ->
            _ = application:ensure_all_started(folio),
            whereis(?MODULE);
        P -> P
    end.

acquire(_,_,0) -> busy;
acquire(Key,Token,Ms) ->
    case manager() of
        undefined -> busy;
        Server ->
            try gen_server:call(Server,{take,Key,Token},Ms) of
                granted -> {ok,Server};
                busy -> busy
            catch exit:_ -> gen_server:cast(Server,{remove,Key,Token,neutral}), busy end
    end.

init([]) -> {ok,{#{},#{}}}.

initial({key,_}) -> #lane{limit=1};
initial({schema,_}) -> #lane{limit=8}.

handle_call({take,K,T},From={Pid,_},State={Keys,Refs}) ->
    Lane = maps:get(K,Keys,initial(K)),
    Queue = Lane#lane.queue,
    case length(Queue) >= 256 of
        true -> {reply,busy,State};
        false ->
            M = monitor(process,Pid),
            Next = grant(Lane#lane{queue=Queue ++ [{T,From,M}]}),
            {noreply,{Keys#{K => Next},Refs#{M => {K,T}}}}
    end.

handle_cast({remove,K,T,Feedback},State) -> {noreply,remove(K,T,Feedback,State)}.
handle_info({'DOWN',M,process,_,_},State={_,Refs}) ->
    case maps:find(M,Refs) of
        {ok,{K,T}} -> {noreply,remove(K,T,neutral,State)};
        error -> {noreply,State}
    end;
handle_info(_,State) -> {noreply,State}.

%% During a burst, halve admission after an SSI abort and probe one extra
%% slot after twelve successes. Never interrupt a holder when reducing it.
adjust({key,_},_,Lane) -> Lane;
adjust(_,conflict,L=#lane{limit=N}) -> L#lane{limit=max(1,N div 2),clean=0};
adjust(_,success,L=#lane{clean=11,limit=N}) -> L#lane{limit=min(16,N+1),clean=0};
adjust(_,success,L=#lane{clean=C}) -> L#lane{clean=C+1};
adjust(_,neutral,L) -> L.

grant(L=#lane{limit=Limit,running=N,queue=Q}) ->
    Count = max(0,min(Limit,length(Q))-N),
    lists:foreach(fun({_,From,_}) -> gen_server:reply(From,granted) end,
                  lists:sublist(Q,N+1,Count)),
    L#lane{running=N+Count}.

remove(K,T,Feedback,State={Keys,Refs}) ->
    Lane = maps:get(K,Keys,initial(K)),
    #lane{queue=Queue,running=N} = Lane,
    case lists:keytake(T,1,Queue) of
        false -> State;
        {value,{_,_,M},Rest} ->
            demonitor(M,[flush]),
            New = case lists:keymember(T,1,lists:sublist(Queue,N)) of
                true -> adjust(K,Feedback,Lane#lane{running=N-1});
                false -> Lane
            end,
            Updated = case Rest of
                [] -> maps:remove(K,Keys);
                _ -> Keys#{K := grant(New#lane{queue=Rest})}
            end,
            {Updated,maps:remove(M,Refs)}
    end.
