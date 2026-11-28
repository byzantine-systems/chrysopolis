-module(prop_reconciler).
-moduledoc """
Laws every `chryso_reconciler` callback module obeys, run at each instance
(the toy replica controller, `chryso_lifecycle`, a `chryso_fleet` of both,
so the laws also hold at a product, `chryso_slot_live` against
`prop_slot_live`'s simulated slot, and `chryso_pool_set` against
`prop_pool_set`'s simulated supervisor), drawn per case. Each
instance supplies its params, its actions resolved against the model as it
runs (so replies name live or late references), its observations, and its
intents with which of them are valid.

| Planted defect | Caught by |
|---|---|
| publish on every plan | prop_replanning_is_quiet |
| `observe` counts reads | prop_observe_is_idempotent |
| last read wins instead of the newest | prop_observations_commute |
| a late reply that plans | prop_every_step_follows_the_table |
| a kind missing from the table | prop_every_kind_is_in_the_table |
| a wake at a time already passed | prop_wake_is_never_in_the_past |
| a valid intent refused, or an invalid one admitted | prop_admit_accepts_exactly_the_valid |
| an admitted intent that blocks | prop_admitted_intent_never_blocks |
| a blocked key that drops the requeue | prop_a_blocked_key_keeps_the_timer |
| a reference in the model | prop_models_are_plain_data |
| a recovering driver reads ready (in `chryso_lifecycle`) | prop_lifecycle_ready_is_its_condition |
| an absent `ready` counted as not ready (in `counts/2`) | prop_counts_tally_ready |

`prop_every_move_is_attempted` is the reach claim: every allowed row is
taken, and every forbidden move's `{Phase, Kind}` is attempted, so the
table law also sees inputs aimed at moves it rules out.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_replanning_is_quiet/0,
    prop_observe_is_idempotent/0,
    prop_observations_commute/0,
    prop_every_step_follows_the_table/0,
    prop_every_kind_is_in_the_table/0,
    prop_wake_is_never_in_the_past/0,
    prop_admit_accepts_exactly_the_valid/0,
    prop_admitted_intent_never_blocks/0,
    prop_a_blocked_key_keeps_the_timer/0,
    prop_models_are_plain_data/0,
    prop_lifecycle_ready_is_its_condition/0,
    prop_counts_tally_ready/0,
    prop_every_move_is_attempted/0
]).
%% Shared with prop_decisions, which logs the same instances' runs.
-export([instances/0, case_of/1, run/3, mod/1, lifted_rows/1, params/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).

instances() ->
    [toy, lifecycle, fleet, slot_live, pool_set].

%% --- laws -----------------------------------------------------------------

%% Planning a model that just planned does nothing: no effect, no change.
prop_replanning_is_quiet() ->
    ?FORALL(
        {I, Params, Plan},
        case_(),
        begin
            {M, _} = run(I, Params, Plan),
            Mod = mod(I),
            equal({[], M}, Mod:plan(M))
        end
    ).

prop_observe_is_idempotent() ->
    ?FORALL(
        {{I, Params, Plan}, Pick},
        {case_(), nat()},
        begin
            {M, _} = run(I, Params, Plan),
            Obs = observation(I, Pick, M),
            Mod = mod(I),
            Once = Mod:observe(Obs, M),
            equal(Once, Mod:observe(Obs, Once))
        end
    ).

%% Absorbing a set of reads gives one model, whatever their order and
%% repetition: the controller is level-triggered.
prop_observations_commute() ->
    ?FORALL(
        {{I, Params, Plan}, Picks, Seed},
        {case_(), non_empty(list(nat())), nat()},
        begin
            {M, _} = run(I, Params, Plan),
            Mod = mod(I),
            Reads = [observation(I, P, M) || P <- Picks],
            Fold = fun(Rs) -> lists:foldl(fun(O, Acc) -> Mod:observe(O, Acc) end, M, Rs) end,
            equal(Fold(Reads), Fold(shuffle(Reads ++ Reads, Seed)))
        end
    ).

prop_every_step_follows_the_table() ->
    ?FORALL(
        {I, Params, Plan},
        case_(),
        begin
            {_, Trace} = run(I, Params, Plan),
            Table = (mod(I)):transitions(),
            Wrong = [Row || #{row := Row} <- Trace, not lists:member(Row, Table)],
            aggregate([{I, R} || #{row := R} <- Trace], verdict(Wrong, Trace))
        end
    ).

%% Every kind an input is classed as has rows in the table, so the
%% forbidden moves cover every column.
prop_every_kind_is_in_the_table() ->
    ?FORALL(
        {I, Params, Plan},
        case_(),
        begin
            {_, Trace} = run(I, Params, Plan),
            Kinds = lists:usort([K || {_, K, _} <- (mod(I)):transitions()]),
            Missing = [K || #{row := {_, K, _}} <- Trace, not lists:member(K, Kinds)],
            verdict(Missing, Trace)
        end
    ).

%% A timer is never set for a time the controller has already seen pass.
prop_wake_is_never_in_the_past() ->
    ?FORALL(
        {I, Params, Plan},
        case_(),
        begin
            {_, Trace} = run(I, Params, Plan),
            Wrong = [
                {N, T, Now}
             || {N, #{wake := W, now := Now}} <- number(Trace),
                T <- [chryso_wake:next(W)],
                T =/= none,
                T =< Now
            ],
            verdict(Wrong, Trace)
        end
    ).

%% `admit` accepts exactly the intents the instance calls valid.
prop_admit_accepts_exactly_the_valid() ->
    ?FORALL(
        {{I, Params, Plan}, Intent},
        ?LET({Ii, P, Pl}, case_(), {{Ii, P, Pl}, intent(Ii)}),
        begin
            {M, _} = run(I, Params, Plan),
            Accepted =
                case (mod(I)):admit(Intent, M) of
                    {ok, _, _} -> true;
                    {error, _} -> false
                end,
            aggregate([Accepted], equal(valid_intent(I, Intent, M, Params), Accepted))
        end
    ).

%% The events of an admitted intent, once fed, block nothing that was not
%% blocked before.
prop_admitted_intent_never_blocks() ->
    ?FORALL(
        {{I, Params, Plan}, Intent},
        ?LET({Ii, P, Pl}, case_(), {{Ii, P, Pl}, intent(Ii)}),
        begin
            {M, _} = run(I, Params, Plan),
            Mod = mod(I),
            case Mod:admit(Intent, M) of
                {ok, _, Events} ->
                    Fed = lists:foldl(
                        fun(E, Acc) -> element(2, Mod:plan(Mod:event(E, Acc))) end, M, Events
                    ),
                    equal([], blocked(Mod, Fed) -- blocked(Mod, M));
                {error, _} ->
                    true
            end
        end
    ).

%% A key blocked by an invalid desired count never hides the requeue timer
%% the other key still needs.
prop_a_blocked_key_keeps_the_timer() ->
    ?FORALL(
        {Params, Plan, K},
        ?LET(P, params(toy), {P, plan(toy, P), oneof([a, b])}),
        begin
            {M, _} = run(toy, Params, Plan),
            {_, _, M1} = chryso_reconciler:step(toy_reconciler, {desire, K, -1}, M),
            #{wake := W} = toy_reconciler:report(M1),
            conjunction([
                {blocked, lists:member(bad_count, blocked(toy_reconciler, M1))},
                {timer, chryso_wake:next(W) =/= none}
            ])
        end
    ).

%% The lifecycle publishes two views of each driver: the `{Condition,
%% Reason}` map of `conditions/1` and the `ready` condition of `report/1`.
%% They agree: ready exactly when the condition is `ready`, unknown exactly
%% when it is `unknown`, and `counts/2` counts the same.
prop_lifecycle_ready_is_its_condition() ->
    ?FORALL(
        {lifecycle, Params, Plan},
        %% Some runs never see a page, so every driver reads unknown, and some
        %% want nothing and end on a page whose restarts settled long ago, so
        %% a live driver with budget to spare reads ready. Runs start ten
        %% seconds in, so a restart at Root's time 0 has settled.
        ?LET(
            {{I, P, Pl}, Mode, States},
            {
                case_of(lifecycle),
                frequency([{3, none}, {1, blind}, {1, settled}]),
                vector(4, oneof([live, live, live, stopped, gone]))
            },
            {I, P,
                [{tick, 10000}] ++
                    case Mode of
                        none -> Pl;
                        blind -> [A || A <- Pl, element(1, A) =/= observe];
                        settled -> [A || A <- Pl, element(1, A) =/= want]
                    end ++
                    [{observe, newer, [{S, 100000} || S <- States]} || Mode =:= settled]}
        ),
        begin
            {M, _} = run(lifecycle, Params, Plan),
            #{conditions := Cs} = chryso_lifecycle:report(M),
            Published = chryso_lifecycle:conditions(M),
            Want = fun
                (ready) -> true;
                (unknown) -> unknown;
                (_) -> false
            end,
            Pairs = [
                {C, Want(Condition), chryso_cond:status(ready, maps:get(C, Cs, chryso_cond:new()))}
             || C := {Condition, _Reason} <- Published
            ],
            Wrong = [P || {_, W, G} = P <- Pairs, W =/= G],
            Counts = chryso_reconciler:counts(chryso_lifecycle, M),
            Expected = #{
                total => map_size(Cs),
                ready => length([x || {_, true, _} <- Pairs]),
                not_ready => length([x || {_, false, _} <- Pairs]),
                unknown => length([x || {_, unknown, _} <- Pairs])
            },
            collect(
                lists:sort([W || {_, W, _} <- Pairs]),
                ?WHENFAIL(
                    io:format("disagree: ~p~ncounts ~p~n", [Wrong, Counts]),
                    Wrong =:= [] andalso map_size(Cs) =:= map_size(Published) andalso
                        Counts =:= Expected
                )
            )
        end
    ).

%% `counts/2` tallies the report's keys by `ready`: an absent or unknown
%% `ready` is unknown, never ready or not ready. Some runs are cut short, so
%% a key with no `ready` yet (a toy before its first plan) is in the domain.
prop_counts_tally_ready() ->
    ?FORALL(
        {{I, Params, Plan}, Cut},
        {case_(), oneof([all, 0, 1])},
        begin
            Kept =
                case Cut of
                    all -> Plan;
                    N -> lists:sublist(Plan, N)
                end,
            {M, _} = run(I, Params, Kept),
            Mod = mod(I),
            #{conditions := Cs} = Mod:report(M),
            Statuses = [chryso_cond:status(ready, C) || C <- maps:values(Cs)],
            Tally = fun(P) -> length([x || S <- Statuses, P(S)]) end,
            Expected = #{
                total => length(Statuses),
                ready => Tally(fun(S) -> S =:= true end),
                not_ready => Tally(fun(S) -> S =:= false end),
                unknown => Tally(fun(S) -> S =:= unknown orelse S =:= absent end)
            },
            collect(
                {I, lists:member(absent, Statuses)},
                equals(chryso_reconciler:counts(Mod, M), Expected)
            )
        end
    ).

prop_models_are_plain_data() ->
    ?FORALL(
        {I, Params, Plan},
        case_(),
        begin
            {M, Trace} = run(I, Params, Plan),
            plain(M) andalso lists:all(fun(#{effects := E}) -> plain(E) end, Trace)
        end
    ).

prop_every_move_is_attempted() ->
    ?FORALL(
        Cases,
        %% 40 cases for each instance, not 40 shared between them, and fixed
        %% shapes the random plans reach only sometimes.
        ?LET(
            {Lists, Held},
            {[vector(40, case_of(I)) || I <- instances()], fleet_held_retry()},
            [Held | pool_fixed()] ++ lists:append(Lists)
        ),
        begin
            Rows = lists:usort([
                {I, R}
             || {I, P, Pl} <- Cases, #{row := R} <- element(2, run(I, P, Pl))
            ]),
            Missing = lists:flatmap(
                fun(I) ->
                    Mod = mod(I),
                    Taken = [R || {I1, R} <- Rows, I1 =:= I],
                    Pairs = lists:usort([{F, K} || {F, K, _} <- Taken]),
                    [{I, R} || R <- required_rows(I), not lists:member(R, Taken)] ++
                        [
                            {I, {attempt, F, K}}
                         || {F, K, _} <- chryso_reconciler:forbidden(Mod),
                            not lists:member({F, K}, Pairs)
                        ]
                end,
                lists:usort([I || {I, _, _} <- Cases])
            ),
            ?WHENFAIL(?LOG_ERROR("never reached: ~p", [Missing]), Missing =:= [])
        end
    ).

%% A broadcast tick that releases the lifecycle's held retry inside a fleet:
%% a want, a `rate_limited` reply, then a tick past the hold to every child.
fleet_held_retry() ->
    ?LET(
        {P, Drivers},
        {params(fleet), elements([[0], [0, 1]])},
        begin
            #{children := #{lifecycle := {Mod, PL}} = Cs} = P,
            Lifecycle = PL#{drivers := Drivers},
            {fleet, P#{children := Cs#{lifecycle := {Mod, Lifecycle}}}, [
                {lifecycle, {observe, newer, [{D, live, 0} || D <- [0, 1, 2, 3]]}},
                {lifecycle, {want, 0, 10}},
                {lifecycle, {reply, 0, rate_limited}},
                {all, 1 bsl 32}
            ]}
        end
    ).

%% The operator's rarer moves: a revival while idle starts the slot, and a
%% lost answer for a slot a reading found running settles the last start.
pool_fixed() ->
    Backoff = #{
        first_ms => 10,
        cap_ms => 10,
        jitter => none,
        clear_ms => infinity,
        budget => 1,
        window_ms => 100000,
        reset_on_success => false,
        seed => 0
    },
    P = #{slots => [0], backoff => Backoff, start_deadline_ms => 5, degraded_percent => 20},
    [
        {pool_set, P, [
            observe,
            {answer, ok},
            {crash, 0},
            {tick, 100},
            observe,
            {answer, ok},
            {crash, 0},
            observe,
            {revive, 0}
        ]},
        {pool_set, P, [observe, {orphan, 0}, observe, {answer, lost}]},
        %% A refused start that leaves nothing out.
        {pool_set, P, [observe, {answer, fail}]},
        %% Late answers while idle change nothing, nor does reviving a
        %% running slot.
        {pool_set, P, [
            observe, {answer, ok}, {late, ok, 0}, {late, fail, 0}, {late, lost, 0}, {revive, 0}
        ]},
        %% A lost start whose controller came up: the next reading settles it.
        {pool_set, P, [observe, {answer, lost_up}, observe]},
        %% A crash reported after its backoff passed: the restart goes out.
        {pool_set, P, [observe, {answer, ok}, {tick, 1000}, {old_crash, 0, 1000}]},
        %% Crash times read back while idle, readable and not.
        {pool_set, P, [{recover, readable}, {recover, unreadable}]}
    ].

%% --- running ----------------------------------------------------------------

%% Resolve each action against the model, step it, and keep the row it took,
%% its effects and wake, and the latest tick seen.
run(I, Params, Plan) ->
    Mod = mod(I),
    {ok, M0} = Mod:init(Params),
    {M, _, Steps} = lists:foldl(
        fun(Action, {M, Env, Acc}) ->
            {Input, Env1} = resolve(I, Action, M, Env),
            {Wake, Effects, M1} = chryso_reconciler:step(Mod, Input, M),
            %% The references of commands sent, newest first, so replies and
            %% deadlines can aim at live or late ones without reading the model.
            Env2 = remember(I, Effects, Env1),
            Row = {Mod:phase(M), Mod:kind(Input), Mod:phase(M1)},
            Step = #{
                input => Input,
                row => Row,
                effects => Effects,
                wake => Wake,
                now => maps:get(now, Env1)
            },
            {M1, Env2, [Step | Acc]}
        end,
        {M0, env0(I, Params), []},
        Plan
    ),
    {M, lists:reverse(Steps)}.

%% The references of commands sent, newest first, so replies and deadlines
%% can aim at live or late ones without reading the model. A fleet keeps
%% each child's in that child's environment.
remember(fleet, Effects, Env) ->
    lists:foldl(
        fun(K, Acc) ->
            Acc#{K := remember(K, [E || {K1, E} <- Effects, K1 =:= K], maps:get(K, Acc))}
        end,
        Env,
        [toy, lifecycle]
    );
remember(pool_set, Effects, Env) ->
    prop_pool_set:remember(Effects, Env);
remember(slot_live, Effects, Env) ->
    prop_slot_live:remember(Effects, Env);
%% A command is sent after every read made so far: that count is its mark.
remember(lifecycle, Effects, Env) ->
    Sent = [Ref || {command, Ref, _, _} <- Effects],
    Reads = maps:get(reads, Env),
    Env#{
        refs => Sent ++ maps:get(refs, Env, []),
        marks := maps:merge(maps:get(marks, Env), #{Ref => Reads || Ref <- Sent})
    };
remember(_I, Effects, Env) ->
    Env#{refs => [Ref || {command, Ref, _, _} <- Effects] ++ maps:get(refs, Env, [])}.

%% The rows the reach claim requires. A fleet's table allows every move, so
%% it requires the moves its children's tables can make.
required_rows(fleet) -> lifted_rows([toy_reconciler, chryso_lifecycle]);
required_rows(I) -> (mod(I)):transitions().

%% The fleet moves children with these tables can make: each child in either
%% phase, an input touching some children, each touched child moving along
%% one of its rows for the input's kind, and the rest keeping their phase.
%% `observed` may touch any children, `to` one, and `all` every child with
%% a row of that kind (the broadcast tick).
lifted_rows(Mods) ->
    Tables = [{Mod, Mod:transitions()} || Mod <- Mods],
    Phases = [[{Mod, P} || P <- [idle, in_flight]] || Mod <- Mods],
    Starts = combos(Phases),
    Moves = fun(Mod, From, Kind) ->
        [To || {F, K, To} <- proplists:get_value(Mod, Tables), F =:= From, K =:= Kind]
    end,
    Any = fun(Ps) ->
        case lists:member(in_flight, Ps) of
            true -> in_flight;
            false -> idle
        end
    end,
    Step = fun(Start, Touched, Kind) ->
        Choices = [
            case lists:member(Mod, Touched) of
                true -> Moves(Mod, From, Kind);
                false -> [From]
            end
         || {Mod, From} <- Start
        ],
        [{Any([P || {_, P} <- Start]), Any(Ends)} || Ends <- combos(Choices)]
    end,
    Rows =
        [
            {F, observed, T}
         || Start <- Starts, Touched <- subsets(Mods), {F, T} <- Step(Start, Touched, observed)
        ] ++
            [
                {F, to, T}
             || Start <- Starts,
                Mod <- Mods,
                Kind <- lists:usort([K || {_, K, _} <- Mod:transitions(), K =/= observed]),
                {F, T} <- Step(Start, [Mod], Kind)
            ] ++
            [
                {F, all, T}
             || Start <- Starts, {F, T} <- Step(Start, Mods, tick)
            ],
    lists:usort(Rows).

combos([]) -> [[]];
combos([Xs | Rest]) -> [[X | C] || X <- Xs, C <- combos(Rest)].

subsets([]) -> [[]];
subsets([X | Rest]) -> [S1 || S <- subsets(Rest), S1 <- [S, [X | S]]].

blocked(Mod, M) ->
    #{wake := W} = Mod:report(M),
    maps:get(blocked, chryso_wake:view(W)).

%% --- instances --------------------------------------------------------------

mod(toy) -> toy_reconciler;
mod(lifecycle) -> chryso_lifecycle;
mod(fleet) -> chryso_fleet;
mod(slot_live) -> chryso_slot_live;
mod(pool_set) -> chryso_pool_set.

env0(toy) -> #{now => 0, gen => 1, seq => 0};
%% The controller's clock moves only on ticks and starts at 0, so the test's
%% does too: a law about time the controller has seen must use its clock.
env0(lifecycle) -> #{now => 0, gen => 1, seq => 2, reads => 0, marks => #{}};
env0(fleet) -> #{now => 0, toy => env0(toy), lifecycle => env0(lifecycle)};
env0(slot_live) -> prop_slot_live:env0().

%% The operator's world needs the layout.
env0(pool_set, Params) -> prop_pool_set:env0(Params);
env0(I, _Params) -> env0(I).

case_() ->
    ?LET(I, oneof(instances()), case_of(I)).

%% The plan is drawn after the params, so episodes name watched keys.
case_of(I) ->
    ?LET(Params, params(I), ?LET(Plan, plan(I, Params), {I, Params, Plan})).

params_toy() ->
    ?LET(
        {P, D},
        {oneof([1, 10, 100, 1000]), oneof([1, 5, 50, 500])},
        #{period_ms => P, deadline_ms => D}
    ).

%% Histories of 5 to 40 chunks, with weights drawn per history: single
%% actions, or a contention episode where both keys are due while one
%% command is out and it ends by reply or deadline.
plan_toy() ->
    ?LET(
        {W, Lean},
        {vector(6, integer(0, 4)), integer(0, 3)},
        ?LET(
            N,
            integer(5, 40),
            ?LET(
                Chunks,
                vector(N, frequency([{4, ?LET(A, toy_action(W), [A])}, {1 + Lean, contention()}])),
                lists:append(Chunks)
            )
        )
    ).

contention() ->
    ?LET(
        {Ca, Cb, End},
        {integer(0, 3), integer(0, 3), oneof([{deadline, 0}, {reply, 0, acted}])},
        [
            {observe, newer, #{a => Ca, b => Cb}},
            {desire, a, Ca + 1},
            {desire, b, Cb + 1},
            End
        ]
    ).

toy_action([Wo, Wt, Wd, Wr, Wl, Wb]) ->
    frequency([
        {1 + Wo, {observe, oneof([newer, same, older, next_generation]), counts()}},
        {1 + Wt, {tick, integer(0, 50)}},
        {1 + Wd, {desire, oneof([a, b]), integer(-1, 3)}},
        {1 + Wr, {reply, nat(), oneof([acted, retry, {refused, bad_arg}])}},
        {Wl, {late, nat()}},
        {1 + Wb, {deadline, nat()}}
    ]).

counts() ->
    ?LET({A, B}, {integer(0, 3), integer(0, 3)}, #{a => A, b => B}).

resolve_toy({observe, Rel, Counts}, _M, #{gen := G, seq := S} = Env) ->
    {G1, S1} =
        case Rel of
            newer -> {G, S + 1};
            same -> {G, S};
            older -> {G, max(0, S - 1)};
            next_generation -> {min(?U64, G + 1), 0}
        end,
    Env1 =
        case {G1, S1} > {G, S} of
            true -> Env#{gen := G1, seq := S1};
            false -> Env
        end,
    {{observed, {counts, {G1, S1}, Counts}}, Env1};
resolve_toy({tick, Dt}, _M, #{now := Now} = Env) ->
    {{tick, Now + Dt}, Env#{now := Now + Dt}};
resolve_toy({desire, K, N}, _M, Env) ->
    {{desire, K, N}, Env};
resolve_toy({reply, Pick, Class}, M, Env) ->
    {{reply, flying(Pick, M), Class}, Env};
resolve_toy({late, Pick}, _M, Env) ->
    {{reply, 100000 + Pick, acted}, Env};
resolve_toy({deadline, Pick}, M, Env) ->
    {{deadline, flying(Pick, M)}, Env}.

flying(Pick, #{effects := E}) ->
    case chryso_effect:in_flight(E) of
        [] -> 100000 + Pick;
        Fs -> element(2, lists:nth(1 + Pick rem length(Fs), Fs))
    end.

%% A read for the toy: one of the stamps around the model's newest.
observation_toy(Pick, #{observed := O}) ->
    {G, S} =
        case chryso_stamp:stamp(O) of
            unknown -> {1, 0};
            St -> St
        end,
    Stamp = lists:nth(1 + Pick rem 3, [{G, S}, {G, S + 1}, {G, max(0, S - 1)}]),
    {counts, Stamp, #{a => Pick rem 4, b => (Pick div 4) rem 4}}.

intent_toy() ->
    oneof([
        {desire, oneof([a, b, c]), oneof([integer(-2, 3), 1.5])},
        {scale_all, nat()}
    ]).

valid_intent(pool_set, {revive, K}, _M, #{slots := Slots}) ->
    lists:member(K, Slots);
valid_intent(pool_set, _, _M, _Params) ->
    false;
valid_intent(slot_live, {want, #{generation := G, identity_crc := C} = W}, M, _Params) when
    is_integer(G), G > 0, is_integer(C), C >= 0, map_size(W) =:= 2
->
    case chryso_slot_live:want(M) of
        none -> true;
        #{generation := OG} when G > OG -> true;
        Old -> Old =:= W
    end;
valid_intent(slot_live, _, _M, _Params) ->
    false;
valid_intent(fleet, {to, K, Intent}, M, #{children := Children}) when
    K =:= toy; K =:= lifecycle
->
    {_, P} = maps:get(K, Children),
    valid_intent(K, Intent, chryso_fleet:child(K, M), P);
valid_intent(fleet, _, _M, _Params) ->
    false;
valid_intent(toy, {desire, K, N}, _M, _Params) ->
    lists:member(K, [a, b]) andalso is_integer(N) andalso N >= 0;
valid_intent(toy, _, _M, _Params) ->
    false;
valid_intent(lifecycle, {want, C, next}, M, #{drivers := Drivers}) ->
    lists:member(C, Drivers) andalso chryso_observe:view(chryso_lifecycle:known(M)) =/= unknown;
valid_intent(lifecycle, {want, C, T}, _M, #{drivers := Drivers}) ->
    lists:member(C, Drivers) andalso is_integer(T) andalso T >= 0;
valid_intent(lifecycle, _, _M, _Params) ->
    false.

%% --- the lifecycle instance -------------------------------------------------

params(lifecycle) ->
    ?LET(
        {Drivers, Deadline, First, Mul, Settle, Floor},
        {
            ?LET(L, non_empty(list(integer(0, 3))), lists:usort(L)),
            oneof([50, 200, 1000]),
            oneof([10, 50, 100]),
            oneof([1, 4, 16]),
            integer(0, 200),
            integer(0, 2)
        },
        #{
            drivers => Drivers,
            deadline_ms => Deadline,
            backoff_ms => {First, First * Mul},
            settle_ms => Settle,
            floor => Floor
        }
    );
params(toy) ->
    params_toy();
params(slot_live) ->
    prop_slot_live:params();
params(pool_set) ->
    prop_pool_set:params();
params(fleet) ->
    ?LET(
        {PT, PL},
        {params(toy), params(lifecycle)},
        #{children => #{toy => {toy_reconciler, PT}, lifecycle => {chryso_lifecycle, PL}}}
    ).

plan(lifecycle, #{drivers := Drivers}) ->
    ?LET(
        {W, Lean},
        {vector(6, integer(0, 4)), integer(0, 3)},
        ?LET(
            N,
            integer(5, 40),
            ?LET(
                Chunks,
                vector(
                    N,
                    frequency([
                        {4, ?LET(A, lifecycle_action(W), [A])},
                        {1 + Lean, held_retry(Drivers)},
                        {1 + Lean, want_then_page(Drivers)}
                    ])
                ),
                lists:append(Chunks)
            )
        )
    );
plan(toy, _Params) ->
    plan_toy();
plan(slot_live, _Params) ->
    prop_slot_live:actions(#{});
plan(pool_set, Params) ->
    prop_pool_set:actions(Params);
%% Both children's plans, interleaved, with broadcast ticks between.
plan(fleet, #{children := #{toy := {_, PT}, lifecycle := {_, PL}}}) ->
    ?LET(
        {AT, AL, Ticks, Seed},
        {
            ?LET(A, plan(toy, PT), broadcast(toy, A)),
            ?LET(A, plan(lifecycle, PL), broadcast(lifecycle, A)),
            list({all, oneof([1, 10, 100, 1000])}),
            nat()
        },
        interleave(AT ++ AL ++ Ticks, Seed)
    ).

%% A child's actions, each tick sometimes sent to every child instead, so a
%% broadcast tick also lands where a child's own would (a held retry).
broadcast(K, Actions) ->
    [
        case A of
            {tick, Dt} -> oneof([{K, A}, {all, Dt}]);
            _ -> {K, A}
        end
     || A <- Actions
    ].

lifecycle_action([Wo, Ww, Wr, Wl, Wd, Wt]) ->
    frequency([
        {1 + Wo, {observe, oneof([newer, same, older, next_generation]), rows()}},
        {1 + Ww, {want, integer(0, 5), oneof([next, integer(-20, 20)])}},
        {1 + Wr, {reply, nat(), result()}},
        {Wl, {late, nat()}},
        {1 + Wd, {deadline, nat()}},
        {1 + Wt, {tick, oneof([1, 10, 100, 1000])}}
    ]).

%% A due want that Root rate-limits, then a tick past the hold: the restart
%% goes out on the tick alone.
held_retry(Drivers) ->
    ?LET(
        C,
        oneof(Drivers),
        [
            {observe, newer, [{D, live, 0} || D <- [0, 1, 2, 3]]},
            {want, C, 10},
            {reply, 0, rate_limited},
            {tick, 5000}
        ]
    ).

%% A want before any page shows its driver live, then the page: the restart
%% goes out on the observation. A second want makes the next restart due as
%% soon as the first is answered. It ends with an answer, a deadline, a
%% deadline repeated (late the second time), or a tick while out.
want_then_page(Drivers) ->
    ?LET(
        {C, Second, End},
        {
            oneof(Drivers),
            oneof([none | Drivers]),
            oneof([
                [{reply, 0, ok}],
                [{deadline, 0}],
                [{deadline, 0}, {deadline, 0}],
                [{tick, 10}, {deadline, 0}]
            ])
        },
        [{want, C, 10}] ++
            [{want, D, 10} || D <- [Second], D =/= none, D =/= C] ++
            [{observe, newer, [{D, live, 0} || D <- [0, 1, 2, 3]]} | End]
    ).

%% Each row a state and how long ago its last restart was. A negative age
%% is a restart after the want, as Root shows once it has restarted the
%% driver, so wants get satisfied and the controller settles. A long age is
%% a driver settled since, which reads ready.
rows() ->
    vector(4, {oneof([live, live, stopped, gone, unset, quarantined]), oneof([50, 0, -100, 100000])}).

result() ->
    oneof([ok, already_done, stale, rate_limited, refused, bad_arg, internal_error]).

resolve(lifecycle, {observe, Rel, Rows}, _M, #{gen := G, seq := S, now := Now} = Env) ->
    {G1, S1} =
        case Rel of
            newer -> {G, S + 1};
            same -> {G, S};
            older -> {G, max(0, S - 1)};
            next_generation -> {G + 1, 2}
        end,
    Env1 =
        case {G1, S1} > {G, S} of
            true -> Env#{gen := G1, seq := S1};
            false -> Env
        end,
    N = maps:get(reads, Env) + 1,
    {{observed, #{read => N, knowledge => page({G1, S1}, Now, Rows)}}, Env1#{reads := N}};
resolve(lifecycle, {want, C, next}, _M, Env) ->
    {{want, C, next_tick(Env)}, Env};
resolve(lifecycle, {want, C, Rel}, _M, #{now := Now} = Env) ->
    {{want, C, max(0, Now + Rel)}, Env};
resolve(lifecycle, {reply, Pick, Result}, _M, Env) ->
    Ref = sent(Pick, Env),
    {{reply, Ref, Result, mark(Ref, Env)}, Env};
resolve(lifecycle, {late, Pick}, _M, Env) ->
    {{reply, 100000 + Pick, ok, maps:get(reads, Env)}, Env};
resolve(lifecycle, {deadline, Pick}, _M, Env) ->
    Ref = sent(Pick, Env),
    {{deadline, Ref, mark(Ref, Env)}, Env};
resolve(lifecycle, {tick, Dt}, _M, #{now := Now} = Env) ->
    {{tick, Now + Dt}, Env#{now := Now + Dt}};
resolve(pool_set, Action, M, Env) ->
    prop_pool_set:resolve(Action, M, Env);
resolve(slot_live, Action, M, Env) ->
    prop_slot_live:resolve(Action, M, Env);
resolve(fleet, {all, Dt}, _M, #{toy := ET, lifecycle := EL} = Env) ->
    T = max(maps:get(now, ET), maps:get(now, EL)) + Dt,
    {{all, {tick, T}}, Env#{toy := ET#{now := T}, lifecycle := EL#{now := T}, now := T}};
resolve(fleet, {K, Action}, M, Env) ->
    {Input, EK} = resolve(K, Action, chryso_fleet:child(K, M), maps:get(K, Env)),
    Env1 = Env#{K := EK},
    %% The fleet has seen time pass only as far as its slowest child.
    Now = min(maps:get(now, maps:get(toy, Env1)), maps:get(now, maps:get(lifecycle, Env1))),
    Wrapped =
        case Input of
            {observed, Obs} -> {observed, #{K => Obs}};
            _ -> {to, K, Input}
        end,
    {Wrapped, Env1#{now := Now}};
resolve(toy, Action, M, Env) ->
    resolve_toy(Action, M, Env).

next_tick(#{now := Now}) -> Now + 1.

%% The reads made before the command under Ref was sent, or all of them for
%% a reference never sent.
mark(Ref, #{marks := Marks, reads := Reads}) ->
    maps:get(Ref, Marks, Reads).

%% A reference this run sent, newest first: often the one in flight, else
%% a late one. 0 picks the newest.
sent(Pick, Env) ->
    case maps:get(refs, Env, []) of
        [] -> 100000 + Pick;
        Refs -> lists:nth(1 + Pick rem length(Refs), Refs)
    end.

%% Root's page for drivers 0 to 3: each row a state and how long ago its
%% last restart was, as `chryso_observe` reads a decoded page.
page({G, S}, Now, Rows) ->
    Children = maps:from_list([
        {D, #{
            state => row_state(R),
            lifetime => 1,
            budget => 3,
            last_restart => max(0, Now - row_age(R))
        }}
     || {D, R} <- lists:zip([0, 1, 2, 3], normalise(Rows))
    ]),
    {ok, K} = chryso_observe:from_page(#{
        root_generation => G,
        beam_incarnation => 1,
        seq => S,
        now => Now,
        cntfrq => 1000,
        children => Children
    }),
    K.

normalise(Rows) ->
    [
        case R of
            {_, St, Age} -> {St, Age};
            {St, Age} -> {St, Age};
            St -> {St, 50}
        end
     || R <- Rows
    ].

row_state({St, _}) -> St.
row_age({_, Age}) -> Age.

%% A read for the lifecycle: one of the stamps around the model's newest.
observation(lifecycle, Pick, M) ->
    {G, S} =
        case chryso_observe:stamp(chryso_lifecycle:known(M)) of
            unknown -> {1, 2};
            St -> St
        end,
    Stamp = lists:nth(1 + Pick rem 3, [{G, S}, {G, S + 1}, {G, max(0, S - 1)}]),
    States = [live, stopped, gone, unset],
    #{
        read => 1 + Pick,
        knowledge => page(Stamp, 1000, [
            lists:nth(1 + (Pick + D) rem 4, States)
         || D <- [0, 1, 2, 3]
        ])
    };
observation(toy, Pick, M) ->
    observation_toy(Pick, M);
%% A reading of the operator's slots, from the keys its report names.
observation(pool_set, Pick, M) ->
    #{conditions := Cs} = chryso_pool_set:report(M),
    Slots = [K || K <- maps:keys(Cs), is_integer(K)],
    prop_pool_set:observation(Pick, Slots);
%% A read of a slot serving the wanted generation, its stamps and facts
%% drawn from `Pick`.
observation(slot_live, Pick, M) ->
    G =
        case chryso_slot_live:want(M) of
            #{generation := WG} -> WG;
            none -> 1
        end,
    Env = (prop_slot_live:env0())#{
        root := {lists:nth(1 + Pick rem 2, [live, stopped]), G},
        root_seq := 2 + Pick rem 4,
        gen := G,
        phase := ready,
        echo := Pick rem 3,
        progress := Pick rem 5,
        ticks := Pick rem 7,
        seq := Pick rem 6,
        reads := 1 + Pick
    },
    prop_slot_live:read_of(Env, #{});
%% Reads for either child or both.
observation(fleet, Pick, M) ->
    Keys = lists:nth(1 + Pick rem 3, [[toy], [lifecycle], [toy, lifecycle]]),
    #{K => observation(K, Pick div 3, chryso_fleet:child(K, M)) || K <- Keys}.

%% Valid and invalid wants: unwatched drivers, negative and non-integer
%% ticks, and intents of another shape.
intent(lifecycle) ->
    oneof([
        {want, integer(0, 5), oneof([next, integer(0, 2000), integer(-5, -1), later, 1.5])},
        {want, integer(0, 3)},
        {desire, a, 1}
    ]);
intent(toy) ->
    intent_toy();
intent(pool_set) ->
    oneof([{revive, integer(0, 16)}, {revive, x}, {desire, a, 1}]);
intent(slot_live) ->
    oneof([
        ?LET(
            {G, C}, {integer(0, 5), oneof([0, 0, 7])}, {want, #{generation => G, identity_crc => C}}
        ),
        {want, junk},
        {want, #{generation => 1}},
        {desire, a, 1}
    ]);
intent(fleet) ->
    oneof([
        {to, toy, intent(toy)},
        {to, lifecycle, intent(lifecycle)},
        {to, nobody, {desire, a, 1}},
        {desire, a, 1}
    ]).

%% --- helpers ----------------------------------------------------------------

plain(T) when is_pid(T); is_port(T); is_reference(T); is_function(T) -> false;
plain(T) when is_tuple(T) -> plain(tuple_to_list(T));
plain(T) when is_map(T) -> plain(maps:to_list(T));
plain([H | Rest]) -> plain(H) andalso plain(Rest);
plain(_) -> true.

shuffle(List, Seed) ->
    S = rand:seed_s(exsss, Seed),
    {Keyed, _} = lists:mapfoldl(
        fun(X, St) ->
            {U, St1} = rand:uniform_s(St),
            {{U, X}, St1}
        end,
        S,
        List
    ),
    [X || {_, X} <- lists:keysort(1, Keyed)].

number(List) ->
    lists:zip(lists:seq(1, length(List)), List).

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

verdict(Wrong, Trace) ->
    ?WHENFAIL(
        ?LOG_ERROR("violations: ~p~ninputs: ~p", [Wrong, [maps:get(input, S) || S <- Trace]]),
        Wrong =:= []
    ).

%% A seeded shuffle that keeps each child's actions in their order.
interleave(Actions, Seed) ->
    Keyed = [{erlang:phash2({Seed, I}), I, A} || {I, A} <- lists:enumerate(Actions)],
    Order = [I || {_, I, _} <- lists:sort(Keyed)],
    stable([{owner(A), A} || A <- Actions], Order).

owner({all, _}) -> all;
owner({K, _}) -> K.

%% Positions drawn by Order, filled with each owner's actions in their order.
stable(Tagged, Order) ->
    Owners = [O || I <- Order, {O, _} <- [lists:nth(I, Tagged)]],
    Queues = lists:foldl(
        fun({O, A}, Q) -> Q#{O => maps:get(O, Q, []) ++ [A]} end, #{}, Tagged
    ),
    {Out, _} = lists:foldl(
        fun(O, {Acc, Q}) ->
            [A | Rest] = maps:get(O, Q),
            {[A | Acc], Q#{O := Rest}}
        end,
        {[], Queues},
        Owners
    ),
    lists:reverse(Out).
