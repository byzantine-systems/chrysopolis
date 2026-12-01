-module(chryso_pool_metrics).
-moduledoc """
The pool's metrics as samples (B6.11): one pure function from what a reader
saw (the port's pool snapshot, the slot lifecycle's view, the dispatcher's
stats) at time `Now` to `chryso_metric` samples. Units and reasons are set
here, once.

Per class (labels `#{class}`):

| Metric | Unit | Meaning |
|---|---|---|
| `slots_ready` | count | slots ready on the join (below) |
| `slots_pending` | count | starting, backing off, or called ready by the fleet but not by the snapshot |
| `slots_draining` | count | draining or stopping |
| `slots_quarantined` | count | quarantined |
| `slots_gone` | count | gone |
| `slots_unassigned` | count | unassigned |
| `start_to_ready` | ms | per started slot (labels `#{class, slot}`), the last start's time to ready, `not_ready` until it is |

A slot counts as ready only on the join (law M5, the lifecycle's L5): the
fleet calls it ready, Root's row is live at the fleet's generation, and the
worker's page is ready at that generation. A fleet-ready slot the snapshot
contradicts counts as pending, so ready capacity is never overstated. The
six counts of a class sum to its slots.

Pool-wide (no class label), from the dispatcher: `offered`, `admitted`,
`rejected` (by `reason`: rate, noslot, full, expired), `pending`,
`in_flight`, `terminal` (the admitted requests answered: the answers
`ok`, `failed`, `expired`, `cancelled`, `unknown` and `retry`, counted by
the dispatcher apart from the gate), `accepted_to_terminal` (ratio),
`retries` (answers `{retry, _}`), and `oldest_pending` (ms).

What could not be read is invalid, never zero (M1): an unreadable snapshot
or view makes every class count `unreadable`, an unreadable dispatcher every
dispatcher figure; a ratio over zero admitted and the oldest of no pending
request are `empty`. Class counts carry Root's generation as their source,
slot figures the slot's generation, dispatcher figures generation 0 (they
are the BEAM's own and outlive no restart).

Laws (`prop_pool_metrics`), each with the planted defect that breaks it:

- M5: a class's ready count is the number of its slots on the join, and
  its six counts sum to its slots (a starting slot counted ready)
- M6: `offered = admitted + rejected` over the reasons, and
  `admitted = terminal + pending`, at every step of a dispatcher history,
  two counts kept apart (the gate's and the answers'), so a request
  answered twice or never breaks it (an expiry counted twice; `retry`
  left out of the terminal answers)
- M1 here: an unreadable input makes its samples `unreadable`, never zero
  (a missing snapshot read as an empty pool)
- M5 also: a slot's `start_to_ready` is its last start's time to ready,
  and `not_ready` while that start has not reached it (an older start's
  `ready_at` reported)
- M7: every label is from `chryso_metric:label_keys/0`, and no sample
  names a workload (the owner as a label)
""".

-export([samples/2, samples/3]).
-export_type([inputs/0]).

-doc """
What one sampler read saw: each slot's class, slot 0 first, and the
snapshot, fleet view and dispatcher stats, each `unreadable` when the read
failed.
""".
-type inputs() :: #{
    classes := [non_neg_integer()],
    snapshot := map() | unreadable,
    fleet := #{non_neg_integer() => map()} | unreadable,
    dispatch := map() | unreadable
}.

%% The default window: two of the sampler's default 1000 ms periods, so a
%% sample is fresh until the next read and stale after a missed one.
-define(WINDOW, 2000).
%% The answers an admitted request ends with (`chryso_dispatch_core`); a
%% request turned away is answered `busy` or `rejected` instead.
-define(TERMINAL, [ok, failed, expired, cancelled, unknown, retry]).
%% The life's phases that follow a start.
-define(STARTED, [starting, backoff, ready, draining, stopping]).
-define(PHASES, [ready, pending, draining, quarantined, gone, unassigned]).

-doc "Every sample one read gives, at `Now`, over the default 2000 ms window.".
-spec samples(inputs(), integer()) -> [chryso_metric:sample()].
samples(In, Now) ->
    samples(In, Now, ?WINDOW).

