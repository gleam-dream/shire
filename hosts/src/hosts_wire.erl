%% The network between one node and one server, where both are processes of this
%% machine: a relay that holds everything back, in both directions, while the
%% file <wire>.cut is there. Nothing is refused or closed meanwhile, and
%% what was held back arrives afterwards, as TCP sends lost packets again.
%% It ends when the folder of the run is gone.
-module(hosts_wire).
-export([main/0]).

main() ->
    Folder = os:getenv("HOSTS_FOLDER"),
    [Wire, Server] = init:get_plain_arguments(),
    Name = filename:join(Folder, Wire),
    {ok, Listener} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}} | options()]),
    {ok, Port} = inet:port(Listener),
    ok = file:write_file(Name ++ ".new", integer_to_list(Port)),
    ok = file:rename(Name ++ ".new", Name ++ ".port"),
    spawn_link(fun() -> accept(Listener, Name ++ ".cut", filename:join(Folder, Server ++ ".port")) end),
    while(Folder).

options() -> [binary, {active, false}, {nodelay, true}].

while(Folder) ->
    case filelib:is_dir(Folder) of
        true -> timer:sleep(200), while(Folder);
        false -> ok
    end.

accept(Listener, Cut, Server) ->
    {ok, Near} = gen_tcp:accept(Listener),
    Pid = spawn(fun() -> receive go -> relay(Near, Cut, Server) end end),
    ok = gen_tcp:controlling_process(Near, Pid),
    Pid ! go,
    accept(Listener, Cut, Server).

%% The server's port is read each time: another server may have taken its place.
relay(Near, Cut, Server) ->
    whole(Cut),
    {ok, Port} = file:read_file(Server),
    case gen_tcp:connect({127, 0, 0, 1}, binary_to_integer(string:trim(Port)), options()) of
        {ok, Far} ->
            spawn_link(fun() -> pump(Near, Far, Cut) end),
            pump(Far, Near, Cut);
        {error, _} -> gen_tcp:close(Near)
    end.

pump(From, To, Cut) ->
    Got = gen_tcp:recv(From, 0),
    whole(Cut),
    case Got of
        {ok, Data} ->
            _ = gen_tcp:send(To, Data),
            pump(From, To, Cut);
        {error, _} ->
            gen_tcp:close(To),
            gen_tcp:close(From)
    end.

whole(Cut) ->
    case filelib:is_regular(Cut) of
        true -> timer:sleep(5), whole(Cut);
        false -> ok
    end.
