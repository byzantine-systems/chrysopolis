-module(chryso_slots_tests).
-moduledoc """
The pool tree over `chryso_fake_pool` (and `chryso_fake_root` for the
drivers' half), with rounds short enough to watch: the operator keeps one
controller per slot, a wanted idle slot is deployed, a stall turns it hung,
and each kill restarts only what the supervision boundaries say.

| Planted defect | Caught by |
|---|---|
| the slot supervisor restarting its children (`transient`) | a_killed_controller_comes_back_through_the_operator |
| the pool supervisor `one_for_all` | a_killed_keeper_leaves_the_controllers_running |
| the top supervisor `rest_for_one` with the pool first | a_pool_crash_leaves_the_drivers_alone |
| the top supervisor restarting a half that gave up | a_crash_looping_pool_stops_the_tree |
| the sampler a permanent child of the pool supervisor | a_crash_looping_sampler_leaves_the_pool_alone |
| the sampler's supervisor a temporary child of the pool | a_port_crash_brings_the_sampler_back |
""".
-include_lib("eunit/include/eunit.hrl").

-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(DRIVERS, #{
    drivers => [0, 1, 2, 3],
    scan_ms => 600000,
    deadline_ms => 30,
    backoff_ms => {10, 40},
    settle_ms => 0,
    floor => 0
}).
-define(POOL, #{
    device => chryso_fake_pool,
    layout => ?LAYOUT,
    round_ms => 40,
    round_deadline_ms => 30,
    hang_rounds => 2,
    grace_rounds => 0,
    resync_ms => 20,
    start_deadline_ms => 500,
    backoff => #{
        first_ms => 10,
        cap_ms => 40,
        jitter => none,
        clear_ms => 60000,
        budget => 5,
        window_ms => 60000,
        reset_on_success => false,
        seed => 0
    },
    degraded_percent => 50
}).

slots_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun the_operator_keeps_one_controller_per_slot/1,
        fun a_wanted_idle_slot_is_deployed/1,
        fun a_stall_turns_hung/1,
        fun a_killed_controller_comes_back_through_the_operator/1,
        fun a_killed_keeper_leaves_the_controllers_running/1,
        fun a_killed_port_restarts_the_controllers/1,
        fun a_pool_crash_leaves_the_drivers_alone/1,
        fun a_want_survives_its_controller/1,
        fun a_crash_looping_sampler_leaves_the_pool_alone/1,
        fun a_port_crash_brings_the_sampler_back/1,
        fun a_crash_looping_pool_stops_the_tree/1
    ]}.

setup() ->
    {ok, _} = chryso_fake_root:start(),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Sup} = chryso_orchestrator_sup:start_link(chryso_fake_root, ?DRIVERS, ?POOL),
    unlink(Sup),
    ok = until(fun() -> length(children()) =:= 3 end),
    Sup.

cleanup(Sup) ->
    Ref = monitor(process, Sup),
    exit(Sup, shutdown),
    receive
        {'DOWN', Ref, process, Sup, _} -> ok
    end,
    [persistent_term:erase({chryso_slots, want, K}) || K <- [0, 1, 2]],
    ok = chryso_fake_pool:stop(),
    chryso_fake_root:stop().

children() ->
    [Pid || {_, Pid, _, _} <- supervisor:which_children(chryso_slot_sup), is_pid(Pid)].

the_operator_keeps_one_controller_per_slot(_) ->
    Names = [whereis(chryso_slots:name(K)) || K <- [0, 1, 2]],
    [?_assert(lists:all(fun is_pid/1, Names)), ?_assertEqual(3, length(children()))].

a_wanted_idle_slot_is_deployed(_) ->
    ok = chryso_fake_pool:want(1, 2, 7),
    ok = chryso_slots:want(1, 2, 7),
    Deployed = until(fun() -> chryso_slots:deployed(1, 2) end),
    [?_assertEqual(ok, Deployed), ?_assertNot(chryso_slots:deployed(0, 1))].

a_stall_turns_hung(_) ->
    ok = chryso_fake_pool:want(0, 1, 5),
    ok = chryso_slots:want(0, 1, 5),
    ok = until(fun() -> chryso_slots:deployed(0, 1) end),
    ok = chryso_fake_pool:mode(0, stall),
    Hung = until(fun() -> live(0) =:= {false, hung} end),
    [?_assertEqual(ok, Hung), ?_assertNot(chryso_slots:deployed(0, 1))].

%% Back as the keeper's second incarnation of the slot, with the slot
%% supervisor and the keeper the same processes as before: the operator
%% restarted it, nobody else did.
a_killed_controller_comes_back_through_the_operator(_) ->
    SlotSup = whereis(chryso_slot_sup),
    Keeper = whereis(chryso_slot_keeper),
    Old = whereis(chryso_slots:name(2)),
    exit(Old, kill),
    Back = until(fun() ->
        case whereis(chryso_slots:name(2)) of
            Pid when is_pid(Pid) -> Pid =/= Old;
            undefined -> false
        end
    end),
    #{children := Children} = gen_server:call(chryso_slot_keeper, read),
    [
        ?_assertEqual(ok, Back),
        ?_assertEqual(3, length(children())),
        ?_assertEqual(SlotSup, whereis(chryso_slot_sup)),
        ?_assertEqual(Keeper, whereis(chryso_slot_keeper)),
        ?_assertEqual({2, 2}, lists:keyfind(2, 1, Children))
    ].

