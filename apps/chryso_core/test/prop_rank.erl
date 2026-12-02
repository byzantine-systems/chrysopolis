-module(prop_rank).
-moduledoc """
Laws of `chryso_rank`, nearest rank in per mille as `measure.h` defines it.
The oracle restates the definition over the unsorted input, never an index:
the smallest sample with at least `ceil(R * N / 1000)` samples at or below
it. Samples are drawn from a narrow range so ties are common, and ranks from
a mix weighted toward the five a probe reports and the boundaries.

| Law | Planted defect | Caught by |
|---|---|---|
| K1 definition | floor for ceil in `rank/2` | prop_rank_is_the_definition (and K4) |
| K2 maximum | the last index read as `N - 2` | prop_rank_is_monotone (and K1, K4) |
| K3 refusal | rank 0 read as the first sample | prop_bad_rank_refused |
| K4 summary | the input left unsorted in `summary/1` | prop_summary_is_the_ranks |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

-export([
    prop_rank_is_the_definition/0,
    prop_rank_is_monotone/0,
    prop_bad_rank_refused/0,
    prop_summary_is_the_ranks/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% --- generators ---------------------------------------------------------------

samples() -> non_empty(list(integer(-5, 20))).

per_mille() ->
    frequency([
        {3, elements([1, 500, 900, 990, 1000])},
        {1, elements([2, 499, 501, 999])},
        {4, integer(1, 1000)}
    ]).

%% --- the oracle ---------------------------------------------------------------

%% The smallest sample with at least ceil(R * N / 1000) samples at or below it.
definition(R, Xs) ->
    Need = (R * length(Xs) + 999) div 1000,
    lists:min([X || X <- Xs, length([Y || Y <- Xs, Y =< X]) >= Need]).

%% --- laws ---------------------------------------------------------------------

prop_rank_is_the_definition() ->
    ?FORALL(
        {R, Xs},
        {per_mille(), samples()},
        collect(
            {ties, length(lists:usort(Xs)) < length(Xs), reported,
                lists:member(R, [1, 500, 900, 990, 1000])},
            equals(chryso_rank:rank(R, lists:sort(Xs)), {ok, definition(R, Xs)})
        )
    ).

prop_rank_is_monotone() ->
    ?FORALL(
        {R1, R2, Xs},
        {per_mille(), per_mille(), samples()},
        begin
            Sorted = lists:sort(Xs),
            {ok, A} = chryso_rank:rank(min(R1, R2), Sorted),
            {ok, B} = chryso_rank:rank(max(R1, R2), Sorted),
            A =< B andalso chryso_rank:rank(1000, Sorted) =:= {ok, lists:max(Xs)}
        end
    ).

prop_bad_rank_refused() ->
    ?FORALL(
        {Bad, Good, Xs},
        {
            oneof([0, -1, 1001, 2.5, ?SUCHTHAT(I, integer(), I < 1 orelse I > 1000)]),
            per_mille(),
            list(integer())
        },
        chryso_rank:rank(Bad, lists:sort(Xs)) =:= {error, bad_rank} andalso
            chryso_rank:rank(Good, []) =:= {error, empty}
    ).

prop_summary_is_the_ranks() ->
    ?FORALL(
        Xs,
        list(integer(-5, 20)),
        case Xs of
            [] ->
                chryso_rank:summary(Xs) =:= empty;
            _ ->
                equals(chryso_rank:summary(Xs), #{
                    count => length(Xs),
                    min => definition(1, Xs),
                    p50 => definition(500, Xs),
                    p90 => definition(900, Xs),
                    p99 => definition(990, Xs),
                    max => definition(1000, Xs)
                })
        end
    ).

%% --- anchors ------------------------------------------------------------------

%% Ten samples worked by hand: p50 is index ceil(5) - 1 = 4, p90 index 8, p99
%% index ceil(9.9) - 1 = 9; the odd count's median is the middle sample.
anchor_test() ->
    Xs = [7, 3, 9, 1, 5, 2, 8, 4, 10, 6],
    ?assertEqual(
        #{count => 10, min => 1, p50 => 5, p90 => 9, p99 => 10, max => 10},
        chryso_rank:summary(Xs)
    ),
    ?assertEqual({ok, 3}, chryso_rank:rank(500, [1, 3, 9])).
