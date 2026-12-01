-module(chryso_metric).
-moduledoc """
One measurement as a value (B6.11): what was measured, in which unit, over
which window, from which source generation, observed when, and either its
value or why it has none. Pure: the caller passes the time, so every law
here holds without a clock.

```
sample = {metric, labels, unit, window, generation, observed_at,
          valid(Value) | invalid(Reason)}
```

Validity only falls. `validate/3` turns a valid sample invalid when it is
stale at the read (older than its window), or when its source generation is
not the one the caller holds current. An invalid sample stays as it is: it
absorbs every later check. A rate between two counter reads is valid only
within one generation and never negative, so a worker restart or a wrapped
counter is a `reset`, never a negative or a zero. A timed sample bracketed
by two reads further apart than its bound was disturbed (the reader was
preempted), and is invalid rather than a figure.

Aggregation keeps the invalid apart: `aggregate/1` folds the valid values
of each `{Metric, Class}` into count, sum, min and max, and tallies the
invalid ones by reason beside them. With no valid sample the value is
`unknown`, never 0. `combine/2` merges two aggregates; it is associative
and commutative with `#{}` as its identity, and `aggregate/1` is a
homomorphism onto it, so per-slot samples can be merged per class and then
per pool in any order.

Labels are drawn from a closed set (`label_keys/0`): class, slot, reason and
phase. A workload id is never a label, so aggregates have bounded
cardinality.

Laws (`prop_metric`), each with the planted defect that breaks it:

- M1: an aggregate equals the aggregate of the valid samples, with every
  invalid one tallied by reason; no valid sample is `unknown` (an invalid
  sample read as 0)
- M2: a sample older than its window at the read is `stale`; one exactly
  its window old is fresh (stale accepted; `>=` for `>`)
- M3: a sample from another generation is `generation` (the generation not
  compared)
- M4: a rate across generations or a falling counter is `reset`, and a
  valid rate is never negative (a negative delta passed)
- M7: a label outside the closed set is refused (`workload` allowed)
- M8: `combine/2` is associative, commutative, has `#{}` as identity, and
  `aggregate(A ++ B) = combine(aggregate(A), aggregate(B))`, exactly over
  integer values (min taken from the first argument). Over floats every
  part but the sum is exact in any grouping, and the sum is within the
  recursive-summation bound, since IEEE addition is not associative
  (`count` summed as `max`)
- M9: a timed sample whose bracket exceeds its bound is `disturbed`; a set
  with fewer good samples than its minimum is not `enough/2` (the bracket
  ignored)
- absorption: validating an invalid sample changes nothing, whatever the
  time or the reader's generation, and for one reader a sample invalid at
  time T is invalid at every later time (stale reset by a later read).
  Across readers of different generations validity is not ordered: the
  generation fence is about the reader
""".

-export([new/6, invalid/2, validate/3, rate/2, timed/4, enough/2]).
-export([aggregate/1, combine/2, label_keys/0, reasons/0, units/0]).
-export([
    valid/1, value/1, reason/1, metric/1, labels/1, unit/1, window/1, generation/1, observed_at/1
]).
-export_type([sample/0, unit/0, reason/0, labels/0, aggregate/0, summary/0]).

-doc "A unit, normalized here once.".
-type unit() :: ms | us | ns | count | per_s | ratio.

-doc """
Why a sample has no value. `empty` is a figure with nothing to measure (a
ratio over zero, the oldest of no pending request), which a zero would
misreport; `detached` is a window whose telemetry handler was found
detached, so its counts are incomplete.
""".
-type reason() ::
    stale
    | generation
    | reset
    | not_ready
    | unreadable
    | disturbed
    | window
    | unknown_source
    | empty
    | detached.

-doc "A sample's labels: keys from `label_keys/0` only.".
-type labels() :: #{
    class => non_neg_integer(), slot => non_neg_integer(), reason => atom(), phase => atom()
}.

-doc "One measurement.".
-opaque sample() :: #{
    metric := atom(),
    labels := labels(),
    unit := unit(),
    window := pos_integer(),
    generation := non_neg_integer(),
    observed_at := integer(),
    value := {valid, number()} | {invalid, reason()}
}.

