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
| the adapter dropping the drain notice (the slot never stops) | a_drain_waits_for_work_in_flight |
| an abandon leaving work in flight unanswered | a_drain_past_its_deadline_is_fenced |
| a hang report never sent to the fleet | a_hung_worker_is_replaced |
| a restarted fleet not adopting from the identity | a_restarted_fleet_adopts_and_fences |
| an adopted slot declared ready at its old generation | a_restarted_fleet_adopts_and_fences |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).

config() ->
    #{
        device => chryso_fake_pool,
        layout => ?LAYOUT,
        start_deadline_ms => 2000,
        %% No dispatcher runs in most of these tests: a faulted slot goes on
        %% once the settle deadline passes.
        settle_deadline_ms => 300,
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
    kill(whereis(chryso_dispatch)),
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
        fun a_fault_comes_back_at_a_newer_generation/1,
        fun a_restarted_fleet_adopts_and_fences/1
    ]}.

an_assigned_workload_becomes_ready_and_serves(_) ->
    Assigned = chryso_slots:assign(7, 0),
    Ready = until(fun() -> phase(0) =:= ready end),
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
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

%% A fleet killed while slot 0 runs workload 9, and a fresh one started: the
%% fresh fleet learns the owner from the identity page, stops the old
%% incarnation, and brings the slot back ready at a newer generation (law R1).
a_restarted_fleet_adopts_and_fences([Fleet | _]) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    G0 = gen(0),
    kill(Fleet),
    {ok, Fresh} = chryso_controller:start_link(
        chryso_pool_fleet, chryso_slots:fleet_spec(config())
    ),
    unlink(Fresh),
    Back = until(fun() -> phase(0) =:= ready andalso gen(0) > G0 end),
    Owner = maps:get(owner, maps:get(0, chryso_slots:fleet())),
    Again = chryso_slots:assign(9, 0),
    kill(Fresh),
    [
        ?_assertEqual(ok, Back),
        ?_assertEqual(9, Owner),
        ?_assertEqual({assigned, 0}, Again)
    ].

%% --- hangs ------------------------------------------------------------------------

%% The whole pool tree, so a hang travels from the worker's page through its
%% controller, the keeper and the operator to the fleet, with no want given.
hang_setup() ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Pool} = chryso_pool_sup:start_link((config())#{
        round_ms => 40,
        round_deadline_ms => 30,
        hang_rounds => 3,
        grace_rounds => 0,
        degraded_percent => 50
    }),
    [unlink(P) || P <- [Root, Pool]],
    ok = until(fun chryso_fake_pool:held/0),
    [ok = chryso_fake_pool:stop_row(K) || K <- [0, 1, 2]],
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    [Root, Pool].

hang_cleanup([Root, Pool]) ->
    Ref = monitor(process, Pool),
    exit(Pool, shutdown),
    receive
        {'DOWN', Ref, process, Pool, _} -> ok
    end,
    kill(Root),
    chryso_fake_pool:stop().

hang_test_() ->
    {foreach, fun hang_setup/0, fun hang_cleanup/1, [
        fun a_hung_worker_is_replaced/1,
        fun a_busy_worker_is_left_alone/1
    ]}.

a_hung_worker_is_replaced(_) ->
    G0 = gen(0),
    ok = chryso_fake_pool:mode(0, stall),
    Back = until(fun() -> phase(0) =:= ready andalso gen(0) > G0 end),
    ?_assertEqual(ok, Back).

%% Spinning moves progress and answers rounds: 15 rounds change nothing.
a_busy_worker_is_left_alone(_) ->
    G0 = gen(0),
    ok = chryso_fake_pool:mode(0, spin),
    timer:sleep(600),
    ?_assertEqual({ready, G0}, {phase(0), gen(0)}).

%% --- drains ------------------------------------------------------------------------

