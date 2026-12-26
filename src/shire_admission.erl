%% Admission runs before checkout. PostgreSQL remains the authority across
%% VMs. No command payload or pool connection is sent to the queue manager.
-module(shire_admission).
-behaviour(gen_server).
-export([start_link/0, with_key/4, with_slot/6, init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).

%% The first `running` entries of the queue hold a place, the others wait.
%% `last` is who got the latest place, and `most` how many places the store of
%% the latest attempt allows.
-record(lane, {limit, score = 0, running = 0, queue = [], last = worker, most = 1}).
-define(WAITING, 256).

%% A key lane wraps a Result; a schema lane wraps one transaction attempt,
%% {done, Result}, contended, whose contention narrows the lane, or lost, a
%% connection failure before COMMIT, or broken, a constraint that the decision
%% named. The last two leave the lane as it is.
%% Until is when the caller's limit ends, in monotonic milliseconds.
%% Who is caller or worker. Each has a queue of its own, and while both wait,
%% places go to them in turn: a flood of callers cannot shut the worker out.
%% Again is true for an attempt after a lost one or a broken constraint. It was
%% admitted before, so it goes in front and no full queue refuses it: its work is
%% not thrown away.
with_key(Key, Who, Until, Work) ->
    enter({key,Key}, Who, false, 1, Until, Work, {error,busy}).
with_slot(Scope, Who, Again, Most, Until, Work) ->
    enter({schema,Scope}, Who, Again, Most, Until, Work, {done,{error,busy}}).

enter(Key, Who, Again, Most, Until, Work, Busy) ->
    Token = make_ref(),
    case acquire({take,Key,Token,Who,Again,Most},Key,Token,shire_ffi:left(Until)) of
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

%% The manager lives under the shire application's supervisor. Code that
%% did not start the application starts it here, once. While the supervisor
%% is restarting a crashed manager, admission is a transient busy fault.
manager() ->
    case whereis(?MODULE) of
        undefined ->
            _ = application:ensure_all_started(shire),
            whereis(?MODULE);
        P -> P
    end.

acquire(_,_,_,0) -> busy;
acquire(Take,Key,Token,Ms) ->
    case manager() of
        undefined -> busy;
        Server ->
            try gen_server:call(Server,Take,Ms) of
                granted -> {ok,Server};
                busy -> busy
            catch exit:_ -> gen_server:cast(Server,{remove,Key,Token,neutral}), busy end
    end.

init([]) -> {ok,{#{},#{}}}.

initial({key,_}) -> #lane{limit=1};
initial({schema,_}) -> #lane{limit=8}.

handle_call({take,K,T,Who,Again,Most},From={Pid,_},State={Keys,Refs}) ->
    Lane = maps:get(K,Keys,initial(K)),
    #lane{queue=Queue,running=N} = Lane,
    case not Again andalso length([W || {_,_,_,W} <- Queue, W =:= Who]) >= ?WAITING of
        true -> {reply,busy,State};
        false ->
            M = monitor(process,Pid),
            Entry = {T,From,M,Who},
            Queued = case Again of
                true -> {Held,Waiting} = lists:split(N,Queue), Held ++ [Entry|Waiting];
                false -> Queue ++ [Entry]
            end,
            Next = grant(Lane#lane{queue=Queued,most=Most,limit=min(Most,Lane#lane.limit)}),
            {noreply,{Keys#{K => Next},Refs#{M => {K,T}}}}
    end.

handle_cast({remove,K,T,Feedback},State) -> {noreply,remove(K,T,Feedback,State)}.
handle_info({'DOWN',M,process,_,_},State={_,Refs}) ->
    case maps:find(M,Refs) of
        {ok,{K,T}} -> {noreply,remove(K,T,neutral,State)};
        error -> {noreply,State}
    end;
handle_info(_,State) -> {noreply,State}.

%% A place more is worth its conflicts while it brings more turns to an end
%% than it loses. So the lane narrows only while more than a third of the
%% attempts are lost to conflicts, and widens while fewer are. Turns that share
%% a page of an index and no row lose less than that, also at eight at once.
%% Turns that write one row lose half as soon as two run, and end up at one or
%% two. A holder is never interrupted.
adjust({key,_},_,Lane) -> Lane;
adjust(_,conflict,L=#lane{score=S}) -> weigh(L#lane{score=S-2});
adjust(_,success,L=#lane{score=S}) -> weigh(L#lane{score=S+1});
adjust(_,neutral,L) -> L.

weigh(L=#lane{score=S,limit=N,most=Most}) when S >= 12 -> L#lane{limit=min(Most,N+1),score=0};
weigh(L=#lane{score=S,limit=N}) when S =< -12 -> L#lane{limit=max(1,N-1),score=0};
weigh(L) -> L.

grant(L=#lane{limit=Limit,running=N,queue=Q,last=Last}) when N < Limit ->
    case lists:split(N,Q) of
        {_,[]} -> L;
        {Held,Waiting=[First|_]} ->
            Next = case lists:search(fun({_,_,_,W}) -> W =/= Last end,Waiting) of
                {value,Other} -> Other;
                false -> First
            end,
            {_,From,_,Who} = Next,
            gen_server:reply(From,granted),
            grant(L#lane{running=N+1,last=Who,queue=Held ++ [Next|lists:delete(Next,Waiting)]})
    end;
grant(L) -> L.

remove(K,T,Feedback,State={Keys,Refs}) ->
    Lane = maps:get(K,Keys,initial(K)),
    #lane{queue=Queue,running=N} = Lane,
    case lists:keytake(T,1,Queue) of
        false -> State;
        {value,{_,_,M,_},Rest} ->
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
