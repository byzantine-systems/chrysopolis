-module(chryso_poll).
-moduledoc """
A bounded poll: ask a probe at most `Max` times, waiting between asks, and
stop at the first answer that is done. The wait is an input (a probe passes
`fun() -> timer:sleep(Ms) end`), so the module does no I/O and its laws
count asks and waits exactly. The guest probes had about eight copies of
this loop, each with its own bound and count (W29).

`fold/4` threads an accumulator through the asks, for a probe that records
what it saw on the way (the lifecycle phases a slot passed); `until/3` is
`fold/4` with none. The count returned is the asks that answered `wait`,
so a probe done at its `K`th ask reports `K - 1`, and one that never is
reports `Max`. There is no wait after the last ask.

Laws (`prop_poll`), each killed by the planted defect beside it:

- P1 a probe done first at ask `K =< Max` is asked exactly `K` times, the
  wait runs `K - 1` times, and the result is its value and `K - 1` (one
  more ask after done);
- P2 a probe never done within `Max` is asked exactly `Max` times, the wait
  runs `max(0, Max - 1)` times, and the result is `timeout` and `Max` (a
  wait after the last ask);
- P3 the accumulator is the left fold of the asks made, in order (the last
  ask's accumulator dropped);
- P4 `until/3` agrees with `fold/4` over a unit accumulator.
""".

-export([until/3, fold/4]).

-doc "Ask `Probe` until it is done, at most `Max` times, running `Wait` between asks.".
-spec until(Probe, Wait, Max) -> {done, V, Waited} | {timeout, Waited} when
    Probe :: fun(() -> {done, V} | wait),
    Wait :: fun(() -> term()),
    Max :: non_neg_integer(),
    Waited :: non_neg_integer().
until(Probe, Wait, Max) ->
    Step = fun(unit) ->
        case Probe() of
            {done, V} -> {done, V, unit};
            wait -> {wait, unit}
        end
    end,
    case fold(Step, unit, Wait, Max) of
        {done, V, unit, N} -> {done, V, N};
        {timeout, unit, N} -> {timeout, N}
    end.

-doc "`until/3` with an accumulator each ask reads and returns.".
-spec fold(Step, Acc, Wait, Max) -> {done, V, Acc, Waited} | {timeout, Acc, Waited} when
    Step :: fun((Acc) -> {done, V, Acc} | {wait, Acc}),
    Wait :: fun(() -> term()),
    Max :: non_neg_integer(),
    Waited :: non_neg_integer().
fold(Step, Acc, Wait, Max) when is_integer(Max), Max >= 0 ->
    fold(Step, Acc, Wait, Max, 0).

fold(_Step, Acc, _Wait, Max, Max) ->
    {timeout, Acc, Max};
fold(Step, Acc, Wait, Max, N) ->
    case Step(Acc) of
        {done, V, Acc1} ->
            {done, V, Acc1, N};
        {wait, Acc1} when N + 1 =:= Max ->
            {timeout, Acc1, Max};
        {wait, Acc1} ->
            _ = Wait(),
            fold(Step, Acc1, Wait, Max, N + 1)
    end.
