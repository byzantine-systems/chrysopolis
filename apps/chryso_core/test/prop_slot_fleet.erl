-module(prop_slot_fleet).
-moduledoc """
Laws of `chryso_slot_fleet` over a pool of four slots (classes 0, 0, 1, 1).

L2 draws one trace of slot-local inputs per slot (that slot's snapshots,
answers to its commands, its ticks and admitted intents), runs them one
slot after another and in a random interleaving, and compares the full
`view/1`. The disruption budget is the one coupling: two releases under a
budget of one depend on their order, and `prop_budget_couples_releases`
keeps that pair as the witness that the product is not everything.

| Law | Planted defect | Caught by |
|---|---|---|
| L2 independence | a slot's input applied to every slot | prop_slots_commute |
| L2 witness | the budget ignored (every release admitted) | prop_budget_couples_releases |
| L4 owners | an assign admitted for a workload already placed | prop_one_slot_per_workload |
| L8 placement | the highest free slot taken | prop_lowest_free_slot |
| G2 budget | stopping slots not counted as disrupting | prop_budget_holds |
| P1 poison | the tally never consulted | prop_poison_budget |
| P1 poison | a pardon that does not clear the tally | prop_poison_budget |
| R1 adoption | a stopped slot's identity adopted | prop_adoption |
| R1 adoption | a workload adopted by every slot naming it | prop_adoption |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_slots_commute/0,
    prop_budget_couples_releases/0,
    prop_one_slot_per_workload/0,
    prop_lowest_free_slot/0,
    prop_budget_holds/0,
    prop_poison_budget/0,
    prop_adoption/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CLASSES, [0, 0, 1, 1]).

params(Budget) ->
    #{
        classes => ?CLASSES,
        life => #{
            start_deadline_ms => 400,
            command_ms => 30,
            backoff => #{
                first_ms => 10,
                cap_ms => 1000,
                jitter => equal,
                clear_ms => infinity,
                budget => 3,
                window_ms => 100000,
                reset_on_success => false,
                seed => 7
            }
        },
        budgets => [#{limit => Budget, window => always}]
    }.

fleet(Budget) ->
    {ok, M} = chryso_slot_fleet:init(params(Budget)),
    M.

%% --- slot-local inputs ------------------------------------------------------------

row() ->
    %% PropEr does not generate inside map literals, so each row is built
    %% from its drawn fields.
    oneof([
        exactly(#{state => unset, slot_generation => 0}),
        ?LET(G, range(0, 3), #{state => stopped, slot_generation => G}),
        ?LET(G, range(1, 3), #{state => live, slot_generation => G}),
        ?LET(G, range(1, 3), #{state => gone, slot_generation => G}),
        exactly(unknown)
    ]).

page() ->
    oneof([
        dormant,
        torn,
        ?LET(
            {G, P, C},
            {range(1, 3), oneof([booting, ready, failed]), oneof([1001, 1002, 1003, 1])},
            #{
                generation => G,
                phase => P,
                identity_crc => C,
                reason => none,
                progress => 0,
                heartbeat_ticks => 0,
                round_echo => 0
            }
        )
    ]).

%% One input for slot K, as the fleet takes it.
local(K) ->
    frequency([
        {4,
            ?LET(
                {R, P, S},
                {row(), page(), range(1, 9)},
                {observed, #{
                    slots => [#{slot => K, root => R, worker => P}],
                    fence => #{root_generation => 1, seq => S}
                }}
            )},
        {3, ?LET(N, range(1, 4), {to, K, {committed, {K, N}, oneof([1001, 1002, 1003])}})},
        {2,
            ?LET(
                N, range(1, 4), {to, K, {root_reply, {K, N}, oneof([acted, retry, {refused, x}])}}
            )},
        {1, ?LET(N, range(1, 4), {to, K, {deadline, {K, N}}})},
        {2, {to, K, {assign, {workload, K}}}},
        {1, {to, K, release}},
        {1, {to, K, reclaim}},
        {2, ?LET(T, oneof([5, 50, 500]), {to, K, {tick, T}})}
    ]).

traces() ->
    ?LET(
        Ts,
        [list(local(K)) || K <- [0, 1, 2]],
        Ts
    ).

%% A random interleaving of the traces, each trace's order kept.
interleave(Ts, Seed) ->
    interleave(Ts, rand:seed_s(exsss, {Seed, 3, 5}), []).

interleave(Ts, S, Acc) ->
    case [T || T <- Ts, T =/= []] of
        [] ->
            lists:reverse(Acc);
        Live ->
            {I, S1} = rand:uniform_s(length(Live), S),
            [X | Rest] = lists:nth(I, Live),
            Ts1 = lists:sublist(Live, I - 1) ++ [Rest] ++ lists:nthtail(I, Live),
            interleave(Ts1, S1, [X | Acc])
    end.

%% Feed inputs as the engine does: absorb, then plan.
run(M, Inputs) ->
    lists:foldl(
        fun(In, Acc) ->
            Absorbed =
                case In of
                    {observed, Obs} -> chryso_slot_fleet:observe(Obs, Acc);
                    _ -> chryso_slot_fleet:event(In, Acc)
                end,
            {_Effects, Planned} = chryso_slot_fleet:plan(Absorbed),
            Planned
        end,
        M,
        Inputs
    ).

%% --- properties -------------------------------------------------------------------

prop_slots_commute() ->
    ?FORALL(
        {Ts, Seed},
        {traces(), integer()},
        begin
            M = fleet(unlimited),
            Serial = chryso_slot_fleet:view(run(M, lists:append(Ts))),
            Mixed = chryso_slot_fleet:view(run(M, interleave(Ts, Seed))),
            Phases = lists:usort([maps:get(phase, V) || _ := V <- Serial]),
            aggregate(Phases, Serial =:= Mixed)
        end
    ).

%% Two ready slots and a budget of one: whichever release is admitted
%% first wins, so the two orders end differently.
prop_budget_couples_releases() ->
    ?FORALL(
        _,
        exactly(ok),
        begin
            M0 = two_ready(fleet({count, 1})),
            A = release_in_order([{workload, 0}, {workload, 2}], M0),
            B = release_in_order([{workload, 2}, {workload, 0}], M0),
            ?WHENFAIL(
                io:format("~p~n~p~n", [A, B]), A =/= B andalso length([x || {ok, _} <- A]) =:= 1
            )
        end
    ).

release_in_order(Workloads, M) ->
    {Answers, _} = lists:mapfoldl(
        fun(W, Acc) ->
            case chryso_slot_fleet:admit({release, W}, Acc) of
                {ok, Reply, Events} -> {{ok, {W, Reply}}, run(Acc, Events)};
                {error, Why} -> {{error, {W, Why}}, Acc}
            end
        end,
        M,
        Workloads
    ),
    Answers.

%% Slots 0 and 2 walked to ready: assigned, committed, started, initialized.
two_ready(M) ->
    lists:foldl(fun ready_slot/2, M, [0, 2]).

ready_slot(K, M) ->
    {ok, _, Events} = chryso_slot_fleet:admit({assign, {workload, K}, class(K)}, M),
    M1 = run(M, Events),
    Fence = #{root_generation => 1, seq => 1},
    Stopped = obs(K, #{state => unset, slot_generation => 0}, dormant, Fence),
    M2 = run(M1, [Stopped, {to, K, {committed, {K, 1}, 1001}}]),
    Live = obs(K, #{state => live, slot_generation => 1}, page(1, 1001), Fence#{seq := 3}),
    run(M2, [{to, K, {root_reply, {K, 2}, acted}}, Live]).

class(K) -> lists:nth(K + 1, ?CLASSES).

obs(K, Root, Worker, Fence) ->
    {observed, #{slots => [#{slot => K, root => Root, worker => Worker}], fence => Fence}}.

page(G, Crc) ->
    #{
        generation => G,
        phase => ready,
        identity_crc => Crc,
        reason => none,
        progress => 0,
        heartbeat_ticks => 0,
        round_echo => 0
    }.

intent() ->
    oneof([
        {assign, {w, range(0, 5)}, range(0, 1)},
        {release, {w, range(0, 5)}},
        {reclaim, range(0, 3)}
    ]).

prop_one_slot_per_workload() ->
    ?FORALL(
        Intents,
        list(intent()),
        begin
            M = lists:foldl(
                fun(I, Acc) ->
                    case chryso_slot_fleet:admit(I, Acc) of
                        {ok, _, Events} -> run(Acc, Events);
                        {error, _} -> Acc
                    end
                end,
                fleet(unlimited),
                Intents
            ),
            Owners = [chryso_slot_life:owner(L) || _ := L <- chryso_slot_fleet:slots(M)],
            Placed = [O || O <- Owners, O =/= none],
            aggregate([length(Placed)], length(Placed) =:= length(lists:usort(Placed)))
        end
    ).

prop_lowest_free_slot() ->
    ?FORALL(
        {Intents, Class},
        {list(intent()), range(0, 1)},
        begin
            M = lists:foldl(
                fun(I, Acc) ->
                    case chryso_slot_fleet:admit(I, Acc) of
                        {ok, _, Events} -> run(Acc, Events);
                        {error, _} -> Acc
                    end
                end,
                fleet(unlimited),
                Intents
            ),
            Free = lists:sort([
                K
             || K := L <- chryso_slot_fleet:slots(M),
                class(K) =:= Class,
                chryso_slot_life:phase(L) =:= unassigned
            ]),
            case chryso_slot_fleet:admit({assign, fresh, Class}, M) of
                {ok, {assigned, K}, _} -> collect(placed, Free =/= [] andalso K =:= hd(Free));
                {error, no_slot} -> collect(no_slot, Free =:= []);
                Other -> ?WHENFAIL(io:format("~p~n", [Other]), false)
            end
        end
    ).

%% G2: every admitted release leaves `draining + stopping` within the cap at
%% that moment; with a count budget the bound holds in every reachable
%% state, faults included. (A percent cap can fall below the disruptions
%% already admitted when other slots fault: an involuntary disruption, as a
%% Kubernetes PodDisruptionBudget allows. Not a law.)
budget_action() ->
    frequency([
        {3, {ready, range(0, 3)}},
        {4, {release, range(0, 3)}},
        {3, {drain_complete, range(0, 3)}},
        {2, {stopped, range(0, 3)}},
        {1, {fault, range(0, 3)}}
    ]).

prop_budget_holds() ->
    ?FORALL(
        {Limit, Actions},
        {oneof([{count, 1}, {count, 2}, {percent, 50}]), list(budget_action())},
        begin
            M0 = fleet(Limit),
            {_, Ok} = lists:foldl(
                fun(A, {M, Acc}) ->
                    {M1, Admitted} = budget_step(A, M),
                    {M1, Acc andalso within(Limit, M1, Admitted)}
                end,
                {M0, true},
                Actions
            ),
            aggregate([Limit], Ok)
        end
    ).

budget_step({ready, K}, M) ->
    case chryso_slot_life:phase(chryso_slot_fleet:life(K, M)) of
        unassigned -> {ready_slot(K, M), false};
        _ -> {M, false}
    end;
budget_step({release, K}, M) ->
    case chryso_slot_fleet:admit({release, {workload, K}}, M) of
        {ok, _, Events} -> {run(M, Events), true};
        {error, _} -> {M, false}
    end;
budget_step({drain_complete, K}, M) ->
    G = chryso_slot_life:generation(chryso_slot_fleet:life(K, M)),
    case chryso_slot_fleet:admit({drain_complete, K, G}, M) of
        {ok, _, Events} -> {run(M, Events), false};
        {error, _} -> {M, false}
    end;
budget_step({stopped, K}, M) ->
    %% Root's row stopped at the slot's generation: a stopping slot is done.
    G = chryso_slot_life:generation(chryso_slot_fleet:life(K, M)),
    Fence = #{root_generation => 1, seq => 99},
    {run(M, [obs(K, #{state => stopped, slot_generation => G}, dormant, Fence)]), false};
budget_step({fault, K}, M) ->
    %% The same observation faults a ready or draining slot (Root holds it
    %% stopped at its generation); it is the involuntary disruption.
    budget_step({stopped, K}, M).

within(Limit, M, Admitted) ->
    Phases = [chryso_slot_life:phase(L) || _ := L <- chryso_slot_fleet:slots(M)],
    Disrupting = length([x || P <- Phases, P =:= draining orelse P =:= stopping]),
    Total = length([x || ready <- Phases]) + Disrupting,
    {ok, B} = chryso_budget:new([#{limit => Limit, window => always}]),
    Cap = chryso_budget:cap(B, Total, 0),
    case Limit of
        {count, _} -> Disrupting =< Cap;
        {percent, _} -> not Admitted orelse Disrupting =< Cap
    end.

%% --- P1: the poison budget --------------------------------------------------------

%% Two workloads on slots 0 and 1 (class 0). Root quarantines a slot, the
%% slot is reclaimed and Root's row stops, assigns come and go, and pardons
%% clear. The property counts each workload's quarantines itself, from the
%% phases it sees move, and holds every assign to that count.
poison_action() ->
    %% A quarantine cycle is assign, quarantine, reclaim, then Root's row
    %% stopping: each step is common enough that the budget is often spent.
    frequency([
        {4, {assign, range(0, 1)}},
        {4, {quarantine, range(0, 1)}},
        {3, {reclaim, range(0, 1)}},
        {3, {root_stopped, range(0, 1)}},
        {1, {pardon, range(0, 1)}}
    ]).

prop_poison_budget() ->
    ?FORALL(
        {Budget, Actions},
        {range(1, 3), ?SIZED(Size, resize(Size * 3, list(poison_action())))},
        begin
            {ok, M0} = chryso_slot_fleet:init((params(unlimited))#{poison_budget => Budget}),
            {_, _, Wrong, Refused} = lists:foldl(
                fun(A, {M, Count, Bad, R}) -> poison_step(A, Budget, M, Count, Bad, R) end,
                {M0, #{}, [], 0},
                Actions
            ),
            aggregate(
                [{refused, min(Refused, 2)}],
                ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= [])
            )
        end
    ).

poison_step({assign, W}, Budget, M, Count, Bad, R) ->
    Poisoned = maps:get(W, Count, 0) >= Budget,
    case chryso_slot_fleet:admit({assign, {w, W}, 0}, M) of
        {error, poisoned} when Poisoned ->
            {M, Count, Bad, R + 1};
        {error, poisoned} ->
            {M, Count, [{refused_early, W, Count} | Bad], R};
        {ok, {assigned, _}, Events} when Poisoned ->
            %% Already placed: an identical repeat is ok and changes nothing.
            case Events of
                [] -> {M, Count, Bad, R};
                _ -> {M, Count, [{placed_poisoned, W, Count} | Bad], R}
            end;
        {ok, _, Events} ->
            poison_tally(M, run(M, Events), Count, Bad, R);
        {error, _} ->
            {M, Count, Bad, R}
    end;
poison_step({quarantine, K}, _Budget, M, Count, Bad, R) ->
    G = chryso_slot_life:generation(chryso_slot_fleet:life(K, M)),
    Obs = obs(K, #{state => quarantined, slot_generation => G}, dormant, fence()),
    poison_tally(M, run(M, [Obs]), Count, Bad, R);
poison_step({reclaim, K}, _Budget, M, Count, Bad, R) ->
    case chryso_slot_fleet:admit({reclaim, K}, M) of
        {ok, _, Events} -> poison_tally(M, run(M, Events), Count, Bad, R);
        {error, _} -> {M, Count, Bad, R}
    end;
poison_step({root_stopped, K}, _Budget, M, Count, Bad, R) ->
    G = chryso_slot_life:generation(chryso_slot_fleet:life(K, M)),
    Obs = obs(K, #{state => stopped, slot_generation => G}, dormant, fence()),
    poison_tally(M, run(M, [Obs]), Count, Bad, R);
poison_step({pardon, W}, _Budget, M, Count, Bad, R) ->
    {ok, pardoned, Events} = chryso_slot_fleet:admit({pardon, {w, W}}, M),
    {run(M, Events), maps:remove(W, Count), Bad, R}.

%% The property's own count: a slot that moved into quarantined counts once
%% for the workload that owns it.
poison_tally(M0, M1, Count, Bad, R) ->
    Hit = [
        W
     || K := L <- chryso_slot_fleet:slots(M1),
        chryso_slot_life:phase(L) =:= quarantined,
        chryso_slot_life:phase(chryso_slot_fleet:life(K, M0)) =/= quarantined,
        {w, W} <- [chryso_slot_life:owner(L)]
    ],
    {M1, lists:foldl(fun(W, C) -> C#{W => maps:get(W, C, 0) + 1} end, Count, Hit), Bad, R}.

fence() -> #{root_generation => 1, seq => erlang:unique_integer([positive, monotonic])}.

%% --- R1: adoption -----------------------------------------------------------------

%% A first snapshot of every slot: Root's row and the identity's last
%% commit, with workloads drawn from a small set so two slots often name one.
adoption_slot(K) ->
    ?LET(
        {State, RowGen, Identity},
        {
            oneof([unset, live, stopped, quarantined, gone]),
            range(0, 3),
            oneof([
                none, ?LET({G, W}, {range(1, 3), range(0, 2)}, #{generation => G, workload => W})
            ])
        },
        #{
            slot => K,
            root => #{state => State, slot_generation => RowGen},
            worker => dormant,
            identity => Identity
        }
    ).

prop_adoption() ->
    ?FORALL(
        Facts,
        [adoption_slot(K) || K <- lists:seq(0, 3)],
        begin
            M0 = fleet(unlimited),
            M1 = chryso_slot_fleet:observe(#{slots => Facts, fence => fence()}, M0),
            {Effects, M2} = chryso_slot_fleet:plan(M1),
            Owners = #{K => chryso_slot_life:owner(L) || K := L <- chryso_slot_fleet:slots(M2)},
            %% The independent reading: a slot may be adopted when Root shows
            %% its identity's commit live or quarantined; a workload goes to
            %% the lowest such slot.
            Adoptable = lists:sort([
                {K, W}
             || #{slot := K, identity := #{generation := G, workload := W}, root := Row} <- Facts,
                maps:get(slot_generation, Row) =:= G,
                lists:member(maps:get(state, Row), [live, quarantined])
            ]),
            Want = lists:foldl(
                fun({K, W}, Acc) ->
                    case lists:member(W, maps:values(Acc)) of
                        true -> Acc;
                        false -> Acc#{K => W}
                    end
                end,
                #{},
                Adoptable
            ),
            Got = #{K => W || K := W <- Owners, W =/= none},
            LiveRows = [
                K
             || #{slot := K, root := #{state := live}} <- Facts
            ],
            Blind = [E || {commit, K, _, _, _} = E <- Effects, lists:member(K, LiveRows)],
            aggregate(
                [{adopted, map_size(Want)}],
                ?WHENFAIL(
                    io:format("want ~p~ngot ~p~nblind ~p~n", [Want, Got, Blind]),
                    Got =:= Want andalso Blind =:= []
                )
            )
        end
    ).
