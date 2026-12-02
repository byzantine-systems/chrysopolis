-module(prop_poll).
-moduledoc """
Laws of `chryso_poll`, the bounded poll. A probe is a script: the answers it
gives ask by ask (`wait`, or done with the ask's number), so the oracle
knows the first done ask without running the loop. Asks and waits are
counted in `counters` the probe and the wait bump, the observation the laws
compare. Scripts are constructed, never filtered: done within the bound (at it
included), or past it or never.

| Law | Planted defect | Caught by |
|---|---|---|
| P1 done | one more ask after done | prop_done_stops |
| P2 bound | a wait after the last ask | prop_bound |
| P3 fold | the last ask's accumulator dropped on timeout | prop_fold_is_the_asks |
| P4 until | `until/3` reporting the asks, not the waits | prop_until_is_fold (and P1) |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

-export([prop_done_stops/0, prop_bound/0, prop_fold_is_the_asks/0, prop_until_is_fold/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(ASKS, 1).
-define(WAITS, 2).

%% --- generators ---------------------------------------------------------------

%% A bound and the ask (1-based) the probe is first done at, within it.
done_case() -> ?LET(Max, integer(1, 12), {Max, integer(1, Max)}).

%% A bound the probe is never done within: never, or past it.
timeout_case() ->
    ?LET(Max, integer(0, 12), {Max, oneof([never, integer(Max + 1, Max + 3)])}).

%% Either, for the laws that hold over both.
case_() -> oneof([done_case(), timeout_case()]).

%% --- the harness --------------------------------------------------------------

%% A probe done at ask DoneAt, counting its asks; the wait counts too.
scripted(DoneAt) ->
    C = counters:new(2, []),
    Probe = fun() ->
        ok = counters:add(C, ?ASKS, 1),
        case counters:get(C, ?ASKS) of
            DoneAt -> {done, DoneAt};
            _ -> wait
        end
    end,
    Wait = fun() -> counters:add(C, ?WAITS, 1) end,
    {Probe, Wait, C}.

counts(C) -> {counters:get(C, ?ASKS), counters:get(C, ?WAITS)}.

within(never, _Max) -> false;
within(K, Max) -> K =< Max.

%% --- laws ---------------------------------------------------------------------

prop_done_stops() ->
    ?FORALL(
        {Max, DoneAt},
        done_case(),
        begin
            {Probe, Wait, C} = scripted(DoneAt),
            Got = chryso_poll:until(Probe, Wait, Max),
            collect(
                {at_bound, DoneAt =:= Max},
                equals({Got, counts(C)}, {{done, DoneAt, DoneAt - 1}, {DoneAt, DoneAt - 1}})
            )
        end
    ).

prop_bound() ->
    ?FORALL(
        {Max, DoneAt},
        timeout_case(),
        begin
            {Probe, Wait, C} = scripted(DoneAt),
            Got = chryso_poll:until(Probe, Wait, Max),
            collect(
                {zero, Max =:= 0},
                equals({Got, counts(C)}, {{timeout, Max}, {Max, max(0, Max - 1)}})
            )
        end
    ).

%% The accumulator records the ask numbers seen, newest first.
prop_fold_is_the_asks() ->
    ?FORALL(
        {Max, DoneAt},
        case_(),
        begin
            {Probe, Wait, _C} = scripted(DoneAt),
            Step = fun(Seen) ->
                case Probe() of
                    {done, K} -> {done, K, [K | Seen]};
                    wait -> {wait, [length(Seen) + 1 | Seen]}
                end
            end,
            Asked =
                case within(DoneAt, Max) of
                    true -> DoneAt;
                    false -> Max
                end,
            Seen = lists:reverse(lists:seq(1, Asked)),
            Want =
                case within(DoneAt, Max) of
                    true -> {done, DoneAt, Seen, DoneAt - 1};
                    false -> {timeout, Seen, Max}
                end,
            equals(chryso_poll:fold(Step, [], Wait, Max), Want)
        end
    ).

prop_until_is_fold() ->
    ?FORALL(
        {Max, DoneAt},
        case_(),
        begin
            {P1, W1, _} = scripted(DoneAt),
            {P2, W2, _} = scripted(DoneAt),
            Step = fun(unit) ->
                case P2() of
                    {done, V} -> {done, V, unit};
                    wait -> {wait, unit}
                end
            end,
            Expected =
                case chryso_poll:fold(Step, unit, W2, Max) of
                    {done, V, unit, N} -> {done, V, N};
                    {timeout, unit, N} -> {timeout, N}
                end,
            equals(chryso_poll:until(P1, W1, Max), Expected)
        end
    ).

%% --- anchors ------------------------------------------------------------------

%% Done at the third of five asks: two waits; never done in three: three
%% asks, two waits; no asks at all for a bound of zero.
anchor_test() ->
    {P, W, C} = scripted(3),
    ?assertEqual({done, 3, 2}, chryso_poll:until(P, W, 5)),
    ?assertEqual({3, 2}, counts(C)),
    {P2, W2, C2} = scripted(never),
    ?assertEqual({timeout, 3}, chryso_poll:until(P2, W2, 3)),
    ?assertEqual({3, 2}, counts(C2)),
    {P3, W3, C3} = scripted(1),
    ?assertEqual({timeout, 0}, chryso_poll:until(P3, W3, 0)),
    ?assertEqual({0, 0}, counts(C3)).
