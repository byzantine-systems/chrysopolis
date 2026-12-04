-module(prop_pool_set).
-moduledoc """
Laws of `chryso_pool_set`, run against a simulated slot supervisor: children
keyed by slot and incarnation, starts that succeed, fail or lose their
answer (the child may still come up), crashes of current and old
incarnations, liveness verdicts, unreadable readings and an operator that
reads its crash record back.

- **exactly one**: a start never goes out for a slot whose controller is
  running in the world, so no slot ever has two
- **never stops**: the only effects are starts, hang reports and their
  deadlines
- **hang reports**: a readable reading reports exactly the hung slots it
  shows, each at its generation, and none while the pool is degraded; nothing
  else reports
- **convergence**: answering every start and reading the children again,
  past every backoff, leaves each slot running or quarantined, and a
  further reading plans nothing (a fixpoint)
- **a backoff homomorphism**: each slot's backoff equals `chryso_backoff`
  folded over that slot's counted failures alone
- **independence**: one more crash of another slot changes nothing about
  this slot
- **quarantine absorbs**: a quarantined slot gets no start until a revival
- **a stale crash is the identity**: a crash of an older incarnation, or
  one already counted, changes nothing
- **unreadable starts nothing**: a reading that cannot see the children
  plans no start
- **the degraded guard**: `degraded` is exactly "more than
  `degraded_percent` of the slots read hung"
- **init** accepts exactly a valid layout and policy
- **every outcome is reached**: a quarantine, a revival, an unsure start,
  a stale crash, an unreadable reading, an adoption, and the degraded guard
  on both sides of its threshold

| Planted defect | Caught by |
|---|---|
| a start for a slot whose start is out | prop_exactly_one |
| a lost start for a slot read absent kept absent, not unsure | prop_exactly_one |
| an older reading moving slots | prop_reconciler:prop_observations_commute |
| an unsure start repeated before a reading | prop_exactly_one |
| a stop when a slot is quarantined | prop_never_stops |
| one backoff shared by every slot | prop_the_backoff_is_a_homomorphism |
| a crash emptying every slot | prop_independence |
| restart time not taken from the crash time | prop_the_backoff_is_a_homomorphism |
| quarantine lifted by a reading | prop_quarantine_absorbs |
| an old incarnation's crash counted | prop_a_stale_crash_is_the_identity |
| unreadable children read as none, so every slot starts | prop_unreadable_starts_nothing |
| `>=` for `>` at the degraded threshold | prop_the_degraded_guard |
| a hung slot reported while the pool is degraded | prop_hang_reports |
| a report repeated on every input | prop_hang_reports |
| a refused backoff policy accepted | prop_init_accepts_exactly_the_valid |
| a repeated slot accepted | prop_init_accepts_exactly_the_valid |
| a percent above 100 accepted | prop_init_accepts_exactly_the_valid |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_exactly_one/0,
    prop_never_stops/0,
    prop_convergence/0,
    prop_the_backoff_is_a_homomorphism/0,
    prop_independence/0,
    prop_quarantine_absorbs/0,
    prop_a_stale_crash_is_the_identity/0,
    prop_unreadable_starts_nothing/0,
    prop_the_degraded_guard/0,
    prop_hang_reports/0,
    prop_init_accepts_exactly_the_valid/0,
    prop_every_outcome_is_reached/0
]).
%% Shared with prop_reconciler, which runs the generic laws at this model.
-export([params/0, actions/1, env0/1, resolve/3, remember/2, observation/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% --- laws -------------------------------------------------------------------

%% A start never goes out for a slot whose start is still out, nor after a
%% start whose answer was lost, for a slot not known to run, until a
%% readable reading came: either could make a second controller. The
%% supervisor refuses a duplicate id too, but the operator does not rely on
%% it for a slot it believes empty.
prop_exactly_one() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            {_, Wrong} = lists:foldl(
                fun(
                    #{
                        input := In,
                        effects := E,
                        pending_before := Pending,
                        pending_prior := Prior,
                        before := Before
                    },
                    {Unsure, Acc}
                ) ->
                    Unsure1 =
                        case In of
                            %% A lost answer for a slot known to run cannot
                            %% have made a second controller: the supervisor
                            %% refuses a duplicate id.
                            {deadline, K, Ref} ->
                                %% Only the deadline of a start still out.
                                case
                                    {lists:member({K, Ref}, Prior), chryso_pool_set:slot(K, Before)}
                                of
                                    {true, {running, _}} -> Unsure;
                                    {true, _} -> [K | Unsure];
                                    {false, _} -> Unsure
                                end;
                            {observed, #{children := Cs}} when is_list(Cs) -> [];
                            _ ->
                                Unsure
                        end,
                    Bad = [
                        K
                     || {start_child, K, _} <- E,
                        lists:keymember(K, 1, Pending) orelse lists:member(K, Unsure1)
                    ],
                    {Unsure1, Acc ++ Bad}
                end,
                {[], []},
                Steps
            ),
            collect(starts(Steps) > 0, ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= []))
        end
    ).

prop_never_stops() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            Other = [
                X
             || #{effects := E} <- Steps,
                X <- E,
                element(1, X) =/= start_child,
                element(1, X) =/= report_hung,
                element(1, X) =/= arm
            ],
            ?WHENFAIL(io:format("~p~n", [Other]), Other =:= [])
        end
    ).

%% Answer every start, read the children, move past every hold, and read
%% again, a few times: every slot runs or is quarantined, and one more
%% reading plans nothing.
prop_convergence() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            {M, Env} = last(P, Steps),
            {M1, Env1} = settle(M, Env, 6),
            {Reading, _} = observation_of(Env1),
            {_, E, _} = chryso_reconciler:step(chryso_pool_set, Reading, M1),
            States = [
                {K, chryso_pool_set:slot(K, M1),
                    chryso_backoff:phase(K, chryso_pool_set:backoff(M1))}
             || K <- maps:get(slots, P)
            ],
            Stuck = [
                S
             || {_, State, Phase} = S <- States,
                element(1, State) =/= running,
                Phase =/= quarantined
            ],
            ?WHENFAIL(
                io:format("stuck ~p effects ~p~n", [Stuck, E]),
                Stuck =:= [] andalso [x || {start_child, _, _} <- E] =:= []
            )
        end
    ).

settle(M, Env, 0) ->
    feed(M, Env, [{answer, ok} || _ <- maps:get(pending, Env)]);
settle(M, #{now := Now} = Env, N) ->
    {M1, Env1} = feed(M, Env, [{answer, ok} || _ <- maps:get(pending, Env)]),
    %% A tick past a hold is when a held start goes out, so its effects count.
    {_, E1, M2} = chryso_reconciler:step(chryso_pool_set, {tick, Now + 1000000}, M1),
    Env2 = remember(E1, Env1#{now := Now + 1000000}),
    {Reading, Env3} = observation_of(Env2),
    {_, E, M3} = chryso_reconciler:step(chryso_pool_set, Reading, M2),
    settle(M3, remember(E, Env3), N - 1).

feed(M, Env, Actions) ->
    lists:foldl(
        fun(A, {Mi, Ei}) ->
            {In, Ei1} = resolve(A, Mi, Ei),
            {_, E, Mi1} = chryso_reconciler:step(chryso_pool_set, In, Mi),
            {Mi1, remember(E, Ei1)}
        end,
        {M, Env},
        Actions
    ).

%% Each slot's backoff against `chryso_backoff` fed only that slot's
%% counted failures: refused starts, crashes of its newest incarnation not
%% counted before, and recovered crash times.
prop_the_backoff_is_a_homomorphism() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            {M, _} = last(P, Steps),
            Failures = failures(P, Steps),
            {ok, B0} = chryso_backoff:new(maps:get(backoff, P)),
            Wrong = [
                K
             || K <- maps:get(slots, P),
                Ref <- [
                    lists:foldl(
                        fun(F, B) -> apply_failure(K, F, B) end, B0, maps:get(K, Failures, [])
                    )
                ],
                view(K, Ref) =/= view(K, chryso_pool_set:backoff(M))
            ],
            collect(lists:sum([length(V) || V <- maps:values(Failures)]) > 0, Wrong =:= [])
        end
    ).

apply_failure(K, {at, T}, B) -> element(2, chryso_backoff:failed(K, T, B));
apply_failure(K, spent, B) -> chryso_backoff:spent(K, B);
apply_failure(K, reset, B) -> chryso_backoff:reset(K, B).

view(K, B) ->
    {chryso_backoff:phase(K, B), chryso_backoff:next_at(K, B), chryso_backoff:attempts(K, B)}.

%% The failures each slot's backoff should have seen, restated from the
%% inputs: the counting rules are part of the law.
failures(P, Steps) ->
    {_, _, Fails, _} = lists:foldl(
        fun(#{input := In, before := Before, effects := E}, {Incs0, Now0, Acc0, Out0}) ->
            Slots = maps:get(slots, P),
            %% Starts out, from the run's own effects and answers.
            Out =
                case In of
                    {started, K0, Ref0, _} -> drop_out(K0, Ref0, Out0);
                    {start_failed, K0, Ref0, _} -> drop_out(K0, Ref0, Out0);
                    {deadline, K0, Ref0} -> drop_out(K0, Ref0, Out0);
                    _ -> Out0
                end,
            Out1 = maps:merge(Out, maps:from_list([{K1, R1} || {start_child, K1, R1} <- E])),
            {Incs, Now, Acc} = count(In, Before, Slots, Out0, {Incs0, Now0, Acc0}),
            {Incs, Now, Acc, Out1}
        end,
        {#{}, 0, #{}, #{}},
        Steps
    ),
    Fails.

drop_out(K, Ref, Out) ->
    case Out of
        #{K := Ref} -> maps:remove(K, Out);
        #{} -> Out
    end.

%% A started incarnation counts when its start was out; a refused start is a
%% failure when it was out and the slot still read starting.
count(In, Before, Slots, Out, {Incs, Now, Acc}) ->
    case In of
        {tick, T} ->
            {Incs, max(T, Now), Acc};
        {observed, #{children := Cs}} when is_list(Cs) ->
            {
                lists:foldl(fun({K, I}, A) -> newer(K, I, A) end, Incs, [
                    C
                 || {K, _} = C <- Cs, lists:member(K, Slots)
                ]),
                Now,
                Acc
            };
        {started, K, Ref, I} ->
            case Out of
                #{K := Ref} -> {newer(K, I, Incs), Now, Acc};
                #{} -> {Incs, Now, Acc}
            end;
        {start_failed, K, Ref, _} ->
            case {Out, chryso_pool_set:slot(K, Before)} of
                {#{K := Ref}, {starting, Ref}} -> {Incs, Now, add(K, {at, Now}, Acc)};
                _ -> {Incs, Now, Acc}
            end;
        {crashed, K, I, At} ->
            case Incs of
                #{K := {I, false}} -> {Incs#{K := {I, true}}, Now, add(K, {at, At}, Acc)};
                _ -> {Incs, Now, Acc}
            end;
        {revive, K} ->
            case lists:member(K, Slots) of
                true -> {Incs, Now, add(K, reset, Acc)};
                false -> {Incs, Now, Acc}
            end;
        {recovered, unreadable} ->
            {Incs, Now, lists:foldl(fun(K, A) -> add(K, spent, A) end, Acc, Slots)};
        {recovered, Windows} ->
            {Incs, Now,
                maps:fold(
                    fun(K, Ts, A) ->
                        case lists:member(K, Slots) of
                            true ->
                                lists:foldl(
                                    fun(T, A1) -> add(K, {at, T}, A1) end, A, lists:sort(Ts)
                                );
                            false ->
                                A
                        end
                    end,
                    Acc,
                    Windows
                )};
        _ ->
            {Incs, Now, Acc}
    end.

newer(K, I, Incs) ->
    case Incs of
        #{K := {Old, _}} when Old >= I -> Incs;
        _ -> Incs#{K => {I, false}}
    end.

add(K, F, Acc) ->
    Acc#{K => maps:get(K, Acc, []) ++ [F]}.

%% A crash of another slot, appended to a run, leaves this slot as it was.
prop_independence() ->
    ?FORALL(
        {{P, Actions}, Pick},
        {?SUCHTHAT({P0, _}, case_(), length(maps:get(slots, P0)) > 1), nat()},
        begin
            Steps = run(P, Actions),
            {M, Env} = last(P, Steps),
            Slots = maps:get(slots, P),
            J = lists:nth(1 + Pick rem length(Slots), Slots),
            Inc = maps:get(J, maps:get(children, Env), 1000),
            {_, _, M1} = chryso_reconciler:step(
                chryso_pool_set, {crashed, J, Inc, maps:get(now, Env)}, M
            ),
            Others = Slots -- [J],
            Before = [
                {K, chryso_pool_set:slot(K, M), view(K, chryso_pool_set:backoff(M))}
             || K <- Others
            ],
            After = [
                {K, chryso_pool_set:slot(K, M1), view(K, chryso_pool_set:backoff(M1))}
             || K <- Others
            ],
            equals(After, Before)
        end
    ).

prop_quarantine_absorbs() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            {_, Wrong} = lists:foldl(
                fun(#{input := In, effects := E, before := Before}, {Q, Acc}) ->
                    B = chryso_pool_set:backoff(Before),
                    Q1 =
                        Q ++
                            [
                                K
                             || K <- maps:get(slots, P),
                                chryso_backoff:phase(K, B) =:= quarantined,
                                not lists:member(K, Q)
                            ],
                    Q2 =
                        case In of
                            {revive, K} -> Q1 -- [K];
                            _ -> Q1
                        end,
                    Started = [K || {start_child, K, _} <- E],
                    {Q2, Acc ++ [K || K <- Started, lists:member(K, Q2)]}
                end,
                {[], []},
                Steps
            ),
            ?WHENFAIL(io:format("quarantined yet started: ~p~n", [Wrong]), Wrong =:= [])
        end
    ).

prop_a_stale_crash_is_the_identity() ->
    ?FORALL(
        {{P, Actions}, Pick, Back},
        {case_(), nat(), integer(1, 3)},
        begin
            Steps = run(P, Actions),
            {M, Env} = last(P, Steps),
            Slots = maps:get(slots, P),
            K = lists:nth(1 + Pick rem length(Slots), Slots),
            Newest = maps:get(K, maps:get(children, Env), 0),
            Old = max(0, Newest - Back),
            case Old < Newest of
                true ->
                    collect(old, equals(chryso_pool_set:event({crashed, K, Old, 0}, M), M));
                false ->
                    collect(none, true)
            end
        end
    ).

prop_unreadable_starts_nothing() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            Wrong = [
                E
             || #{input := {observed, #{children := unreadable}}, effects := E} <- Steps,
                [x || {start_child, _, _} <- E] =/= []
            ],
            Unreadable = [x || #{input := {observed, #{children := unreadable}}} <- Steps],
            collect(Unreadable =/= [], Wrong =:= [])
        end
    ).

prop_the_degraded_guard() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            Slots = maps:get(slots, P),
            Pct = maps:get(degraded_percent, P),
            Wrong = [
                {Hung, Got}
             || #{after_model := M, seen_live := Live} <- Steps,
                Hung <- [length([K || K <- Slots, maps:get(K, Live, unknown) =:= hung])],
                Got <- [pool_status(M)],
                Got =/= (Hung * 100 > Pct * length(Slots))
            ],
            ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= [])
        end
    ).

prop_hang_reports() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            Slots = maps:get(slots, P),
            Pairs = [
                {[{K, G} || {report_hung, K, _, G} <- E], expected_reports(In, Slots, P)}
             || #{input := In, effects := E} <- Steps
            ],
            Wrong = [Pair || {Got, Want} = Pair <- Pairs, Got =/= Want],
            collect(
                lists:any(fun({Got, _}) -> Got =/= [] end, Pairs),
                ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= [])
            )
        end
    ).

expected_reports({observed, #{children := Cs, live := Live}}, Slots, P) when is_list(Cs) ->
    Hung = [K || K <- Slots, maps:get(K, Live, unknown) =:= hung],
    case length(Hung) * 100 > maps:get(degraded_percent, P) * length(Slots) of
        true -> [];
        false -> [{K, generation(K)} || K <- Hung]
    end;
expected_reports(_, _, _) ->
    [].

%% The generation the simulated pool runs slot K at.
generation(K) -> K + 1.

pool_status(M) ->
    #{conditions := #{pool := C}} = chryso_pool_set:report(M),
    chryso_cond:status(degraded, C).

prop_init_accepts_exactly_the_valid() ->
    ?FORALL(
        Spec,
        oneof([
            params(),
            %% Drawn before the map is built: PropEr does not expand a
            %% generator inside a map.
            ?LET({P, V}, {params(), oneof([[], [1, 1], [-1], not_a_list])}, P#{slots := V}),
            ?LET({P, V}, {params(), oneof([0, -5, x])}, P#{start_deadline_ms := V}),
            ?LET({P, V}, {params(), oneof([-1, 101, x])}, P#{degraded_percent := V}),
            ?LET(P, params(), P#{backoff := #{first_ms => 0}}),
            ?LET(P, params(), maps:remove(slots, P)),
            not_a_map
        ]),
        begin
            Valid =
                case Spec of
                    #{slots := S, start_deadline_ms := D, degraded_percent := Pct, backoff := B} ->
                        is_list(S) andalso S =/= [] andalso
                            lists:all(fun(K) -> is_integer(K) andalso K >= 0 end, S) andalso
                            length(S) =:= length(lists:usort(S)) andalso
                            is_integer(D) andalso D > 0 andalso
                            is_integer(Pct) andalso Pct >= 0 andalso Pct =< 100 andalso
                            element(1, chryso_backoff:new(B)) =:= ok;
                    _ ->
                        false
                end,
            Accepted = element(1, chryso_pool_set:init(Spec)) =:= ok,
            collect(Valid, equals(Accepted, Valid))
        end
    ).

prop_every_outcome_is_reached() ->
    ?FORALL(
        Cases,
        vector(50, case_()),
        begin
            Seen = lists:usort(
                lists:append([outcomes(P, run(P, A)) || {P, A} <- Cases ++ fixed()])
            ),
            Want = [
                quarantined,
                revived,
                unsure,
                stale_crash,
                unreadable,
                adopted,
                degraded,
                not_degraded,
                reported
            ],
            ?WHENFAIL(io:format("never reached: ~p~n", [Want -- Seen]), Want -- Seen =:= [])
        end
    ).

outcomes(P, Steps) ->
    lists:append([
        [
            quarantined
         || K <- maps:get(slots, P),
            chryso_backoff:phase(K, chryso_pool_set:backoff(M)) =:= quarantined
        ] ++
            [
                revived
             || {revive, K} <- [In],
                chryso_backoff:phase(K, chryso_pool_set:backoff(B)) =:= quarantined
            ] ++
            [
                unsure
             || K <- maps:get(slots, P), element(1, as_tuple(chryso_pool_set:slot(K, M))) =:= unsure
            ] ++
            [stale_crash || {crashed, _, _, _} <- [In], chryso_pool_set:event(In, B) =:= B] ++
            [unreadable || {observed, #{children := unreadable}} <- [In]] ++
            [
                adopted
             || {observed, #{children := Cs}} <- [In],
                is_list(Cs),
                {K, _} <- Cs,
                chryso_pool_set:slot(K, B) =:= absent
            ] ++
            [degraded || pool_status(M) =:= true] ++
            [not_degraded || pool_status(M) =:= false] ++
            [reported || {report_hung, _, _, _} <- E]
     || #{input := In, before := B, after_model := M, effects := E} <- Steps
    ]).

as_tuple(T) when is_tuple(T) -> T;
as_tuple(A) -> {A}.

%% Shapes the random runs reach only sometimes.
fixed() ->
    Backoff = #{
        first_ms => 10,
        cap_ms => 40,
        jitter => none,
        clear_ms => infinity,
        budget => 2,
        window_ms => 100000,
        reset_on_success => false,
        seed => 0
    },
    P = #{
        slots => [0, 1, 2, 3, 4], backoff => Backoff, start_deadline_ms => 5, degraded_percent => 20
    },
    Up = [observe, {answer, ok}, {answer, ok}, {answer, ok}, {answer, ok}, {answer, ok}, observe],
    Loop = lists:append(lists:duplicate(3, [{crash, 0}, {tick, 50}, observe, {answer, ok}])),
    [
        %% A crash loop past its budget, then a revival.
        {P, Up ++ Loop ++ [{revive, 0}, {tick, 50}, observe]},
        %% A lost start whose child came up anyway, then a stale crash.
        {P, [observe, {answer, lost_up}, observe, {stale_crash, 0}]},
        %% An orphan adopted by the first reading.
        {P, [{orphan, 2}, observe]},
        %% Two of five hung (degraded at 20%), then one.
        {P, Up ++ [{verdict, 0, hung}, {verdict, 1, hung}, observe, {verdict, 1, healthy}, observe]}
    ].

%% --- the simulated supervisor -----------------------------------------------

case_() ->
    ?LET(P, params(), {P, actions(P)}).

params() ->
    ?LET(
        {Slots, First, Mul, Jitter, Clear, Budget, Window, Seed, D, Pct},
        {
            oneof([
                [0],
                [0, 1],
                [3, 7, 9],
                lists:seq(0, 15),
                ?LET(L, non_empty(list(integer(0, 15))), lists:usort(L))
            ]),
            oneof([1, 10, 100]),
            oneof([1, 4, 16]),
            oneof([none, full, equal]),
            oneof([infinity, 50, 1000]),
            oneof([infinity, 1, 2, 3]),
            oneof([100, 1000]),
            nat(),
            oneof([1, 5, 50]),
            oneof([0, 20, 50, 100])
        },
        #{
            slots => Slots,
            backoff => #{
                first_ms => First,
                cap_ms => First * Mul,
                jitter => Jitter,
                clear_ms => Clear,
                budget => Budget,
                window_ms => Window,
                reset_on_success => false,
                seed => Seed
            },
            start_deadline_ms => D,
            degraded_percent => Pct
        }
    ).

actions(_P) ->
    ?LET(
        W,
        vector(8, integer(0, 4)),
        ?LET(
            N,
            integer(3, 40),
            vector(
                N,
                frequency([
                    {2 + lists:nth(1, W), {tick, oneof([1, 10, 100, 1000])}},
                    {3 + lists:nth(2, W), observe},
                    {1 + lists:nth(3, W), unreadable},
                    {3 + lists:nth(4, W), {answer, oneof([ok, ok, ok, fail, lost, lost_up])}},
                    {1 + lists:nth(5, W), {crash, nat()}},
                    {lists:nth(6, W), {stale_crash, nat()}},
                    {1 + lists:nth(7, W), {verdict, nat(), oneof([healthy, busy, hung, unknown])}},
                    {
                        lists:nth(8, W),
                        oneof([{revive, nat()}, {recover, oneof([readable, unreadable])}])
                    },
                    {1, {orphan, nat()}},
                    {1, {late, oneof([ok, fail, lost]), nat()}}
                ])
            )
        )
    ).

env0(P) ->
    #{
        now => 0,
        slots => maps:get(slots, P),
        children => #{},
        next_inc => 1,
        pending => [],
        live => #{},
        record => #{},
        last_inc => #{},
        reads => 0
    }.

pick(N, #{slots := Slots}) ->
    lists:nth(1 + N rem length(Slots), Slots).

%% A reading of the world now, numbered after every reading so far.
observation_of(#{children := C, live := Live, reads := R} = Env) ->
    Hung = #{K => generation(K) || K := hung <- Live},
    Children = lists:sort(maps:to_list(C)),
    {{observed, #{read => R + 1, children => Children, live => Live, hung => Hung}}, Env#{
        reads := R + 1
    }}.

%% A reading for the generic laws, drawn from `Pick`.
observation(Pick, Slots) ->
    Children = [{K, 1 + (Pick + K) rem 3} || K <- Slots, (Pick + K) rem 2 =:= 0],
    #{
        read => 1 + Pick,
        children => Children,
        live => #{K => lists:nth(1 + (Pick + K) rem 3, [healthy, hung, unknown]) || K <- Slots}
    }.

resolve({tick, Dt}, _M, #{now := Now} = Env) ->
    {{tick, Now + Dt}, Env#{now := Now + Dt}};
resolve(observe, _M, Env) ->
    observation_of(Env);
resolve(unreadable, _M, #{live := Live, reads := R} = Env) ->
    {{observed, #{read => R + 1, children => unreadable, live => Live}}, Env#{reads := R + 1}};
%% An answer to a start no longer out: it changes nothing.
resolve({late, How, N}, _M, Env) ->
    K = pick(N, Env),
    Ref = 1000000 + N,
    case How of
        ok -> {{started, K, Ref, 1}, Env};
        fail -> {{start_failed, K, Ref, refused}, Env};
        lost -> {{deadline, K, Ref}, Env}
    end;
resolve(
    {answer, How},
    _M,
    #{pending := [{K, Ref} | Rest], next_inc := I, children := C, last_inc := L} = Env
) ->
    Env1 = Env#{pending := Rest},
    case {How, C} of
        %% The slot supervisor refuses a second child with the same id
        %% (`already_started`); the engine reports the running one.
        {_, #{K := Existing}} when How =:= ok; How =:= lost_up ->
            {{started, K, Ref, Existing}, Env1};
        {ok, _} ->
            {{started, K, Ref, I}, Env1#{
                children := C#{K => I}, next_inc := I + 1, last_inc := L#{K => I}
            }};
        {fail, _} ->
            {{start_failed, K, Ref, refused}, Env1};
        {lost, _} ->
            {{deadline, K, Ref}, Env1};
        {lost_up, _} ->
            {{deadline, K, Ref}, Env1#{
                children := C#{K => I}, next_inc := I + 1, last_inc := L#{K => I}
            }}
    end;
resolve({answer, _}, _M, #{now := Now} = Env) ->
    {{tick, Now}, Env};
resolve({crash, N}, _M, #{children := C, now := Now, record := R} = Env) ->
    case lists:sort(maps:to_list(C)) of
        [] ->
            {{tick, Now}, Env};
        Kids ->
            {K, I} = lists:nth(1 + N rem length(Kids), Kids),
            {{crashed, K, I, Now}, Env#{
                children := maps:remove(K, C), record := R#{K => maps:get(K, R, []) ++ [Now]}
            }}
    end;
resolve({stale_crash, N}, _M, #{now := Now, last_inc := L} = Env) ->
    K = pick(N, Env),
    {{crashed, K, max(0, maps:get(K, L, 0) - 1), Now}, Env};
resolve({verdict, N, V}, _M, #{live := Live, now := Now} = Env) ->
    {{tick, Now}, Env#{live := Live#{pick(N, Env) => V}}};
%% A controller the operator did not start, as a previous operator
%% incarnation would leave behind.
resolve({orphan, N}, _M, #{children := C, next_inc := I, last_inc := L, now := Now} = Env) ->
    K = pick(N, Env),
    case C of
        #{K := _} ->
            {{tick, Now}, Env};
        #{} ->
            {{tick, Now}, Env#{children := C#{K => I}, next_inc := I + 1, last_inc := L#{K => I}}}
    end;
%% A crash reported late: the down notice arrives `Ago` after the crash.
resolve({old_crash, N, Ago}, M, #{now := Now} = Env) ->
    case resolve({crash, N}, M, Env) of
        {{crashed, K, I, _}, Env1} -> {{crashed, K, I, max(0, Now - Ago)}, Env1};
        Other -> Other
    end;
resolve({revive, N}, _M, Env) ->
    {{revive, pick(N, Env)}, Env};
resolve({recover, readable}, _M, #{record := R} = Env) ->
    {{recovered, R}, Env};
resolve({recover, unreadable}, _M, Env) ->
    {{recovered, unreadable}, Env}.

remember(Effects, #{pending := Pending} = Env) ->
    Env#{pending := Pending ++ [{K, Ref} || {start_child, K, Ref} <- Effects]}.

run(P, Actions) ->
    {ok, M0} = chryso_pool_set:init(P),
    {_, _, _, Steps} = lists:foldl(
        fun(A, {M, Env, Seen, Acc}) ->
            {Input, Env1} = resolve(A, M, Env),
            {_Wake, E, M1} = chryso_reconciler:step(chryso_pool_set, Input, M),
            %% The verdicts the operator last read, which is all it knows.
            Seen1 =
                case Input of
                    {observed, #{live := L}} -> L;
                    _ -> Seen
                end,
            Step = #{
                input => Input,
                effects => E,
                pending_before => maps:get(pending, Env1),
                pending_prior => maps:get(pending, Env),
                before => M,
                after_model => M1,
                env => Env1,
                seen_live => Seen1
            },
            {M1, remember(E, Env1), Seen1, [Step | Acc]}
        end,
        {M0, env0(P), #{}, []},
        Actions
    ),
    lists:reverse(Steps).

last(P, []) ->
    {ok, M0} = chryso_pool_set:init(P),
    {M0, env0(P)};
last(_P, Steps) ->
    #{after_model := M, env := Env, effects := E} = lists:last(Steps),
    {M, remember(E, Env)}.

starts(Steps) ->
    length([x || #{effects := E} <- Steps, {start_child, _, _} <- E]).
