-module(replay_test_ffi).
-export([writer/0, use_writer/1]).

%% The decision code a memory store runs, switched between a turn and its
%% replay as a redeployment would switch it. Process-local, so tests that
%% run in parallel do not see each other's writer.
writer() -> get(folio_replay_writer).
use_writer(Writer) -> put(folio_replay_writer, Writer), nil.
