-module(prop_pool_domain).
-moduledoc """
The pool domain composed: a `chryso_fleet` of `chryso_slot_live`
controllers, one per slot, each driven by its own simulated slot
(`prop_slot_live`), beside the operator (`chryso_pool_set`) that reads
their verdicts.

- **each slot decides as it would alone**: inside the fleet, a slot
  controller ends in the model it reaches alone on its own inputs, effect
  for effect
- **ready counts deployed slots**: the fleet's ready count is the number
  of slots whose `ready` condition is true, and the fleet is ready exactly
  when every slot is deployed
- **the operator reads the fleet**: fed the fleet's verdicts after every
  step, the operator's `degraded` condition is the hung-count rule over the
  verdicts the slots reach alone

| Planted defect | Caught by |
|---|---|
| `chryso_slot_live:verdict/1` reporting a hang as unknown | prop_the_operator_reads_the_fleet |
| a slot's `ready` true while not initialized | prop_ready_counts_deployed_slots |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_each_slot_decides_as_it_would_alone/0,
    prop_ready_counts_deployed_slots/0,
    prop_the_operator_reads_the_fleet/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

prop_each_slot_decides_as_it_would_alone() ->
    ?FORALL(
        Case,
        domain(),
        begin
            #{fleet := Fleet, alone := Alone, fleet_effects := FE, alone_effects := AE} = run(Case),
            Wrong = [
                K
             || K := M <- Alone,
                chryso_fleet:child(K, Fleet) =/= M orelse
                    maps:get(K, FE, []) =/= maps:get(K, AE, [])
            ],
            collect(map_size(Alone), ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= []))
        end
    ).

prop_ready_counts_deployed_slots() ->
    ?FORALL(
        Case,
        domain(),
        begin
            #{fleet := Fleet, alone := Alone} = run(Case),
            %% Deployed, stated from `initialized` and `live`, not `ready`.
            Deployed = length([
                x
             || _ := M <- Alone, status(initialized, M) =:= true, status(live, M) =:= true
            ]),
            #{ready := R, total := T} = chryso_fleet:summary(Fleet),
            collect(
                {Deployed, T},
                equals({R, chryso_fleet:ready(Fleet)}, {Deployed, Deployed =:= T})
            )
        end
    ).

prop_the_operator_reads_the_fleet() ->
    ?FORALL(
        {Case, Pct},
        {domain(), oneof([0, 20, 50, 100])},
        begin
            #{verdicts := Steps} = run(Case),
            {ok, Op0} = chryso_pool_set:init(operator(maps:keys(element(2, Case)), Pct)),
            {_, Wrong} = lists:foldl(
                fun({N, FleetVerdicts, AloneVerdicts}, {Op, Acc}) ->
                    {_, _, Op1} = chryso_reconciler:step(
                        chryso_pool_set,
                        {observed, #{read => N, children => [], live => FleetVerdicts}},
                        Op
                    ),
                    Hung = length([x || _ := hung <- AloneVerdicts]),
                    Want = Hung * 100 > Pct * map_size(AloneVerdicts),
                    #{conditions := #{pool := C}} = chryso_pool_set:report(Op1),
                    Got = chryso_cond:status(degraded, C),
                    {Op1,
                        case Got =:= Want of
                            true -> Acc;
                            false -> [{N, Hung, Got} | Acc]
                        end}
                end,
                {Op0, []},
                Steps
            ),
            ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= [])
        end
    ).

%% --- the domain -------------------------------------------------------------

%% A few slots, each with its own params and actions, interleaved; a sixth
%% of the cases deploy every slot and stop there, so whole pools are ready.
domain() ->
    frequency([{5, mixed()}, {1, deployed()}]).

deployed() ->
    ?LET(
        {Slots, Order},
        {oneof([[0], [0, 1], [2, 5, 9], [0, 1, 2, 3, 4]]), list(integer(0, 9))},
        ?LET(
            Params,
            [prop_slot_live:params() || _ <- Slots],
            {
                [lists:nth(1 + I rem length(Slots), Slots) || I <- Order],
                maps:from_list([{K, P#{slot => K}} || {K, P} <- lists:zip(Slots, Params)]),
                maps:from_list([{K, deploy(true)} || K <- Slots])
            }
        )
    ).

mixed() ->
    ?LET(
        Slots,
        oneof([[0], [0, 1], [2, 5, 9], [0, 1, 2, 3, 4]]),
        ?LET(
            {Params, Actions, Order},
            {
                [prop_slot_live:params() || _ <- Slots],
                [
                    ?LET({Deploy, A}, {boolean(), prop_slot_live:actions(#{})}, deploy(Deploy) ++ A)
                 || _ <- Slots
                ],
                list(oneof(Slots))
            },
            begin
                Ps = maps:from_list([{K, P#{slot => K}} || {K, P} <- lists:zip(Slots, Params)]),
                As = maps:from_list(lists:zip(Slots, Actions)),
                {Order, Ps, As}
            end
        )
    ).

%% Half the slots start deployed: served, then two answered rounds of an
%% echoing worker, so whole pools reach ready.
deploy(false) ->
    [];
deploy(true) ->
    Round = [{tick, 100}, read, {answer, ok}, read],
    [{want, 1}, {serve, 1}, read, {mode, echo}] ++ Round ++ Round ++ [{tick, 100}, read].

%% Each slot's actions run in its own world. The order interleaves them;
%% leftover actions run at the end, slot by slot.
run({Order, Params, Actions}) ->
    {ok, F0} = chryso_fleet:init(#{children => #{K => {chryso_slot_live, P} || K := P <- Params}}),
    Alone0 = #{K => element(2, chryso_slot_live:init(P)) || K := P <- Params},
    Envs0 = #{K => prop_slot_live:env0() || K <- maps:keys(Params)},
    Schedule = Order ++ lists:append([lists:duplicate(length(A), K) || K := A <- Actions]),
    {_, _, F, Alone, FE, AE, Verdicts, _} = lists:foldl(
        fun(K, {As, Envs, F, Alone, FE, AE, Vs, N}) ->
            case maps:get(K, As) of
                [] ->
                    {As, Envs, F, Alone, FE, AE, Vs, N};
                [A | Rest] ->
                    M = maps:get(K, Alone),
                    {In, Env1} = prop_slot_live:resolve(A, M, maps:get(K, Envs)),
                    {_, E, M1} = chryso_reconciler:step(chryso_slot_live, In, M),
                    Wrapped =
                        case In of
                            {observed, Read} -> {observed, #{K => Read}};
                            _ -> {to, K, In}
                        end,
                    {_, EF, F1} = chryso_reconciler:step(chryso_fleet, Wrapped, F),
                    Alone1 = Alone#{K := M1},
                    FleetV =
                        #{
                            J => chryso_slot_live:verdict(chryso_fleet:child(J, F1))
                         || J <- maps:keys(Alone1)
                        },
                    AloneV = #{J => verdict_of(Mj) || J := Mj <- Alone1},
                    {
                        As#{K := Rest},
                        Envs#{K := prop_slot_live:remember(E, Env1)},
                        F1,
                        Alone1,
                        FE#{K => maps:get(K, FE, []) ++ [X || {K1, X} <- EF, K1 =:= K]},
                        AE#{K => maps:get(K, AE, []) ++ E},
                        Vs ++ [{N + 1, FleetV, AloneV}],
                        N + 1
                    }
            end
        end,
        {Actions, Envs0, F0, Alone0, #{}, #{}, [], 0},
        Schedule
    ),
    #{fleet => F, alone => Alone, fleet_effects => FE, alone_effects => AE, verdicts => Verdicts}.

%% The verdict straight from the window and the conditions, not through
%% `verdict/1`: hung only while the wanted generation runs.
verdict_of(M) ->
    case maps:get(verdict, chryso_heartbeat:report(chryso_slot_live:window(M))) of
        hung ->
            case status(initialized, M) of
                true -> hung;
                _ -> unknown
            end;
        Verdict ->
            Verdict
    end.

status(Type, M) ->
    #{conditions := Cs} = chryso_slot_live:report(M),
    [C] = maps:values(Cs),
    chryso_cond:status(Type, C).

operator(Slots, Pct) ->
    #{
        slots => Slots,
        backoff => #{
            first_ms => 10,
            cap_ms => 40,
            jitter => none,
            clear_ms => infinity,
            budget => infinity,
            window_ms => 1000,
            reset_on_success => false,
            seed => 0
        },
        start_deadline_ms => 5,
        degraded_percent => Pct
    }.