%% The pool with the dispatcher, a fleet whose drains time out after
%% `DrainMs`, and slot 0 ready. The port has no scan tick, so a worker in
%% `quiet` wake mode takes nothing until the test hints it.
drain_setup(DrainMs) ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    Spec = chryso_slots:fleet_spec((config())#{drain_deadline_ms => DrainMs}),
    {ok, Fleet} = chryso_controller:start_link(chryso_pool_fleet, Spec),
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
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
    [unlink(P) || P <- [Port, Root, Fleet, D]],
    ok = until(fun chryso_fake_pool:held/0),
    [ok = chryso_fake_pool:stop_row(K) || K <- [0, 1, 2]],
    {assigned, 0} = chryso_slots:assign(21, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    ok = until(fun() -> chryso_slots:ready_routes([0, 0, 1]) =/= [] end),
    %% The dispatcher reads routes on its own tick: wait until it has taken
    %% one naming slot 0, so a submit is never refused for want of a route.
    ok = until(fun() -> routed(0) end),
    [D, Fleet, Root, Port].

routed(K) ->
    lists:any(
        fun
            ({{routes, Routes}, _}) -> lists:any(fun(#{slot := S}) -> S =:= K end, Routes);
            (_) -> false
        end,
        chryso_dispatch:decisions()
    ).

drain_test_() ->
    [
        {setup, fun() -> drain_setup(30000) end, fun cleanup/1,
            fun a_drain_waits_for_work_in_flight/1},
        {setup, fun() -> drain_setup(300) end, fun cleanup/1,
            fun a_drain_past_its_deadline_is_fenced/1}
    ].

%% An echo published but not yet taken; the slot released; the worker woken.
%% The echo answers ok before the slot is stopped, and the slot ends
%% unassigned with no owner.
a_drain_waits_for_work_in_flight(_) ->
    ok = chryso_fake_pool:wake_mode(0, quiet),
    Self = self(),
    Caller = spawn(fun() ->
        Self ! {echo, chryso_dispatch:submit(0, #{workload => 1, payload => <<"held">>}, 20000)}
    end),
    ok = until(fun() -> maps:get(0, maps:get(per_slot, chryso_dispatch:stats()), 0) =:= 1 end),
    Released = chryso_slots:release(21),
    Draining = phase(0),
    timer:sleep(100),
    G = gen(0),
    ok = chryso_fake_pool:wake_mode(0, normal),
    {Server, Req} = chryso_pool_port:hint_request(0, G),
    {_, _} = gen_server:call(Server, Req, 2000),
    Echo =
        receive
            {echo, A} -> A
        after 10000 -> timeout
        end,
    Done = until(fun() -> phase(0) =:= unassigned end),
    Owner = maps:get(owner, maps:get(0, chryso_slots:fleet())),
    _ = Caller,
    [
        ?_assertEqual({released, 0}, Released),
        ?_assertEqual(draining, Draining),
        ?_assertEqual({ok, <<"held">>}, Echo),
        ?_assertEqual(ok, Done),
        ?_assertEqual(none, Owner)
    ].

%% The same, but the worker is never woken: past the deadline the slot is
%% fenced, the echo answers unknown (never success), and the slot ends
%% unassigned.
a_drain_past_its_deadline_is_fenced(_) ->
    ok = chryso_fake_pool:wake_mode(0, quiet),
    Self = self(),
    _ = spawn(fun() ->
        Self ! {echo, chryso_dispatch:submit(0, #{workload => 1, payload => <<"lost">>}, 20000)}
    end),
    ok = until(fun() -> maps:get(0, maps:get(per_slot, chryso_dispatch:stats()), 0) =:= 1 end),
    {released, 0} = chryso_slots:release(21),
    Echo =
        receive
            {echo, A} -> A
        after 10000 -> timeout
        end,
    Done = until(fun() -> phase(0) =:= unassigned end),
    [?_assertEqual(unknown, Echo), ?_assertEqual(ok, Done)].
