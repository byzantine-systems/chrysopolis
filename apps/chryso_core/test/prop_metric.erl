-module(prop_metric).
-moduledoc """
Laws of `chryso_metric`, the sample algebra. Valid samples are built
through `new/6` and invalid ones from them by `invalid/2`, one generator per
class, so every reason is drawn, and each property classifies what it
reached. Observation: a sample's validity, value and reason, and an
aggregate's summary and invalid tallies.

| Law | Planted defect | Caught by |
|---|---|---|
| M1 invalid is never zero | an invalid sample read as 0 in `aggregate/1` | prop_invalid_is_never_zero |
| M1 model | the sum taken as the count (a constant model passes the self-comparison) | prop_aggregate_matches_model |
| M2 freshness | `>=` for `>` in `validate/3` (the boundary stale) | prop_freshness |
| M2 freshness | stale samples accepted | prop_freshness |
| M3 generation fence | the generation not compared | prop_generation_fence |
| M4 counter reset | a falling counter passed as a negative rate | prop_rate_never_negative |
| M4 value | every valid rate read as 0 | prop_rate_never_negative |
| M4 unit | the unit left as the input's on a valid rate | prop_rate_never_negative |
| M4 window | the window left as the input's on a valid rate | prop_rate_never_negative |
| M7 bounded labels | `workload` allowed as a label | prop_labels_are_closed |
| M8 monoid | `min` taken from the first argument in `combine/2` | prop_combine_is_a_monoid (the homomorphism property passes it: its groupings agree on `min` when both sides use the same defective `combine/2`) |
| M8 float sums | `count` summed as `max` in `combine/2` | prop_float_sums_within_bound |
| M9 disturbed | the bracket ignored in `timed/4` | prop_disturbed |
| absorption | a later read making a stale sample fresh again | prop_validity_only_falls |
| S1 ring bound | an unbounded ring (`size` never compared) | prop_ring_is_bounded |
| S1 ring bound | the newest entry dropped at capacity | prop_ring_is_bounded |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_invalid_is_never_zero/0,
    prop_aggregate_matches_model/0,
    prop_freshness/0,
    prop_generation_fence/0,
    prop_rate_never_negative/0,
    prop_labels_are_closed/0,
    prop_aggregate_is_a_homomorphism/0,
    prop_combine_is_a_monoid/0,
    prop_float_sums_within_bound/0,
    prop_disturbed/0,
    prop_validity_only_falls/0,
    prop_ring_is_bounded/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% --- generators -------------------------------------------------------------------

metric() -> oneof([latency, offered, slots_ready]).

labels() ->
    oneof([
        exactly(#{}),
        ?LET(C, range(0, 2), #{class => C}),
        ?LET({C, K}, {range(0, 2), range(0, 15)}, #{class => C, slot => K})
    ]).

valid_sample() -> valid_sample(oneof([range(0, 1000), float()])).

%% M8's exact laws are over integers, where addition is associative; the
%% whole integer domain, bignums included.
int_sample() -> valid_sample(oneof([integer(), ?LET(N, integer(), N * (1 bsl 70))])).

float_sample() -> valid_sample(float()).

valid_sample(Value) ->
    ?LET(
        {M, L, U, W, G, T, V},
        {
            metric(),
            labels(),
            oneof(chryso_metric:units()),
            oneof([1, 100, 2000]),
            range(0, 4),
            range(0, 10000),
            Value
        },
        chryso_metric:new(M, L, U, W, {G, T}, V)
    ).

invalid_sample() ->
    ?LET({S, R}, {valid_sample(), oneof(chryso_metric:reasons())}, chryso_metric:invalid(S, R)).

sample() -> sample(valid_sample()).

sample(Valid) -> frequency([{3, Valid}, {1, invalid_sample()}]).

%% --- laws -------------------------------------------------------------------------

%% An aggregate is the aggregate of the valid samples, with every invalid one
%% tallied by its reason; a key with no valid sample is `unknown`, never 0.
prop_invalid_is_never_zero() ->
    ?FORALL(
        Samples,
        list(sample()),
        begin
            Agg = chryso_metric:aggregate(Samples),
            Valid = chryso_metric:aggregate([S || S <- Samples, chryso_metric:valid(S)]),
            Values = #{K => V || K := #{value := V} <- Agg, V =/= unknown},
            ValidValues = #{K => V || K := #{value := V} <- Valid},
            Tallies = lists:foldl(
                fun(S, Acc) ->
                    case chryso_metric:reason(S) of
                        none -> Acc;
                        R -> Acc#{{key(S), R} => maps:get({key(S), R}, Acc, 0) + 1}
                    end
                end,
                #{},
                Samples
            ),
            Counted = #{{K, R} => N || K := #{invalid := I} <- Agg, R := N <- I},
            Unknown = [
                K
             || K := #{value := unknown} <- Agg,
                [x || S <- Samples, key(S) =:= K, chryso_metric:valid(S)] =/= []
            ],
            aggregate(
                [has_invalid(Samples)],
                Values =:= ValidValues andalso Counted =:= Tallies andalso Unknown =:= []
            )
        end
    ).

%% The aggregate against a direct model, keyed as the module documents: for
%% each {Metric, Class | pool} key, the count, sum, min and max of its valid
%% values computed with lists functions, `unknown` with none, and the
%% invalid ones counted by reason. Integer values, so the sum is exact.
prop_aggregate_matches_model() ->
    ?FORALL(
        Samples,
        list(sample(int_sample())),
        begin
            Keys = lists:usort([key(S) || S <- Samples]),
            Model =
                #{
                    K => #{
                        value =>
                            case
                                [
                                    chryso_metric:value(S)
                                 || S <- Samples, key(S) =:= K, chryso_metric:valid(S)
                                ]
                            of
                                [] ->
                                    unknown;
                                Vs ->
                                    #{
                                        count => length(Vs),
                                        sum => lists:sum(Vs),
                                        min => lists:min(Vs),
                                        max => lists:max(Vs)
                                    }
                            end,
                        invalid => lists:foldl(
                            fun(R, Acc) -> Acc#{R => maps:get(R, Acc, 0) + 1} end,
                            #{},
                            [
                                chryso_metric:reason(S)
                             || S <- Samples, key(S) =:= K, not chryso_metric:valid(S)
                            ]
                        )
                    }
                 || K <- Keys
                },
            Agg = chryso_metric:aggregate(Samples),
            ?WHENFAIL(
                io:format("model ~p~ngot ~p~n", [Model, Agg]),
                collect(length(Keys), Agg =:= Model)
            )
        end
    ).

key(S) -> {chryso_metric:metric(S), maps:get(class, chryso_metric:labels(S), pool)}.

has_invalid(Samples) -> lists:any(fun(S) -> not chryso_metric:valid(S) end, Samples).

%% A sample is stale exactly when it is older than its window at the read,
%% and a fresh one comes back unchanged (its value too, not only its
%% reason). Both sides of the boundary are aimed at.
prop_freshness() ->
    ?FORALL(
        {S, Age},
        {valid_sample(), oneof([range(0, 3000), exactly(edge), exactly(past_edge)])},
        begin
            W = chryso_metric:window(S),
            Elapsed =
                case Age of
                    edge -> W;
                    past_edge -> W + 1;
                    _ -> Age
                end,
            Read = chryso_metric:validate(S, chryso_metric:observed_at(S) + Elapsed, any),
            Holds =
                case Elapsed > W of
                    true -> chryso_metric:reason(Read) =:= stale;
                    false -> Read =:= S
                end,
            collect({Age, Elapsed > W}, Holds)
        end
    ).

%% A sample from any generation but the current one is `generation`.
prop_generation_fence() ->
    ?FORALL(
        {S, Current},
        {valid_sample(), range(0, 4)},
        begin
            Read = chryso_metric:validate(S, chryso_metric:observed_at(S), Current),
            Want =
                case chryso_metric:generation(S) =:= Current of
                    true -> none;
                    false -> generation
                end,
            collect(Want, chryso_metric:reason(Read) =:= Want)
        end
    ).

%% A rate is valid only within one generation, never negative, and a
%% falling counter or a generation change is `reset`.
prop_rate_never_negative() ->
    ?FORALL(
        {{G1, V1, T1, Bad1}, {G2, V2, Dt, Bad2}},
        {read_spec(), read_spec()},
        begin
            T2 = T1 + Dt,
            A = maybe_invalid(chryso_metric:new(offered, #{}, count, 2000, {G1, T1}, V1), Bad1),
            B = maybe_invalid(chryso_metric:new(offered, #{}, count, 2000, {G2, T2}, V2), Bad2),
            R = chryso_metric:rate(A, B),
            %% The documented order: an invalid later read keeps its own
            %% reason (an invalid sample keeps its first), then an invalid
            %% earlier one's, then a generation change or a fall, then no
            %% time passed.
            Want =
                if
                    Bad2 =/= none -> Bad2;
                    Bad1 =/= none -> Bad1;
                    G1 =/= G2 -> reset;
                    V2 < V1 -> reset;
                    Dt =< 0 -> window;
                    true -> none
                end,
            %% Every part observed: the value against the definition, so a
            %% rate read as 0 fails; the unit per second whatever the
            %% outcome; the window the reads' gap when valid; the time and
            %% generation the later read's.
            Value =
                case Want of
                    none -> chryso_metric:value(R) == (V2 - V1) * 1000 / Dt;
                    _ -> chryso_metric:value(R) =:= none
                end,
            Window =
                case Want of
                    none -> chryso_metric:window(R) =:= Dt;
                    _ -> true
                end,
            Ok =
                chryso_metric:reason(R) =:= Want andalso Value andalso Window andalso
                    chryso_metric:unit(R) =:= per_s andalso
                    chryso_metric:observed_at(R) =:= T2 andalso
                    chryso_metric:generation(R) =:= G2,
            ?WHENFAIL(io:format("want ~p got ~p~n", [Want, R]), collect(Want, Ok))
        end
    ).

%% One read: generation, counter value, time (or, for the later read, the
%% gap from the earlier one, ordered or not) and an invalid reason or none.
read_spec() ->
    {
        range(0, 2),
        range(0, 100),
        frequency([{1, exactly(0)}, {6, range(-50, 1000)}]),
        frequency([{4, none}, {1, oneof(chryso_metric:reasons())}])
    }.

maybe_invalid(S, none) -> S;
maybe_invalid(S, Reason) -> chryso_metric:invalid(S, Reason).

%% Labels come from the closed set; any other key is refused.
prop_labels_are_closed() ->
    ?FORALL(
        Key,
        oneof([class, slot, reason, phase, workload, owner, ref, request_id]),
        begin
            Allowed = lists:member(Key, chryso_metric:label_keys()),
            Built =
                case
                    raises:outcome(fun() ->
                        chryso_metric:new(latency, #{Key => 1}, ms, 100, {0, 0}, 1)
                    end)
                of
                    {returned, _} -> ok;
                    {raised, badarg} -> refused
                end,
            collect(
                Key,
                (Built =:= ok) =:= Allowed andalso
                    not lists:member(workload, chryso_metric:label_keys())
            )
        end
    ).

%% `aggregate/1` is a homomorphism onto `combine/2` (integer values).
prop_aggregate_is_a_homomorphism() ->
    ?FORALL(
        {A, B},
        {list(sample(int_sample())), list(sample(int_sample()))},
        chryso_metric:aggregate(A ++ B) =:=
            chryso_metric:combine(chryso_metric:aggregate(A), chryso_metric:aggregate(B))
    ).

%% `combine/2` is associative and commutative with `#{}` as identity
%% (integer values).
prop_combine_is_a_monoid() ->
    ?FORALL(
        {A, B, C},
        {list(sample(int_sample())), list(sample(int_sample())), list(sample(int_sample()))},
        begin
            [X, Y, Z] = [chryso_metric:aggregate(L) || L <- [A, B, C]],
            chryso_metric:combine(X, chryso_metric:combine(Y, Z)) =:=
                chryso_metric:combine(chryso_metric:combine(X, Y), Z) andalso
                chryso_metric:combine(X, Y) =:= chryso_metric:combine(Y, X) andalso
                chryso_metric:combine(X, #{}) =:= X andalso chryso_metric:combine(#{}, X) =:= X
        end
    ).

%% Over floats, any two groupings agree exactly on the keys, counts, min,
%% max and invalid tallies, and their sums differ by at most the recursive
%% summation bound: each is within (n-1)u * sum(|x|) of the exact sum, to
%% first order, u = 2^-53 (Higham, Accuracy and Stability of Numerical
%% Algorithms, 4.2). Min and max compare by `==`, since `0` and `0.0` (or
%% `-0.0`) are one number in either order.
prop_float_sums_within_bound() ->
    ?FORALL(
        {A, B, C},
        {list(sample(float_sample())), list(sample(float_sample())), list(sample(float_sample()))},
        begin
            [X, Y, Z] = [chryso_metric:aggregate(L) || L <- [A, B, C]],
            Left = chryso_metric:combine(X, chryso_metric:combine(Y, Z)),
            Right = chryso_metric:combine(chryso_metric:combine(Z, X), Y),
            Whole = chryso_metric:aggregate(A ++ B ++ C),
            Abs = abs_sums(A ++ B ++ C),
            collect(
                length(A ++ B ++ C) > 2,
                agree(Left, Right, Abs) andalso agree(Left, Whole, Abs)
            )
        end
    ).

agree(P, Q, Abs) ->
    maps:keys(P) =:= maps:keys(Q) andalso
        lists:all(
            fun(K) ->
                #{value := V1, invalid := I1} = maps:get(K, P),
                #{value := V2, invalid := I2} = maps:get(K, Q),
                I1 =:= I2 andalso summary_agree(V1, V2, maps:get(K, Abs, 0.0))
            end,
            maps:keys(P)
        ).

summary_agree(unknown, unknown, _Abs) ->
    true;
summary_agree(
    #{count := N, sum := S1, min := L1, max := H1},
    #{count := N, sum := S2, min := L2, max := H2},
    Abs
) ->
    L1 == L2 andalso H1 == H2 andalso abs(S1 - S2) =< 2 * (N - 1) * math:pow(2, -53) * Abs;
summary_agree(_, _, _) ->
    false.

abs_sums(Samples) ->
    lists:foldl(
        fun(S, Acc) ->
            case chryso_metric:value(S) of
                none -> Acc;
                V -> Acc#{key(S) => maps:get(key(S), Acc, 0.0) + abs(V)}
            end
        end,
        #{},
        Samples
    ).

%% A timed sample whose bracket exceeds its bound is `disturbed`, and a set
%% is `enough` only with its minimum of valid samples.
prop_disturbed() ->
    ?FORALL(
        {S, Before, Span, Bound, Min},
        {valid_sample(), range(0, 1000), range(0, 50), range(0, 50), range(0, 5)},
        begin
            T = chryso_metric:timed(S, Before, Before + Span, Bound),
            Want =
                case Span > Bound of
                    true -> disturbed;
                    false -> none
                end,
            Set = lists:duplicate(Min, S) ++ [chryso_metric:invalid(S, disturbed)],
            collect(
                Want,
                chryso_metric:reason(T) =:= Want andalso
                    chryso_metric:enough(Set, Min) andalso
                    not chryso_metric:enough(Set, Min + 1)
            )
        end
    ).

%% Validity only falls, in the two senses that are true. A sample found
%% invalid absorbs every later check, whatever the time or the reader's
%% generation then. And for one reader (the same generation) a sample
%% invalid at T is invalid at every later T. Across readers it is not so: a
%% sample of generation 3 is `generation` to a reader at 2 and valid to one
%% at 3, which is why the second half holds `Current` fixed.
prop_validity_only_falls() ->
    Reader = oneof([any, range(0, 4)]),
    ?FORALL(
        {S, T1, Dt, Current, Other},
        {sample(), range(0, 5000), range(0, 5000), Reader, Reader},
        begin
            First = chryso_metric:validate(S, T1, Current),
            Later = chryso_metric:validate(S, T1 + Dt, Current),
            Again = chryso_metric:validate(First, T1 + Dt, Other),
            Absorbs =
                chryso_metric:valid(First) orelse
                    (Again =:= First andalso not chryso_metric:valid(Later)),
            collect({chryso_metric:valid(First), Other =:= Current}, Absorbs)
        end
    ).

%% S1: the ring keeps the last `min(N, Capacity)` pushes in order, numbered
%% by push order, and counts the rest as dropped.
prop_ring_is_bounded() ->
    ?FORALL(
        {Capacity, Xs},
        {range(1, 8), list(integer())},
        begin
            R = lists:foldl(fun chryso_metric_ring:push/2, chryso_metric_ring:new(Capacity), Xs),
            N = length(Xs),
            Len = min(N, Capacity),
            Kept = lists:nthtail(N - Len, Xs),
            Want = lists:zip(lists:seq(N - Len + 1, N), Kept),
            Latest =
                case Want of
                    [] -> none;
                    _ -> lists:last(Want)
                end,
            collect(
                N > Capacity,
                chryso_metric_ring:entries(R) =:= Want andalso
                    chryso_metric_ring:dropped(R) =:= N - Len andalso
                    chryso_metric_ring:latest(R) =:= Latest andalso
                    chryso_metric_ring:capacity(R) =:= Capacity
            )
        end
    ).