a_killed_keeper_leaves_the_controllers_running(_) ->
    Before = children(),
    Keeper = whereis(chryso_slot_keeper),
    exit(Keeper, kill),
    ok = until(fun() ->
        case whereis(chryso_slot_keeper) of
            Pid when is_pid(Pid) -> Pid =/= Keeper;
            undefined -> false
        end
    end),
    timer:sleep(100),
    ?_assertEqual(lists:sort(Before), lists:sort(children())).

a_killed_port_restarts_the_controllers(_) ->
    Before = children(),
    exit(whereis(chryso_pool_port), kill),
    Fresh = until(fun() ->
        After = children(),
        length(After) =:= 3 andalso lists:all(fun(P) -> not lists:member(P, Before) end, After)
    end),
    ?_assertEqual(ok, Fresh).

a_pool_crash_leaves_the_drivers_alone(_) ->
    Drivers = whereis(chryso_driver_sup),
    Port = whereis(chryso_root_port),
    exit(whereis(chryso_pool_port), kill),
    ok = until(fun() -> length(children()) =:= 3 end),
    [
        ?_assertEqual(Drivers, whereis(chryso_driver_sup)),
        ?_assertEqual(Port, whereis(chryso_root_port))
    ].

a_want_survives_its_controller(_) ->
    ok = chryso_fake_pool:want(2, 4, 9),
    ok = chryso_slots:want(2, 4, 9),
    exit(whereis(chryso_slots:name(2)), kill),
    Deployed = until(fun() -> chryso_slots:deployed(2, 4) end),
    ?_assertEqual(ok, Deployed).

%% The sampler observes the pool and nothing depends on it, so its crashes
%% are its own: killed once it comes back, and killed until its supervisor
%% gives up it is gone, with the pool and the dispatcher the same processes.
a_crash_looping_sampler_leaves_the_pool_alone(_) ->
    Pool = whereis(chryso_pool_sup),
    Dispatch = whereis(chryso_dispatch),
    First = whereis(chryso_metrics),
    exit(First, kill),
    Back = until(fun() ->
        case whereis(chryso_metrics) of
            P when is_pid(P) -> P =/= First;
            undefined -> false
        end
    end),
    Keeper = whereis(chryso_metrics_sup),
    Gone = sampler_gone(20),
    timer:sleep(50),
    [
        ?_assertEqual(ok, Back),
        ?_assertEqual(ok, Gone),
        ?_assertEqual(Pool, whereis(chryso_pool_sup)),
        ?_assertEqual(Dispatch, whereis(chryso_dispatch)),
        ?_assertEqual(Keeper, whereis(chryso_metrics_sup)),
        ?_assert(is_process_alive(Pool))
    ].

%% A sampler that gave up is started again with the pool's later children
%% when the port restarts, with an empty ring.
a_port_crash_brings_the_sampler_back(_) ->
    ok = sampler_gone(20),
    exit(whereis(chryso_pool_port), kill),
    Again = until(fun() -> is_pid(whereis(chryso_metrics)) end),
    ?_assertEqual(ok, Again).

%% Kill the sampler each time it comes back, until the supervisor that
%% restarts it has given up: the outer one then has no child left, which is
%% the fact itself, where a sampler merely not registered yet is not.
sampler_gone(0) ->
    still_restarting;
sampler_gone(N) ->
    case supervisor:which_children(chryso_metrics_sup) of
        [] ->
            ok;
        [_Retrying] ->
            case whereis(chryso_metrics) of
                P when is_pid(P) ->
                    Ref = monitor(process, P),
                    exit(P, kill),
                    receive
                        {'DOWN', Ref, process, P, _} -> ok
                    end;
                undefined ->
                    ok
            end,
            timer:sleep(30),
            sampler_gone(N - 1)
    end.

%% The pool's own intensity spent (3 in 10 s): the tree stops, drivers too.
a_crash_looping_pool_stops_the_tree(Sup) ->
    Ref = monitor(process, Sup),
    lists:foreach(
        fun(_) ->
            Port = whereis(chryso_pool_port),
            exit(Port, kill),
            _ = until(
                fun() ->
                    case whereis(chryso_pool_port) of
                        P when is_pid(P) -> P =/= Port;
                        undefined -> false
                    end
                end,
                20
            )
        end,
        lists:seq(1, 4)
    ),
    Down =
        receive
            {'DOWN', Ref, process, Sup, Reason} -> Reason
        after 2000 -> alive
        end,
    ?_assertEqual(shutdown, Down).

live(K) ->
    case chryso_slots:describe(K) of
        #{conditions := #{K := Conds}} ->
            case chryso_cond:get(live, Conds) of
                #{status := S, reason := R} -> {S, R};
                absent -> absent
            end;
        unknown ->
            unknown
    end.

until(Pred) -> until(Pred, 300).
until(_Pred, 0) ->
    timeout;
until(Pred, N) ->
    case Pred() of
        true ->
            ok;
        false ->
            timer:sleep(10),
            until(Pred, N - 1)
    end.
