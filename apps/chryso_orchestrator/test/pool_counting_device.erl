-module(pool_counting_device).
-moduledoc """
A `chryso_pool_device` over `chryso_fake_pool` that counts the pool reads
the port makes and can hold one of them open, for the port's batching laws
(`chryso_pool_port_batch_tests`). `arm/0` makes the next observation tell the
test process `{held, Pid}` and wait for `{release, Pid}` once the
observation is complete, so requests can be
queued behind it and the pool changed while it waits.
""".

-export([read_pool/0, read_root/0, open_cmd/0, call/2, close/1]).
-export([setup/0, teardown/0, arm/0, reads/0, release/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(TABLE, ?MODULE).

setup() ->
    _ = ets:new(?TABLE, [named_table, public, set]),
    true = ets:insert(?TABLE, [{reads, 0}, {armed, none}]),
    ok.

teardown() ->
    ets:delete(?TABLE),
    ok.

%% The next pool read is held, and reported to the calling process.
arm() ->
    true = ets:insert(?TABLE, {armed, self()}),
    ok.

reads() ->
    ets:lookup_element(?TABLE, reads, 2).

release(Pid) ->
    Pid ! {release, Pid},
    ok.

read_pool() ->
    _ = ets:update_counter(?TABLE, reads, 1),
    chryso_fake_pool:read_pool().

%% The port reads the pool, then Root's page: holding after Root's page is
%% read keeps the whole held observation from before anything the test
%% changes while it waits.
read_root() ->
    Root = chryso_fake_pool:read_root(),
    case ets:lookup_element(?TABLE, armed, 2) of
        none ->
            ok;
        Test ->
            true = ets:insert(?TABLE, {armed, none}),
            Self = self(),
            Test ! {held, Self},
            receive
                {release, Self} -> ok
            end
    end,
    Root.
open_cmd() -> chryso_fake_pool:open_cmd().
call(Io, Bytes) -> chryso_fake_pool:call(Io, Bytes).
close(Io) -> chryso_fake_pool:close(Io).