-doc "The valid values of one metric and class: count, sum, min and max.".
-type summary() ::
    unknown | #{count := pos_integer(), sum := number(), min := number(), max := number()}.

-doc "Per `{Metric, Class}`: the valid summary and the invalid tallies by reason.".
-type aggregate() :: #{
    {atom(), non_neg_integer() | pool} => #{
        value := summary(), invalid := #{reason() => pos_integer()}
    }
}.

-doc "The label keys a sample may carry.".
-spec label_keys() -> [atom()].
label_keys() -> [class, slot, reason, phase].

-doc "Every reason a sample may be invalid for.".
-spec reasons() -> [reason()].
reasons() ->
    [
        stale,
        generation,
        reset,
        not_ready,
        unreadable,
        disturbed,
        window,
        unknown_source,
        empty,
        detached
    ].

-doc "Every unit.".
-spec units() -> [unit()].
units() -> [ms, us, ns, count, per_s, ratio].

-doc """
A valid sample of `Metric` with `Labels`, in `Unit`, over `Window`
milliseconds, from `Generation`, observed at `ObservedAt`, with value
`Value`. Labels outside `label_keys/0` are refused: `badarg`.
""".
-spec new(
    Metric :: atom(),
    Labels :: labels(),
    Unit :: unit(),
    Window :: pos_integer(),
    Source :: {Generation :: non_neg_integer(), ObservedAt :: integer()},
    Value :: number()
) -> sample().
new(Metric, Labels, Unit, Window, {Generation, ObservedAt}, Value) when
    is_atom(Metric),
    is_map(Labels),
    is_integer(Window),
    Window > 0,
    is_integer(Generation),
    Generation >= 0,
    is_integer(ObservedAt),
    is_number(Value)
->
    case maps:keys(Labels) -- label_keys() of
        [] ->
            case lists:member(Unit, units()) of
                true ->
                    #{
                        metric => Metric,
                        labels => Labels,
                        unit => Unit,
                        window => Window,
                        generation => Generation,
                        observed_at => ObservedAt,
                        value => {valid, Value}
                    };
                false ->
                    error(badarg, [Metric, Labels, Unit, Window, {Generation, ObservedAt}, Value])
            end;
        _ ->
            error(badarg, [Metric, Labels, Unit, Window, {Generation, ObservedAt}, Value])
    end.

