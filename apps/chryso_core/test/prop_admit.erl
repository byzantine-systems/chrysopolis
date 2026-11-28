-module(prop_admit).
-moduledoc """
Laws of `chryso_admit`, over histories of offers and post-gate rejections
on a clock that mostly rises by small steps, sometimes jumps, and sometimes
goes back. Bursts come from a menu (0, 1, 2, 7, 64) and windows from
another (0, 1, 10, 1000), so the off gate, a one-token gate and a
fast-refilling one are all drawn.

| Planted defect | Caught by |
|---|---|
| a rejection counted without moving it out of admitted | prop_accounting |
| the refill interval rounded down | prop_rate_bound |
| a backwards sample used as it came | prop_backwards_clock_is_the_highest |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_accounting/0,
    prop_rate_bound/0,
    prop_backwards_clock_is_the_highest/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

burst() -> oneof([0, 1, 2, 7, 64]).
window() -> oneof([0, 1, 10, 1000]).

%% A step: an offer after the clock moves, or a post-gate rejection.
step() ->
    frequency([
        {6, {offer, frequency([{8, range(0, 5)}, {2, range(6, 3000)}, {1, back}])}},
        {2, {reject, oneof([noslot, full, expired])}}
    ]).

%% Runs a history: every state, with the clock it was offered at.
run(Burst, Window, Steps) ->
    G0 = chryso_admit:new(Burst, Window, 1000),
    {Trace, _, _} = lists:foldl(
        fun
            ({offer, back}, {Acc, G, Now}) ->
                Now1 = max(0, Now - 7),
                {R, G1} = chryso_admit:offer(Now1, G),
                {[{offer, Now1, R, G, G1} | Acc], G1, Now1};
            ({offer, D}, {Acc, G, Now}) ->
                {R, G1} = chryso_admit:offer(Now + D, G),
                {[{offer, Now + D, R, G, G1} | Acc], G1, Now + D};
            ({reject, Why}, {Acc, G, Now}) ->
                {R, G1} = chryso_admit:reject(Why, G),
                {[{reject, Why, R, G, G1} | Acc], G1, Now}
        end,
        {[], G0, 1000},
        Steps
    ),
    lists:reverse(Trace).

adds_up(G) ->
    #{offered := O, admitted := A, rate := R, noslot := N, full := F, expired := E} =
        chryso_admit:tallies(G),
    O =:= A + R + N + F + E.

prop_accounting() ->
    ?FORALL(
        {B, W, Steps},
        {burst(), window(), list(step())},
        begin
            Trace = run(B, W, Steps),
            Bad = [T || {_, _, _, _, G1} = T <- Trace, not adds_up(G1)],
            Refused = [x || {reject, _, refused, _, _} <- Trace],
            aggregate(
                [{refused_reject, Refused =/= []}],
                ?WHENFAIL(io:format("broken after ~p~n", [Bad]), Bad =:= [])
            )
        end
    ).

%% Only monotone clocks, so the rate law's interval is well defined.
prop_rate_bound() ->
    ?FORALL(
        {B, W, Gaps},
        %% Mostly bursts at one instant, so the gate runs dry and refills
        %% decide; sometimes a gap past any interval.
        {burst(), window(), list(frequency([{6, 0}, {3, range(1, 3)}, {1, range(4, 3000)}]))},
        begin
            Trace = run(B, W, [{offer, D} || D <- Gaps]),
            Interval =
                case B > 0 andalso W > 0 of
                    true -> W div B + min(1, W rem B);
                    false -> infinity
                end,
            %% For every window [i, j] of the history: admitted in it is at
            %% most Burst + elapsed div Interval.
            Admits = [{Now, R} || {offer, Now, R, _, _} <- Trace],
            Bad = [
                {I, J}
             || I <- lists:seq(1, length(Admits)),
                J <- lists:seq(I, length(Admits)),
                begin
                    Slice = lists:sublist(Admits, I, J - I + 1),
                    {T0, _} = lists:nth(I, Admits),
                    {T1, _} = lists:nth(J, Admits),
                    N = length([x || {_, admitted} <- Slice]),
                    Allowed =
                        case Interval of
                            infinity -> B;
                            _ -> B + (T1 - T0 + Interval - 1) div Interval
                        end,
                    N > Allowed
                end
            ],
            aggregate([{burst, B}], ?WHENFAIL(io:format("over ~p~n", [Bad]), Bad =:= []))
        end
    ).

%% A history with backwards samples admits exactly what the same history
%% does with every sample raised to the highest clock seen before it.
prop_backwards_clock_is_the_highest() ->
    ?FORALL(
        {B, W, Steps},
        {burst(), window(), list(step())},
        begin
            Trace = run(B, W, Steps),
            Offers = [{Now, R} || {offer, Now, R, _, _} <- Trace],
            {Raised, _} = lists:mapfoldl(
                fun({N, _}, Hi) -> {max(N, Hi), max(N, Hi)} end, 1000, Offers
            ),
            G0 = chryso_admit:new(B, W, 1000),
            {Again, _} = lists:mapfoldl(fun(N, G) -> chryso_admit:offer(N, G) end, G0, Raised),
            Back = length([x || {N, Hi} <- lists:zip([N || {N, _} <- Offers], Raised), N < Hi]),
            aggregate(
                [{went_back, Back > 0}],
                [R || {_, R} <- Offers] =:= Again
            )
        end
    ).
