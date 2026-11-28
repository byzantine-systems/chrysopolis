-module(chryso_slot_fleet_tests).
-moduledoc """
The slot lifecycle end to end over the fake pool: the fleet controller
(`chryso_slot_fleet` on `chryso_controller`), the pool port, and the Root
port over `pool_root_bridge`, which turns START and STOP into the fake's
row moves. A workload is assigned, committed, started and ready with no
other help, then serves an echo through `chryso_dispatch`, and a fault
(Root holding the slot stopped) brings it back at a newer generation.

| Planted defect | Caught by |
|---|---|
| the commit's CRC computed without the slot's class | an_assigned_workload_becomes_ready_and_serves |
| the adapter dropping a commit's answer | an_assigned_workload_becomes_ready_and_serves |
| a fault not backed off (the slot left ready) | a_fault_comes_back_at_a_newer_generation |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).

config() ->
    #{
        device => chryso_fake_pool,
        layout => ?LAYOUT,
        start_deadline_ms => 2000,
        resync_ms => 20,
        backoff => #{
            first_ms => 20,
            cap_ms => 200,
            jitter => equal,
            clear_ms => infinity,
            budget => 5,
            window_ms => 60000,
            reset_on_success => false,
            seed => 1
        }
    }.

setup() ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Fleet} = chryso_controller:start_link(
        chryso_pool_fleet, chryso_slots:fleet_spec(config())
    ),
    [unlink(P) || P <- [Port, Root, Fleet]],
    ok = until(fun chryso_fake_pool:held/0),
    %% Root holds every pool slot stopped from init.
    [ok = chryso_fake_pool:stop_row(K) || K <- [0, 1, 2]],
    [Fleet, Root, Port].

cleanup(Pids) ->
    [kill(P) || P <- Pids],
    catch kill(whereis(chryso_dispatch)),
    ok = chryso_fake_pool:stop().

kill(undefined) ->
    ok;
kill(P) ->
    Ref = monitor(process, P),
    exit(P, kill),
    receive
        {'DOWN', Ref, process, P, _} -> ok
    end.

until(F) -> until(F, 400).
until(_F, 0) ->
    timeout;
until(F, N) ->
    case F() of
        true ->
            ok;
        _ ->
            timer:sleep(10),
            until(F, N - 1)
    end.

phase(K) ->
    case chryso_slots:fleet() of
        #{K := #{phase := P}} -> P;
        _ -> unknown
    end.

gen(K) ->
    maps:get(gen, maps:get(K, chryso_slots:fleet())).

fleet_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun an_assigned_workload_becomes_ready_and_serves/1,
        fun placement_and_refusals/1,
        fun a_release_drains_and_leaves_the_routes/1,
        fun a_fault_comes_back_at_a_newer_generation/1
    ]}.

an_assigned_workload_becomes_ready_and_serves(_) ->
    Assigned = chryso_slots:assign(7, 0),
    Ready = until(fun() -> phase(0) =:= ready end),
    {ok, D} = chryso_dispatch:start_link(#{
        slot_max => 13,
        keep => 8,
        burst => 64,
        window => 1000,
        max_pending => 16,
        drain_ms => 10,
        routes_ms => 20,
        routes => fun() -> chryso_slots:ready_routes([0, 0, 1]) end
    }),
    unlink(D),
    ok = until(fun() -> chryso_slots:ready_routes([0, 0, 1]) =/= [] end),
    timer:sleep(60),
    Echo = chryso_dispatch:submit(0, #{workload => 1, payload => <<"lifecycle">>}, 2000),
    Replay = chryso_slots:fleet_replay(),
    [
        ?_assertEqual({assigned, 0}, Assigned),
        ?_assertEqual(ok, Ready),
        ?_assertEqual({ok, <<"lifecycle">>}, Echo),
        ?_assertMatch(ok, replay_ok(Replay))
    ].

%% The decision log refolds to every logged decision.
replay_ok(match) -> ok;
replay_ok(Other) -> Other.

placement_and_refusals(_) ->
    A = chryso_slots:assign(1, 0),
    B = chryso_slots:assign(2, 0),
    C = chryso_slots:assign(3, 0),
    Again = chryso_slots:assign(1, 0),
    Other = chryso_slots:assign(1, 1),
    NotReady = chryso_slots:release(99),
    Reclaim = chryso_slots:reclaim(0),
    [
        ?_assertEqual({assigned, 0}, A),
        ?_assertEqual({assigned, 1}, B),
        ?_assertEqual({error, no_slot}, C),
        ?_assertEqual({assigned, 0}, Again),
        ?_assertEqual({error, conflict}, Other),
        ?_assertEqual({error, unknown_workload}, NotReady),
        ?_assertEqual({error, not_quarantined}, Reclaim)
    ].

a_release_drains_and_leaves_the_routes(_) ->
    {assigned, 2} = chryso_slots:assign(5, 1),
    ok = until(fun() -> phase(2) =:= ready end),
    Before = chryso_slots:ready_routes([0, 0, 1]),
    Released = chryso_slots:release(5),
    After = chryso_slots:ready_routes([0, 0, 1]),
    [
        ?_assertMatch([#{slot := 2, class := 1}], Before),
        ?_assertEqual({released, 2}, Released),
        ?_assertEqual(draining, phase(2)),
        ?_assertEqual([], After)
    ].

%% Root holding the slot stopped at its generation is a worker fault: the
%% slot backs off, then commits and starts a newer generation.
a_fault_comes_back_at_a_newer_generation(_) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    G0 = gen(0),
    ok = chryso_fake_pool:stop_row(0),
    Back = until(fun() -> phase(0) =:= ready andalso gen(0) > G0 end),
    [?_assertEqual(ok, Back), ?_assert(gen(0) > G0)].
