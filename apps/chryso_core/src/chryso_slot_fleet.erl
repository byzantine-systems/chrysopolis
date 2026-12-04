-module(chryso_slot_fleet).
-moduledoc """
The pool's slot lifecycles under one controller (B6.8): a
`chryso_reconciler` callback module holding one `chryso_slot_life` per
slot of the layout. Every input that names a slot goes to that slot alone,
and a snapshot goes to each slot as its own part, so the fleet is a keyed
product: a slot decides here exactly what it decides alone.

What a product cannot hold is decided in `admit/2`, from the slots' own
states, so the fleet keeps no second copy that could disagree with them:

- placement (L8): `{assign, Workload, Class}` goes to the lowest unassigned
  slot of that class; an identical repeat for a placed workload is `ok`
  and changes nothing, and a workload placed on another class is a
  `conflict`. No free slot is `no_slot`.
- ownership (L4): a workload owns at most one slot, read from the slots.
- the disruption budget: `{release, Workload}` is admitted only while
  `chryso_budget:allowed/5` (over the ready, draining and stopping slots)
  leaves room, so `draining + stopping` never exceeds the cap (law G2).
- `{drain_complete, K, G}` (from the dispatcher) reaches only a slot that is
  draining at `G`.
  Two releases can therefore depend on their order, which is the one way
  slots are coupled (law L2's witness pair).
- `{reclaim, K}` reaches only a quarantined slot.
- `{hung, K, G}` (from the pool operator) reaches only a slot ready at `G`.
- the poison budget (law P1): a workload whose slots were quarantined
  `poison_budget` times is refused `poisoned` by `assign` until
  `{pardon, Workload}`, so one bad assignment cannot quarantine every slot
  in turn. The tally counts the fleet's own moves into `quarantined`.
- adoption (law R1): a fleet starts with every slot unassigned. Its first
  readable snapshot tells each slot the workload its identity names, when
  Root's row shows that commit live or quarantined (a stopped slot's
  identity is history: the workload may have moved since). A workload named
  by two slots is adopted by the lower only, so ownership stays unique
  (L4).

| Input | Goes to |
|---|---|
| `{observed, #{read, slots, fence} \\| #{read, unreadable}}` | each slot: its Root row and page facts, and Root's fence |
| `{tick, Now}` | every slot |
| `{to, K, Input}` | slot `K` (an answer, a deadline, an admitted intent) |

Laws (`prop_slot_fleet`), each with the planted defect that breaks it:

- L2: inputs to different slots commute: any interleaving of per-slot
  traces gives the same `view/1` (a slot's step reading a sibling); two
  releases under a budget of one do not, and are kept as the witness
- L4: no workload owns two slots (an assign admitted for a placed workload)
- L8: an assign goes to the lowest unassigned slot of its class (the
  highest taken instead)
- P1: no workload is placed again once its slots were quarantined
  `poison_budget` times, until pardoned (the tally never consulted)
- R1: after adoption no workload owns two slots, and every adopted slot's
  owner is the workload its identity named at the generation Root shows
  live or quarantined (a stopped slot adopted)
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([slots/1, life/2, owners/1, ready_routes/1, view/1]).
-export_type([model/0, params/0]).

-doc """
The fleet's settings: each slot's class (slot 0 first), the per-slot
lifecycle config and the disruption budgets.
""".
-type params() :: #{
    classes := [non_neg_integer()],
    life := chryso_slot_life:config(),
    budgets := [map()],
    %% Quarantines of one workload's slots before it is refused (default 2).
    poison_budget => pos_integer() | infinity
}.

-doc "The fleet.".
-opaque model() :: #{
    classes := #{non_neg_integer() => non_neg_integer()},
    slots := #{non_neg_integer() => chryso_slot_life:life()},
    budgets := chryso_budget:budgets(),
    now := non_neg_integer(),
    unreadable := boolean(),
    adopted := boolean(),
    poison := #{term() => non_neg_integer()},
    poison_budget := pos_integer() | infinity
}.

-doc "Build the fleet from validated params.".
-spec init(term()) -> {ok, model()} | {error, {bad_config, atom()}}.
init(#{classes := Classes, life := Life, budgets := Budgets} = Params) when
    is_list(Classes), Classes =/= []
->
    case chryso_budget:new(Budgets) of
        {ok, B} ->
            Slots =
                #{K => chryso_slot_life:new(K, Life, 0) || {K, _} <- lists:enumerate(0, Classes)},
            {ok, #{
                classes => maps:from_list(lists:enumerate(0, Classes)),
                slots => Slots,
                budgets => B,
                now => 0,
                unreadable => true,
                adopted => false,
                poison => #{},
                poison_budget => maps:get(poison_budget, Params, 2)
            }};
        {error, _} ->
            {error, {bad_config, budgets}}
    end;
init(_) ->
    {error, {bad_config, classes}}.

-doc "Absorb a snapshot: each slot gets its own part.".
-spec observe(term(), model()) -> model().
observe(#{slots := Facts, fence := Fence} = Snapshot, #{adopted := false} = M) when
    is_list(Facts), Fence =/= none
->
    %% The first snapshot with Root's page read: adopt, then observe.
    observe(Snapshot, adopt(Facts, M#{adopted := true}));
observe(#{slots := Facts, fence := Fence}, #{slots := Slots} = M) when is_list(Facts) ->
    Parts = maps:from_list([{K, F} || #{slot := K} = F <- Facts]),
    Slots1 = maps:map(
        fun(K, Life) ->
            case Parts of
                #{K := #{root := Root, worker := Worker}} ->
                    feed({observed, #{root => Root, worker => Worker, fence => Fence}}, Life);
                #{} ->
                    %% A snapshot names every slot; one that does not leaves
                    %% the slot as it was, so a snapshot of one slot is that
                    %% slot's input alone.
                    Life
            end
        end,
        Slots
    ),
    tally(Slots, M#{slots := Slots1, unreadable := false});
observe(_Unreadable, #{slots := Slots} = M) ->
    Unknown = {observed, #{root => unknown, worker => unknown, fence => none}},
    M#{slots := maps:map(fun(_, L) -> feed(Unknown, L) end, Slots), unreadable := true}.

%% Each slot whose identity names a commit Root shows live or quarantined
%% is told its workload, lowest slot first, each workload once.
adopt(Facts, #{slots := Slots} = M) ->
    Named = lists:sort([
        {K, W}
     || #{slot := K, identity := #{generation := G, workload := W}, root := Root} <- Facts,
        is_map_key(K, Slots),
        adoptable(Root, G)
    ]),
    {_, Slots1} = lists:foldl(
        fun({K, W}, {Taken, Acc}) ->
            case sets:is_element(W, Taken) of
                true -> {Taken, Acc};
                false -> {sets:add_element(W, Taken), Acc#{K := feed({adopt, W}, maps:get(K, Acc))}}
            end
        end,
        {sets:new([{version, 2}]), Slots},
        Named
    ),
    M#{slots := Slots1}.

adoptable(#{state := State, slot_generation := G}, G) ->
    State =:= live orelse State =:= quarantined;
adoptable(_Root, _G) ->
    false.

%% Counts each owner whose slot moved into quarantined since Before.
tally(Before, #{slots := After, poison := Poison} = M) ->
    Hit = [
        Owner
     || K := L <- After,
        chryso_slot_life:phase(L) =:= quarantined,
        chryso_slot_life:phase(maps:get(K, Before)) =/= quarantined,
        Owner <- [chryso_slot_life:owner(L)],
        Owner =/= none
    ],
    M#{poison := lists:foldl(fun(W, P) -> P#{W => maps:get(W, P, 0) + 1} end, Poison, Hit)}.

-doc "Absorb a tick or an input for one slot.".
-spec event(term(), model()) -> model().
event({tick, Now}, #{slots := Slots, now := Then} = M) ->
    tally(Slots, M#{
        slots := maps:map(fun(_, L) -> feed({tick, Now}, L) end, Slots), now := max(Now, Then)
    });
event({to, K, Input}, #{slots := Slots} = M) ->
    case Slots of
        #{K := L} -> tally(Slots, M#{slots := Slots#{K := feed(Input, L)}});
        #{} -> M
    end;
event({pardon, W}, #{poison := Poison} = M) ->
    M#{poison := maps:remove(W, Poison)};
event(_Other, M) ->
    M.

%% Absorbing never plans: the effects come from plan/1 alone.
feed(Input, L) ->
    chryso_slot_life:absorb(Input, L).

-doc """
The effects every slot calls for now, slot 0 first. A slot that planned a
command in its last step has it out already and plans nothing more.
""".
-spec plan(model()) -> {[term()], model()}.
plan(#{slots := Slots} = M) ->
    {Effects, Slots1} = lists:foldl(
        fun(K, {Acc, S}) ->
            #{K := L} = S,
            {E, L1} = chryso_slot_life:plan(L),
            {Acc ++ E, S#{K := L1}}
        end,
        {[], Slots},
        lists:sort(maps:keys(Slots))
    ),
    {Effects, M#{slots := Slots1}}.

-doc "Each slot's `ready` condition, and when to run next.".
-spec report(model()) -> #{conditions := map(), wake := chryso_wake:wake()}.
report(#{slots := Slots, now := Now} = M) ->
    Conds =
        #{
            K => ready_cond(L, Now)
         || K := L <- Slots
        },
    #{conditions => Conds, wake => wake(M)}.

ready_cond(L, Now) ->
    {Status, Reason} =
        case chryso_slot_life:phase(L) of
            ready -> {true, ready};
            unassigned -> {false, unassigned};
            gone -> {false, gone};
            P -> {false, P}
        end,
    {_, C} = chryso_cond:set(
        ready, Status, Reason, chryso_slot_life:generation(L), Now, chryso_cond:new()
    ),
    C.

wake(#{slots := Slots} = M) ->
    case phase(M) of
        in_flight ->
            chryso_wake:wait();
        idle ->
            case [At || _ := L <- Slots, At <- [chryso_slot_life:wake(L)], At =/= none] of
                [] -> chryso_wake:converged();
                Ats -> chryso_wake:at(lists:min(Ats), retry)
            end
    end.

-doc "`in_flight` while any slot has a command out.".
-spec phase(model()) -> chryso_reconciler:phase().
phase(#{slots := Slots}) ->
    case [x || _ := L <- Slots, chryso_slot_life:out(L) =/= none] of
        [] -> idle;
        _ -> in_flight
    end.

-doc "The table column of an input.".
-spec kind(term()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({tick, _}) -> tick;
kind({to, _, {assign, _}}) -> intent;
kind({to, _, release}) -> intent;
kind({to, _, reclaim}) -> intent;
kind({pardon, _}) -> intent;
kind({to, _, {drain_complete, _}}) -> intent;
kind({to, _, {hung, _}}) -> intent;
kind({to, _, {deadline, _}}) -> deadline;
kind({to, _, _}) -> reply.

-doc "Every allowed `{Phase, Kind, Phase}` move: any slot may start or end a command.".
-spec transitions() ->
    [{chryso_reconciler:phase(), chryso_reconciler:kind(), chryso_reconciler:phase()}].
transitions() ->
    [
        {From, K, To}
     || From <- [idle, in_flight],
        K <- [observed, tick, intent, reply, deadline],
        To <- [idle, in_flight]
    ].

-doc """
Validate an intent against the slots' own states: placement, ownership,
the disruption budget and reclaim.
""".
-spec admit(term(), model()) -> {ok, term(), [term()]} | {error, atom()}.
admit({assign, Workload, Class}, #{classes := Classes, slots := Slots} = M) ->
    case maps:get(Workload, owners_of(Slots), none) of
        none ->
            case poisoned(Workload, M) of
                true -> {error, poisoned};
                false -> place(Workload, Class, Classes, Slots)
            end;
        K ->
            case maps:get(K, Classes) of
                Class -> {ok, {assigned, K}, []};
                _ -> {error, conflict}
            end
    end;
admit({pardon, Workload}, _M) ->
    {ok, pardoned, [{pardon, Workload}]};
admit({release, Workload}, #{slots := Slots, budgets := Budgets, now := Now}) ->
    case maps:get(Workload, owners_of(Slots), none) of
        none ->
            {error, unknown_workload};
        K ->
            case chryso_slot_life:phase(maps:get(K, Slots)) of
                ready ->
                    Phases = [chryso_slot_life:phase(L) || _ := L <- Slots],
                    Ready = length([x || ready <- Phases]),
                    %% A stopping slot is still being disrupted (law G2).
                    Disrupting = length([x || P <- Phases, P =:= draining orelse P =:= stopping]),
                    Total = Ready + Disrupting,
                    case chryso_budget:allowed(Budgets, Total, Disrupting, 0, Now) of
                        0 -> {error, budget};
                        _ -> {ok, {released, K}, [{to, K, release}]}
                    end;
                _ ->
                    {error, not_ready}
            end
    end;
admit({drain_complete, K, G}, #{slots := Slots}) ->
    %% The dispatcher's word that slot K's drain gate opened at G.
    case Slots of
        #{K := L} ->
            case {chryso_slot_life:phase(L), chryso_slot_life:generation(L)} of
                {draining, G} -> {ok, ok, [{to, K, {drain_complete, G}}]};
                _ -> {error, not_draining}
            end;
        #{} ->
            {error, unknown_slot}
    end;
admit({hung, K, G}, #{slots := Slots}) ->
    %% The operator's word that slot K's worker hangs at G.
    case Slots of
        #{K := L} ->
            case {chryso_slot_life:phase(L), chryso_slot_life:generation(L)} of
                {ready, G} -> {ok, ok, [{to, K, {hung, G}}]};
                _ -> {error, not_ready}
            end;
        #{} ->
            {error, unknown_slot}
    end;
admit({reclaim, K}, #{slots := Slots}) ->
    case Slots of
        #{K := L} ->
            case chryso_slot_life:phase(L) of
                quarantined -> {ok, {reclaimed, K}, [{to, K, reclaim}]};
                _ -> {error, not_quarantined}
            end;
        #{} ->
            {error, unknown_slot}
    end;
admit(_Intent, _Model) ->
    {error, bad_intent}.

%% The lowest unassigned slot of Class (law L8).
place(Workload, Class, Classes, Slots) ->
    Free = [
        K
     || K := C <- Classes,
        C =:= Class,
        chryso_slot_life:phase(maps:get(K, Slots)) =:= unassigned
    ],
    case lists:sort(Free) of
        [] -> {error, no_slot};
        [K | _] -> {ok, {assigned, K}, [{to, K, {assign, Workload}}]}
    end.

%% Whether Workload's slots were quarantined poison_budget times (law P1).
poisoned(_Workload, #{poison_budget := infinity}) ->
    false;
poisoned(Workload, #{poison := Poison, poison_budget := Budget}) ->
    maps:get(Workload, Poison, 0) >= Budget.

-doc "Every slot's lifecycle.".
-spec slots(model()) -> #{non_neg_integer() => chryso_slot_life:life()}.
slots(#{slots := Slots}) -> Slots.

-doc "Slot `K`'s lifecycle.".
-spec life(non_neg_integer(), model()) -> chryso_slot_life:life().
life(K, #{slots := Slots}) -> maps:get(K, Slots).

-doc "Each placed workload and the slot it owns.".
-spec owners(model()) -> #{term() => non_neg_integer()}.
owners(#{slots := Slots}) -> owners_of(Slots).

owners_of(Slots) ->
    maps:from_list([{W, K} || K := L <- Slots, W <- [chryso_slot_life:owner(L)], W =/= none]).

-doc "The slots ready now, as `chryso_route` routes: slot, class, generation.".
-spec ready_routes(model()) -> [chryso_route:route()].
ready_routes(#{slots := Slots, classes := Classes}) ->
    lists:sort([
        #{slot => K, class => maps:get(K, Classes), generation => chryso_slot_life:generation(L)}
     || K := L <- Slots, chryso_slot_life:phase(L) =:= ready
    ]).

-doc "The one observation: every slot's view.".
-spec view(model()) -> #{non_neg_integer() => map()}.
view(#{slots := Slots}) ->
    #{K => chryso_slot_life:view(L) || K := L <- Slots}.