-doc "The sample made invalid for `Reason`. An invalid sample keeps its first reason.".
-spec invalid(Sample :: sample(), Reason :: reason()) -> sample().
invalid(#{value := {invalid, _}} = S, _Reason) ->
    S;
invalid(S, Reason) ->
    case lists:member(Reason, reasons()) of
        true -> S#{value := {invalid, Reason}};
        false -> error(badarg, [S, Reason])
    end.

-doc """
The sample as a reader at `Now` holding generation `Current` (or `any`, for
a pool-wide figure) may use it: invalid if older than its window, or from
another generation. An invalid sample is returned as it is.
""".
-spec validate(Sample :: sample(), Now :: integer(), Current :: non_neg_integer() | any) ->
    sample().
validate(#{value := {invalid, _}} = S, _Now, _Current) ->
    S;
validate(#{observed_at := At, window := W} = S, Now, _Current) when Now - At > W ->
    invalid(S, stale);
validate(#{generation := G} = S, _Now, Current) when Current =/= any, G =/= Current ->
    invalid(S, generation);
validate(S, _Now, _Current) ->
    S.

-doc """
The rate between two reads of one counter, per second, observed at the
later read: invalid if either read is, if the generations differ or the
counter fell (`reset`), or if no time passed (`window`).
""".
-spec rate(Earlier :: sample(), Later :: sample()) -> sample().
rate(#{value := {invalid, R}} = _Earlier, Later) ->
    invalid(Later#{unit := per_s}, R);
rate(_Earlier, #{value := {invalid, _}} = Later) ->
    Later#{unit := per_s};
rate(#{generation := G1}, #{generation := G2} = Later) when G1 =/= G2 ->
    invalid(Later#{unit := per_s}, reset);
rate(#{value := {valid, V1}}, #{value := {valid, V2}} = Later) when V2 < V1 ->
    invalid(Later#{unit := per_s}, reset);
rate(#{observed_at := T1}, #{observed_at := T2} = Later) when T2 =< T1 ->
    invalid(Later#{unit := per_s}, window);
rate(
    #{value := {valid, V1}, observed_at := T1}, #{value := {valid, V2}, observed_at := T2} = Later
) ->
    Later#{unit := per_s, window := T2 - T1, value := {valid, (V2 - V1) * 1000 / (T2 - T1)}}.

-doc """
A timed sample whose measurement was bracketed by reads at `Before` and
`After`: invalid as `disturbed` when the bracket spans more than `Bound`.
""".
-spec timed(
    Sample :: sample(), Before :: integer(), After :: integer(), Bound :: non_neg_integer()
) ->
    sample().
timed(S, Before, After, Bound) when After - Before > Bound ->
    invalid(S, disturbed);
timed(S, _Before, _After, _Bound) ->
    S.

-doc "Whether `Samples` hold at least `Min` valid ones: fewer gives no figure.".
-spec enough([sample()], non_neg_integer()) -> boolean().
enough(Samples, Min) ->
    length([x || #{value := {valid, _}} <- Samples]) >= Min.

-doc "Per `{Metric, Class}` (`pool` when unclassed), the valid summary and the invalid tallies.".
-spec aggregate([sample()]) -> aggregate().
aggregate(Samples) ->
    lists:foldl(fun(S, Acc) -> combine(Acc, one(S)) end, #{}, Samples).

one(#{metric := M, labels := L, value := V}) ->
    Key = {M, maps:get(class, L, pool)},
    Entry =
        case V of
            {valid, X} -> #{value => #{count => 1, sum => X, min => X, max => X}, invalid => #{}};
            {invalid, R} -> #{value => unknown, invalid => #{R => 1}}
        end,
    #{Key => Entry}.

-doc "Merge two aggregates: associative and commutative, `#{}` the identity.".
-spec combine(aggregate(), aggregate()) -> aggregate().
combine(A, B) ->
    maps:fold(
        fun(K, E, Acc) ->
            case Acc of
                #{K := E0} -> Acc#{K := merge(E0, E)};
                #{} -> Acc#{K => E}
            end
        end,
        A,
        B
    ).

merge(#{value := V1, invalid := I1}, #{value := V2, invalid := I2}) ->
    #{
        value => summary(V1, V2),
        invalid => maps:fold(fun(R, N, Acc) -> Acc#{R => maps:get(R, Acc, 0) + N} end, I1, I2)
    }.

summary(unknown, V) ->
    V;
summary(V, unknown) ->
    V;
summary(#{count := C1, sum := S1, min := L1, max := H1}, #{
    count := C2, sum := S2, min := L2, max := H2
}) ->
    #{count => C1 + C2, sum => S1 + S2, min => min(L1, L2), max => max(H1, H2)}.

-doc "Whether the sample has a value.".
-spec valid(sample()) -> boolean().
valid(#{value := {valid, _}}) -> true;
valid(_) -> false.

-doc "The value, or `none` for an invalid sample: never a zero standing in for one.".
-spec value(sample()) -> number() | none.
value(#{value := {valid, V}}) -> V;
value(_) -> none.

-doc "Why the sample is invalid, or `none`.".
-spec reason(sample()) -> reason() | none.
reason(#{value := {invalid, R}}) -> R;
reason(_) -> none.

-doc "The metric's name.".
-spec metric(sample()) -> atom().
metric(#{metric := M}) -> M.

-doc "The labels.".
-spec labels(sample()) -> labels().
labels(#{labels := L}) -> L.

-doc "The unit.".
-spec unit(sample()) -> unit().
unit(#{unit := U}) -> U.

-doc "The window, in milliseconds.".
-spec window(sample()) -> pos_integer().
window(#{window := W}) -> W.

-doc "The source generation.".
-spec generation(sample()) -> non_neg_integer().
generation(#{generation := G}) -> G.

-doc "When it was observed.".
-spec observed_at(sample()) -> integer().
observed_at(#{observed_at := T}) -> T.