-doc """
Every sample one read gives, at `Now`, each fresh for `Window` ms: a
sampler reading every P ms passes 2P, so one missed read makes its samples
stale.
""".
-spec samples(inputs(), integer(), pos_integer()) -> [chryso_metric:sample()].
samples(#{classes := Classes} = In, Now, Window) when is_integer(Window), Window > 0 ->
    At = {Now, Window},
    class_samples(Classes, In, At) ++ slot_samples(Classes, In, At) ++
        dispatch_samples(maps:get(dispatch, In), At).

%% --- per class ------------------------------------------------------------------

class_samples(Classes, #{snapshot := Snap, fleet := Fleet}, At) ->
    ClassIds = lists:usort(Classes),
    case readable(Snap, Fleet) of
        {ok, RootGen} ->
            Phases = [{class_of(K, Classes), phase(K, Snap, Fleet)} || K <- slots(Classes)],
            [
                count(
                    Phase, C, RootGen, At, length([x || {C1, P} <- Phases, C1 =:= C, P =:= Phase])
                )
             || C <- ClassIds, Phase <- ?PHASES
            ];
        unreadable ->
            [
                chryso_metric:invalid(count(Phase, C, 0, At, 0), unreadable)
             || C <- ClassIds, Phase <- ?PHASES
            ]
    end.

readable(#{fence := #{root_generation := G}}, Fleet) when is_map(Fleet) -> {ok, G};
readable(_Snap, _Fleet) -> unreadable.

count(Phase, Class, Gen, {Now, W}, N) ->
    chryso_metric:new(metric_of(Phase), #{class => Class}, count, W, {Gen, Now}, N).

%% A closed mapping, never an atom built at run time.
metric_of(ready) -> slots_ready;
metric_of(pending) -> slots_pending;
metric_of(draining) -> slots_draining;
metric_of(quarantined) -> slots_quarantined;
metric_of(gone) -> slots_gone;
metric_of(unassigned) -> slots_unassigned.

slots(Classes) -> lists:seq(0, length(Classes) - 1).

class_of(K, Classes) -> lists:nth(K + 1, Classes).

%% The slot's phase for the counts: the fleet's, but ready only on the join.
phase(K, Snap, Fleet) ->
    case maps:get(K, Fleet, #{}) of
        #{phase := ready, gen := G} ->
            case joined(K, G, Snap) of
                true -> ready;
                false -> pending
            end;
        #{phase := P} ->
            group(P);
        #{} ->
            unassigned
    end.

%% Every `chryso_slot_life:phase()` but ready, exactly: an unknown phase is
%% a crash, never a count.
group(starting) -> pending;
group(backoff) -> pending;
group(draining) -> draining;
group(stopping) -> draining;
group(quarantined) -> quarantined;
group(gone) -> gone;
group(unassigned) -> unassigned.

joined(K, G, #{slots := Slots}) ->
    case [S || #{slot := S1} = S <- Slots, S1 =:= K] of
        [
            #{
                root := #{state := live, slot_generation := G},
                worker := #{generation := G, phase := ready}
            }
        ] ->
            true;
        _ ->
            false
    end;
joined(_K, _G, _Snap) ->
    false.

%% --- per slot -------------------------------------------------------------------

%% One `start_to_ready` per slot with a start: the time from its last start
%% to ready, or `not_ready` while that start has not reached ready. The life
%% keeps `ready_at` across a restart, so a `ready_at` before the last start
%% is an older start's and is never reported (nor clamped to 0).
slot_samples(Classes, #{fleet := Fleet}, At) when is_map(Fleet) ->
    [
        start_to_ready(K, class_of(K, Classes), V, At)
     || K := #{phase := P} = V <- Fleet, lists:member(P, ?STARTED)
    ];
slot_samples(_Classes, _In, _At) ->
    [].

start_to_ready(K, Class, #{ready_at := R, started_at := S, gen := G}, {Now, W}) ->
    Labels = #{class => Class, slot => K},
    case R of
        R when is_integer(R), R >= S ->
            chryso_metric:new(start_to_ready, Labels, ms, W, {G, Now}, R - S);
        _ ->
            chryso_metric:invalid(
                chryso_metric:new(start_to_ready, Labels, ms, W, {G, Now}, 0), not_ready
            )
    end.

%% --- dispatcher -----------------------------------------------------------------

%% The dispatcher's figures: metric, labels and unit, in one table. A read
%% fills each from the stats; a lost read makes each `unreadable` from the
%% table itself, so no figure carries a reason the read did not find.
-define(DISPATCH, [
    {offered, #{}, count},
    {admitted, #{}, count},
    {rejected, #{reason => rate}, count},
    {rejected, #{reason => noslot}, count},
    {rejected, #{reason => full}, count},
    {rejected, #{reason => expired}, count},
    {pending, #{}, count},
    {in_flight, #{}, count},
    {terminal, #{}, count},
    {accepted_to_terminal, #{}, ratio},
    {retries, #{}, count},
    {oldest_pending, #{}, ms}
]).

dispatch_samples(Stats, {Now, W}) ->
    Values =
        case Stats of
            unreadable -> #{};
            #{} -> figures(Stats)
        end,
    [
        case maps:get({Metric, Labels}, Values, {invalid, unreadable}) of
            {invalid, Reason} ->
                chryso_metric:invalid(
                    chryso_metric:new(Metric, Labels, Unit, W, {0, Now}, 0), Reason
                );
            V ->
                chryso_metric:new(Metric, Labels, Unit, W, {0, Now}, V)
        end
     || {Metric, Labels, Unit} <- ?DISPATCH
    ].

figures(#{core := T} = Stats) ->
    #{offered := O, admitted := A, rate := Rate, noslot := No, full := Full, expired := Exp} = T,
    Answers = maps:get(answers, Stats, #{}),
    Terminal = lists:sum([maps:get(Kind, Answers, 0) || Kind <- ?TERMINAL]),
    #{
        {offered, #{}} => O,
        {admitted, #{}} => A,
        {rejected, #{reason => rate}} => Rate,
        {rejected, #{reason => noslot}} => No,
        {rejected, #{reason => full}} => Full,
        {rejected, #{reason => expired}} => Exp,
        {pending, #{}} => lists:sum(maps:values(maps:get(per_slot, Stats, #{}))),
        {in_flight, #{}} => lists:sum(maps:values(maps:get(in_flight, Stats, #{}))),
        {terminal, #{}} => Terminal,
        %% A ratio over nothing admitted, and the oldest of nothing waiting,
        %% have no value: `empty`, never 0.
        {accepted_to_terminal, #{}} =>
            case A of
                0 -> {invalid, empty};
                _ -> Terminal / A
            end,
        {retries, #{}} => maps:get(retry, Answers, 0),
        {oldest_pending, #{}} =>
            case maps:get(oldest_pending_ms, Stats, none) of
                none -> {invalid, empty};
                Age -> Age
            end
    }.
