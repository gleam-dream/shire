%% The Folio application supervises the local admission manager. Gleam
%% starts dependency applications before the consumer's main, so the manager
%% exists before the first transaction and is restarted if it dies. For the
%% same reason a pool of the consumer finds the checked integers.
-module(folio_app).
-behaviour(application).
-behaviour(supervisor).
-export([start/2, stop/1, init/1]).

start(_Type, _Args) ->
    ok = folio_integers:install(),
    supervisor:start_link({local, folio_sup}, ?MODULE, []).
stop(_State) -> ok.

init([]) ->
    Admission = #{id => folio_admission,
                  start => {folio_admission, start_link, []},
                  restart => permanent,
                  shutdown => 5000,
                  type => worker},
    {ok, {#{strategy => one_for_one, intensity => 10, period => 10}, [Admission]}}.
