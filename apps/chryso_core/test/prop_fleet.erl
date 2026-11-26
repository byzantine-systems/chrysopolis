-module(prop_fleet).
-moduledoc """
Laws of `chryso_fleet`, over runs of a fleet of the toy replica controller
and `chryso_lifecycle` (`prop_reconciler`'s fleet instance):

- **independence**: each child decides in the fleet exactly what it decides
  alone on its own inputs (its part of each read, its events, the
  broadcasts), effect for effect, ending in the same model;
- **lifted table**: every fleet step is a move its children's tables allow,
  each touched child moving along its own row and the rest keeping theirs;
- **wake**: the fleet's next time is the least child's, its blocked reasons
  the union of theirs, and it waits when any child does;
- **phase**: `in_flight` exactly when some child is;
- **summary**: ready, not ready and unknown children add up to the total,
  and a child counts ready exactly when every one of its keys is;
- **a fleet of one** decides what its child decides, tagged;
- **nesting**: a fleet inside a fleet decides what the flat fleet decides,
  with each effect's tags nested;
- **init** accepts exactly a non-empty set of children each of whose own
  `init/1` accepts its params.

The runs always hold the same two children; a fleet of one and a fleet
nested in a fleet cover other shapes.

| Planted defect | Caught by |
|---|---|
| a refused child skipped by `init/1` | prop_init_accepts_exactly_the_valid |
| no child plans while a sibling is in flight | prop_each_child_decides_as_it_would_alone |
| a broadcast reaching only the first child | prop_each_child_decides_as_it_would_alone |
| the wake taken from the first child | prop_the_wake_is_the_earliest_childs |
| the phase taken from the first child | prop_in_flight_when_any_child_is |
| a child neither ready nor failing counted ready | prop_the_summary_counts_every_child |
| a leaf with no keys counted ready (in `chryso_reconciler:ready/2`) | prop_the_summary_counts_every_child |
| effects of one child tagged with another's key | prop_each_child_decides_as_it_would_alone (a fleet of one has a single key, so a wrong tag cannot show there) |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_each_child_decides_as_it_would_alone/0,
    prop_every_step_is_a_lifted_row/0,
    prop_the_wake_is_the_earliest_childs/0,
    prop_in_flight_when_any_child_is/0,
    prop_the_summary_counts_every_child/0,
    prop_a_fleet_of_one_is_its_child/0,
    prop_a_nested_fleet_is_the_flat_fleet/0,
    prop_init_accepts_exactly_the_valid/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CHILDREN, [{toy, toy_reconciler}, {lifecycle, chryso_lifecycle}]).

prop_each_child_decides_as_it_would_alone() ->
    ?FORALL(
        {Params, Inputs},
        fleet_case(),
        begin
            {Fleet, Steps} = fleet_run(Params, Inputs),
            Wrong = [
                K
             || {K, Mod} <- ?CHILDREN,
                begin
                    {_, P} = maps:get(K, maps:get(children, Params)),
                    {Alone, AloneEffects} = alone(Mod, P, [I || In <- Inputs, I <- project(K, In)]),
                    InFleet = [E || {Effects, _} <- Steps, {K1, E} <- Effects, K1 =:= K],
                    {chryso_fleet:child(K, Fleet), InFleet} =/= {Alone, AloneEffects}
                end
            ],
            collect(
                length(Inputs) div 10 * 10,
                ?WHENFAIL(io:format("differs: ~p~n", [Wrong]), Wrong =:= [])
            )
        end
    ).

prop_every_step_is_a_lifted_row() ->
    ?FORALL(
        {Params, Inputs},
        fleet_case(),
        begin
            Lifted = prop_reconciler:lifted_rows([Mod || {_, Mod} <- ?CHILDREN]),
            {ok, F0} = chryso_fleet:init(Params),
            {_, Wrong} = lists:foldl(
                fun(In, {F, Acc}) ->
                    {_, _, F1} = chryso_reconciler:step(chryso_fleet, In, F),
                    Row = {chryso_fleet:phase(F), chryso_fleet:kind(In), chryso_fleet:phase(F1)},
                    {F1,
                        case lists:member(Row, Lifted) of
                            true -> Acc;
                            false -> [{In, Row} | Acc]
                        end}
                end,
                {F0, []},
                Inputs
            ),
            ?WHENFAIL(io:format("not lifted: ~p~n", [Wrong]), Wrong =:= [])
        end
    ).

prop_the_wake_is_the_earliest_childs() ->
    ?FORALL(
        {Params, Inputs},
        fleet_case(),
        begin
            {Fleet, _} = fleet_run(Params, Inputs),
            #{wake := W} = chryso_fleet:report(Fleet),
            Childs = [
                Mod:report(chryso_fleet:child(K, Fleet))
             || {K, Mod} <- ?CHILDREN
            ],
            Views = [chryso_wake:view(CW) || #{wake := CW} <- Childs],
            Times = [
                T
             || CW <- [CW || #{wake := CW} <- Childs], T <- [chryso_wake:next(CW)], T =/= none
            ],
            Next =
                case Times of
                    [] -> none;
                    _ -> lists:min(Times)
                end,
            #{blocked := Blocked, wait := Wait} = chryso_wake:view(W),
            Expected = {
                Next,
                lists:usort(lists:append([B || #{blocked := B} <- Views])),
                lists:any(fun(#{wait := X}) -> X end, Views)
            },
            collect(
                Next =/= none, equals({chryso_wake:next(W), lists:usort(Blocked), Wait}, Expected)
            )
        end
    ).

prop_in_flight_when_any_child_is() ->
    ?FORALL(
        {Params, Inputs},
        fleet_case(),
        begin
            {Fleet, _} = fleet_run(Params, Inputs),
            Any = lists:any(
                fun({K, Mod}) -> Mod:phase(chryso_fleet:child(K, Fleet)) =:= in_flight end,
                ?CHILDREN
            ),
            Phase = chryso_fleet:phase(Fleet),
            collect(Phase, equals(Phase =:= in_flight, Any))
        end
    ).

prop_the_summary_counts_every_child() ->
    ?FORALL(
        {Params, Inputs},
        fleet_case(),
        begin
            {Fleet, _} = fleet_run(Params, Inputs),
            Classes = [
                class([chryso_cond:status(ready, C) || C <- maps:values(Cs)])
             || {K, Mod} <- ?CHILDREN,
                #{conditions := Cs} <- [Mod:report(chryso_fleet:child(K, Fleet))]
            ],
            Expected = #{
                total => length(Classes),
                ready => length([x || ready <- Classes]),
                not_ready => length([x || not_ready <- Classes]),
                unknown => length([x || unknown <- Classes])
            },
            collect(lists:sort(Classes), equals(chryso_fleet:summary(Fleet), Expected))
        end
    ).

%% The lifecycle alone, and as the one child of a fleet.
prop_a_fleet_of_one_is_its_child() ->
    ?FORALL(
        {Params, Inputs},
        fleet_case(),
        begin
            {_, P} = maps:get(lifecycle, maps:get(children, Params)),
            Own = [I || In <- Inputs, I <- project(lifecycle, In)],
            {Alone, AloneEffects} = alone(chryso_lifecycle, P, Own),
            One = #{children => #{lifecycle => {chryso_lifecycle, P}}},
            Wrapped = [wrap(lifecycle, I) || I <- Own],
            {Fleet, Steps} = fleet_run(One, Wrapped),
            Tagged = [E || {Effects, _} <- Steps, E <- Effects],
            equals(
                {chryso_fleet:child(lifecycle, Fleet), Tagged},
                {Alone, [{lifecycle, E} || E <- AloneEffects]}
            )
        end
    ).

%% The flat fleet's inputs, each sent through an outer fleet to one inner
%% fleet holding the same children.
prop_a_nested_fleet_is_the_flat_fleet() ->
    ?FORALL(
        {Params, Inputs},
        fleet_case(),
        begin
            {Flat, FlatSteps} = fleet_run(Params, Inputs),
            Outer = #{children => #{inner => {chryso_fleet, Params}}},
            {Nested, NestedSteps} = fleet_run(Outer, [wrap(inner, I) || I <- Inputs]),
            Unnested = [[E || {inner, E} <- Effects] || {Effects, _} <- NestedSteps],
            equals(
                {chryso_fleet:child(inner, Nested), Unnested},
                {Flat, [Effects || {Effects, _} <- FlatSteps]}
            )
        end
    ).

%% A fleet is valid when it names at least one child, each a module and its
%% params, and each child's own `init/1` accepts its params.
prop_init_accepts_exactly_the_valid() ->
    ?FORALL(
        Spec,
        fleet_spec(),
        begin
            Valid =
                case Spec of
                    #{children := Cs} when is_map(Cs), map_size(Cs) > 0 ->
                        lists:all(fun child_valid/1, maps:values(Cs));
                    _ ->
                        false
                end,
            Accepted =
                case chryso_fleet:init(Spec) of
                    {ok, _} -> true;
                    {error, {bad_config, _}} -> false
                end,
            collect(Valid, equals(Accepted, Valid))
        end
    ).

child_valid({Mod, P}) when is_atom(Mod) ->
    element(1, Mod:init(P)) =:= ok;
child_valid(_) ->
    false.

%% Valid and invalid children, and malformed specs.
fleet_spec() ->
    frequency([
        {6,
            ?LET(Cs, non_empty(list({oneof([a, b, c, 1]), child()})), #{
                children => maps:from_list(Cs)
            })},
        {1, #{children => #{}}},
        {1, oneof([#{}, #{children => not_a_map}, not_a_map])}
    ]).

child() ->
    frequency([
        {4, ?LET(P, prop_reconciler:params(toy), {toy_reconciler, P})},
        {4, ?LET(P, prop_reconciler:params(lifecycle), {chryso_lifecycle, P})},
        {1, {toy_reconciler, oneof([#{}, #{period_ms => 0, deadline_ms => 5}])}},
        {1, ?LET(P, prop_reconciler:params(lifecycle), {chryso_lifecycle, P#{drivers := []}})},
        {1, oneof([{"toy_reconciler", #{}}, toy_reconciler, {toy_reconciler}])}
    ]).

%% A child by its keys' `ready`: no keys or an unknown one is unknown, any
%% false is not ready, all true is ready.
class([]) ->
    unknown;
class(Statuses) ->
    case {lists:member(false, Statuses), lists:all(fun(S) -> S =:= true end, Statuses)} of
        {true, _} -> not_ready;
        {false, true} -> ready;
        {false, false} -> unknown
    end.

%% --- helpers ----------------------------------------------------------------

%% Params and the inputs a fleet run was fed, replies aimed at live refs.
%% Sometimes one child gets no input at all, so a child that never planned
%% (the lifecycle then reports no keys, the toy keys with no `ready`) is
%% part of the domain.
fleet_case() ->
    ?LET(
        {{fleet, Params, Plan}, Quiet},
        {prop_reconciler:case_of(fleet), frequency([{4, none}, {1, toy}, {1, lifecycle}])},
        begin
            Inputs = [I || #{input := I} <- element(2, prop_reconciler:run(fleet, Params, Plan))],
            {Params, [I || I <- Inputs, Quiet =:= none orelse project(Quiet, I) =:= []]}
        end
    ).

fleet_run(Params, Inputs) ->
    {ok, F0} = chryso_fleet:init(Params),
    {F, Steps} = lists:foldl(
        fun(In, {F, Acc}) ->
            {W, E, F1} = chryso_reconciler:step(chryso_fleet, In, F),
            {F1, [{E, W} | Acc]}
        end,
        {F0, []},
        Inputs
    ),
    {F, lists:reverse(Steps)}.

alone(Mod, P, Inputs) ->
    {ok, M0} = Mod:init(P),
    lists:foldl(
        fun(In, {M, Acc}) ->
            {_, E, M1} = chryso_reconciler:step(Mod, In, M),
            {M1, Acc ++ E}
        end,
        {M0, []},
        Inputs
    ).

%% What child K is fed of one fleet input.
project(K, {observed, Obs}) ->
    case Obs of
        #{K := O} -> [{observed, O}];
        #{} -> []
    end;
project(K, {to, K, Ev}) ->
    [Ev];
project(_K, {to, _, _}) ->
    [];
project(_K, {all, Ev}) ->
    [Ev].

%% A child's input sent through a fleet to key K.
wrap(K, {observed, O}) -> {observed, #{K => O}};
wrap(K, Ev) -> {to, K, Ev}.
