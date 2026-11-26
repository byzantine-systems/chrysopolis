-module(prop_waves).
-moduledoc """
Laws of `chryso_waves`, over runs of the toy replica controller and
`chryso_lifecycle` behind gates (`gate_reconciler`) the run opens and shuts:

- **gating**: no wave emits at a step after which an earlier wave is not
  ready;
- **an open gate is transparent**: a wave behind a gate that stays open
  decides as it would alone;
- **a closed gate holds everything**: behind a gate that stays shut, a wave
  emits nothing and only absorbs its inputs;
- **opening releases the plan of now**: the step that opens a gate emits
  exactly what the held wave plans from its model at that moment;
- **a monoid**: `waves(A ++ B)` decides as `waves([waves(A) | B])`, tags
  nested, and a single wave decides as its reconciler;
- **lifted table**: every step is a move the waves' tables allow;
- **init** accepts exactly a non-empty list of waves each of whose own
  `init/1` accepts its params.

| Planted defect | Caught by |
|---|---|
| a refused child skipped by `init/1` | prop_init_accepts_exactly_the_valid |
| a wave gated by the one before it only | prop_no_wave_emits_behind_one_not_ready |
| a gated wave planned and its effects dropped | prop_a_closed_gate_holds_everything |
| a gated wave no longer due, so opening releases nothing | prop_opening_releases_the_plan_of_now |
| a waves' readiness read off its flattened keys | prop_waves_nest_as_a_monoid |
| the wave after a gate always open | prop_no_wave_emits_behind_one_not_ready, prop_a_closed_gate_holds_everything |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_no_wave_emits_behind_one_not_ready/0,
    prop_an_open_gate_is_transparent/0,
    prop_a_closed_gate_holds_everything/0,
    prop_opening_releases_the_plan_of_now/0,
    prop_waves_nest_as_a_monoid/0,
    prop_a_single_wave_is_its_reconciler/0,
    prop_every_step_is_a_lifted_row/0,
    prop_init_accepts_exactly_the_valid/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% Two gates, then the lifecycle: either gate shut holds it.
prop_no_wave_emits_behind_one_not_ready() ->
    ?FORALL(
        {P, Inputs},
        two_gates(),
        begin
            Mods = [gate_reconciler, gate_reconciler, chryso_lifecycle],
            {_, Steps} = run(
                #{
                    waves => [
                        {gate_reconciler, #{ready => true}},
                        {gate_reconciler, #{ready => true}},
                        {chryso_lifecycle, P}
                    ]
                },
                Inputs
            ),
            Wrong = [
                {N, I}
             || {N, {_, Effects, After}} <- lists:enumerate(Steps),
                {I, _} <- Effects,
                J <- lists:seq(1, I - 1),
                not chryso_reconciler:ready(lists:nth(J, Mods), chryso_waves:wave(J, After))
            ],
            Emitted = [x || {_, E, _} <- Steps, {3, _} <- E] =/= [],
            collect(
                Emitted, ?WHENFAIL(io:format("emitted behind a gate: ~p~n", [Wrong]), Wrong =:= [])
            )
        end
    ).

prop_an_open_gate_is_transparent() ->
    ?FORALL(
        {P, Own},
        lifecycle_case(),
        begin
            {Alone, AloneEffects} = alone(chryso_lifecycle, P, Own),
            {W, Steps} = run(
                #{waves => [{gate_reconciler, #{ready => true}}, {chryso_lifecycle, P}]},
                [wrap(2, I) || I <- Own]
            ),
            equals(
                {chryso_waves:wave(2, W), [E || {_, Es, _} <- Steps, {2, E} <- Es]},
                {Alone, AloneEffects}
            )
        end
    ).

%% Behind a shut gate the lifecycle only absorbs: its model is the fold of
%% observe and event, with no plan.
prop_a_closed_gate_holds_everything() ->
    ?FORALL(
        {P, Own},
        lifecycle_case(),
        begin
            {ok, M0} = chryso_lifecycle:init(P),
            Absorbed = lists:foldl(
                fun
                    ({observed, O}, M) -> chryso_lifecycle:observe(O, M);
                    (Ev, M) -> chryso_lifecycle:event(Ev, M)
                end,
                M0,
                Own
            ),
            {W, Steps} = run(
                #{waves => [{gate_reconciler, #{ready => false}}, {chryso_lifecycle, P}]},
                [wrap(2, I) || I <- Own]
            ),
            equals(
                {chryso_waves:wave(2, W), lists:append([E || {_, E, _} <- Steps])},
                {Absorbed, []}
            )
        end
    ).

%% Shut for a prefix, then opened: that step emits what the lifecycle plans
%% from its model just before it.
prop_opening_releases_the_plan_of_now() ->
    ?FORALL(
        {P, Own, Cut},
        ?LET({P0, O}, lifecycle_case(), {P0, O, integer(0, length(O))}),
        begin
            {Before, After} = lists:split(Cut, Own),
            Spec = #{waves => [{gate_reconciler, #{ready => false}}, {chryso_lifecycle, P}]},
            {Held, _} = run(Spec, [wrap(2, I) || I <- Before]),
            {Expected, _} = chryso_lifecycle:plan(chryso_waves:wave(2, Held)),
            {_, [{_, Released, _} | _]} = run_from(Held, [
                {to, 1, {set, true}} | [wrap(2, I) || I <- After]
            ]),
            collect(Expected =/= [], equals(Released, [{2, E} || E <- Expected]))
        end
    ).

%% [gate, lifecycle, toy] against [waves([gate, lifecycle]), toy].
prop_waves_nest_as_a_monoid() ->
    ?FORALL(
        {PL, PT, Inputs},
        three_waves(),
        begin
            Gate = {gate_reconciler, #{ready => true}},
            Flat = #{waves => [Gate, {chryso_lifecycle, PL}, {toy_reconciler, PT}]},
            Nested = #{
                waves => [
                    {chryso_waves, #{waves => [Gate, {chryso_lifecycle, PL}]}}, {toy_reconciler, PT}
                ]
            },
            {FW, FSteps} = run(Flat, Inputs),
            {NW, NSteps} = run(Nested, [nest(I) || I <- Inputs]),
            Relabelled = [[unnest(E) || E <- Es] || {_, Es, _} <- NSteps],
            Models = fun(W, Get) -> [Get(I, W) || I <- [1, 2, 3]] end,
            Inner = chryso_waves:wave(1, NW),
            equals(
                {
                    Models(NW, fun
                        (3, W) -> chryso_waves:wave(2, W);
                        (I, _) -> chryso_waves:wave(I, Inner)
                    end),
                    Relabelled
                },
                {Models(FW, fun chryso_waves:wave/2), [Es || {_, Es, _} <- FSteps]}
            )
        end
    ).

prop_a_single_wave_is_its_reconciler() ->
    ?FORALL(
        {P, Own},
        lifecycle_case(),
        begin
            {Alone, AloneEffects} = alone(chryso_lifecycle, P, Own),
            {W, Steps} = run(#{waves => [{chryso_lifecycle, P}]}, [wrap(1, I) || I <- Own]),
            equals(
                {chryso_waves:wave(1, W), [E || {_, Es, _} <- Steps, {1, E} <- Es]},
                {Alone, AloneEffects}
            )
        end
    ).

prop_every_step_is_a_lifted_row() ->
    ?FORALL(
        {PL, PT, Inputs},
        three_waves(),
        begin
            Lifted = prop_reconciler:lifted_rows([gate_reconciler, chryso_lifecycle, toy_reconciler]),
            Spec = #{
                waves => [
                    {gate_reconciler, #{ready => true}},
                    {chryso_lifecycle, PL},
                    {toy_reconciler, PT}
                ]
            },
            {ok, W0} = chryso_waves:init(Spec),
            {_, Wrong} = lists:foldl(
                fun(In, {W, Acc}) ->
                    {_, _, W1} = chryso_reconciler:step(chryso_waves, In, W),
                    Row = {chryso_waves:phase(W), chryso_waves:kind(In), chryso_waves:phase(W1)},
                    {W1,
                        case lists:member(Row, Lifted) of
                            true -> Acc;
                            false -> [{In, Row} | Acc]
                        end}
                end,
                {W0, []},
                Inputs
            ),
            ?WHENFAIL(io:format("not lifted: ~p~n", [Wrong]), Wrong =:= [])
        end
    ).

%% Waves are valid when there is at least one, each a module and its params,
%% and each wave's own `init/1` accepts its params.
prop_init_accepts_exactly_the_valid() ->
    ?FORALL(
        Spec,
        frequency([
            {6, ?LET(Ws, non_empty(list(wave())), #{waves => Ws})},
            {1, oneof([#{waves => []}, #{waves => not_a_list}, #{}, not_a_map])}
        ]),
        begin
            Valid =
                case Spec of
                    #{waves := [_ | _] = Ws} -> lists:all(fun wave_valid/1, Ws);
                    _ -> false
                end,
            Accepted =
                case chryso_waves:init(Spec) of
                    {ok, _} -> true;
                    {error, {bad_config, _}} -> false
                end,
            collect(Valid, equals(Accepted, Valid))
        end
    ).

wave_valid({Mod, P}) when is_atom(Mod) -> element(1, Mod:init(P)) =:= ok;
wave_valid(_) -> false.

wave() ->
    frequency([
        {3, ?LET(R, boolean(), {gate_reconciler, #{ready => R}})},
        {3, ?LET(P, prop_reconciler:params(lifecycle), {chryso_lifecycle, P})},
        {1, {gate_reconciler, oneof([#{}, #{ready => 'maybe'}])}},
        {1, oneof([{"gate_reconciler", #{}}, gate_reconciler])}
    ]).

%% --- cases ------------------------------------------------------------------

%% The lifecycle's params and the inputs one of its runs was fed.
lifecycle_case() ->
    ?LET(
        {lifecycle, P, Plan},
        prop_reconciler:case_of(lifecycle),
        {P, [I || #{input := I} <- element(2, prop_reconciler:run(lifecycle, P, Plan))]}
    ).

%% The lifecycle's inputs to wave 3, with both gates (waves 1 and 2) opened
%% and shut at random points.
two_gates() ->
    ?LET(
        {{P, Own}, Flips},
        {lifecycle_case(), list({nat(), integer(1, 2), boolean()})},
        {P, flip([wrap(3, I) || I <- Own], Flips)}
    ).

%% A fleet run of the toy and the lifecycle, the lifecycle sent to wave 2
%% and the toy to wave 3, with the gate (wave 1) flipped at random. A
%% broadcast tick goes to each wave in turn: one outer broadcast cannot
%% reach an inner waves and a leaf in the shapes each expects.
three_waves() ->
    ?LET(
        {{fleet, Params, Plan}, Flips},
        {prop_reconciler:case_of(fleet), list({nat(), oneof([1]), boolean()})},
        begin
            #{children := #{toy := {_, PT}, lifecycle := {_, PL}}} = Params,
            Inputs = [I || #{input := I} <- element(2, prop_reconciler:run(fleet, Params, Plan))],
            {PL, PT, flip(lists:flatmap(fun to_index/1, Inputs), Flips)}
        end
    ).

flip(Inputs, Flips) ->
    lists:foldl(
        fun({At, Gate, R}, Acc) ->
            {L, Rest} = lists:split(At rem (length(Acc) + 1), Acc),
            L ++ [{to, Gate, {set, R}} | Rest]
        end,
        Inputs,
        Flips
    ).

to_index({observed, Obs}) ->
    [{observed, #{index(K) => O || K := O <- Obs}}];
to_index({to, K, Ev}) ->
    [{to, index(K), Ev}];
to_index({all, Ev}) ->
    [{to, 2, Ev}, {to, 3, Ev}].

index(lifecycle) -> 2;
index(toy) -> 3.

%% Flat inputs to [waves([gate, lifecycle]), toy].
nest({observed, Obs}) ->
    Inner = maps:with([1, 2], Obs),
    Outer = #{2 => O || 3 := O <- Obs},
    {observed,
        case map_size(Inner) of
            0 -> Outer;
            _ -> Outer#{1 => Inner}
        end};
nest({to, 3, Ev}) ->
    {to, 2, Ev};
nest({to, I, Ev}) ->
    {to, 1, {to, I, Ev}}.

unnest({1, {I, E}}) -> {I, E};
unnest({2, E}) -> {3, E}.

wrap(I, {observed, O}) -> {observed, #{I => O}};
wrap(I, Ev) -> {to, I, Ev}.

%% --- running ----------------------------------------------------------------

run(Spec, Inputs) ->
    {ok, W0} = chryso_waves:init(Spec),
    run_from(W0, Inputs).

run_from(W0, Inputs) ->
    {W, Steps} = lists:foldl(
        fun(In, {W, Acc}) ->
            {Wake, E, W1} = chryso_reconciler:step(chryso_waves, In, W),
            {W1, [{Wake, E, W1} | Acc]}
        end,
        {W0, []},
        Inputs
    ),
    {W, lists:reverse(Steps)}.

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
