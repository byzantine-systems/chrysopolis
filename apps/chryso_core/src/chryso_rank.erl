-module(chryso_rank).
-moduledoc """
Nearest rank in per mille, as `src/lib/measure/measure.h` defines it: rank
`R` of `N` sorted samples is the sample at index `ceil(R * N / 1000) - 1`,
so 500 is the median, 990 the 99th percentile, 1000 the maximum, and every
rank names a sample that was measured, never an interpolation. The probes'
timing summaries (`chryso_measure`, `chryso_ctl`) read ranks here, so a
guest figure and a fixture's C figure of the same samples are the same
number (W29: the probes had two copies).

Laws (`prop_rank`), each killed by the planted defect beside it:

- K1 `rank(R, Sorted)` is the smallest sample `X` with at least
  `ceil(R * N / 1000)` samples at or below it, the definition restated over
  the unsorted input (floor for ceil);
- K2 ranks are monotone in `R`: `R1 =< R2` gives `rank(R1) =< rank(R2)`, and
  1000 is the maximum (the last index read as `N - 2`);
- K3 a rank outside 1..1000, or no samples, is refused (rank 0 read as the
  first sample);
- K4 `summary/1` is the five ranks of the sorted input, `empty` for none
  (the input left unsorted).
""".

-export([rank/2, summary/1]).
-export_type([per_mille/0, summary/0]).

-doc "A rank: 1 to 1000.".
-type per_mille() :: 1..1000.

-doc "The ranks a probe reports.".
-type summary() :: #{
    count := pos_integer(),
    min := integer(),
    p50 := integer(),
    p90 := integer(),
    p99 := integer(),
    max := integer()
}.

-doc "The nearest-rank sample of rank `R` of `Sorted`, which must be sorted.".
-spec rank(per_mille(), [integer()]) -> {ok, integer()} | {error, empty | bad_rank}.
rank(R, _Sorted) when not is_integer(R); R < 1; R > 1000 ->
    {error, bad_rank};
rank(_R, []) ->
    {error, empty};
rank(R, Sorted) ->
    {ok, lists:nth((R * length(Sorted) + 999) div 1000, Sorted)}.

-doc "The count and five ranks of `Samples`, in any order, or `empty`.".
-spec summary([integer()]) -> summary() | empty.
summary([]) ->
    empty;
summary(Samples) ->
    Sorted = lists:sort(Samples),
    {ok, Min} = rank(1, Sorted),
    {ok, P50} = rank(500, Sorted),
    {ok, P90} = rank(900, Sorted),
    {ok, P99} = rank(990, Sorted),
    {ok, Max} = rank(1000, Sorted),
    #{count => length(Sorted), min => Min, p50 => P50, p90 => P90, p99 => P99, max => Max}.
