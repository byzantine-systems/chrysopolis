-module(chryso_admit).
-moduledoc """
The pool's admission gate: a fixed token rate over the caller's clock, and
the tallies of what it was offered (B6.7). It refills with
`chryso_root_bucket`'s arithmetic, so a burst of `Burst` is admitted at
once and then at most one request per `Interval` ticks.

Every offer is counted before the gate decides, so throttling can never
hide demand: `offer/2` counts the request as offered, then either admits it
or rejects it as `rate`. The other rejections (`noslot`, `full`,
`expired`) are decided after admission by the dispatcher and recorded with
`reject/2`, which moves an admitted request to its rejection, never adds
one.

Laws (`prop_admit`), each with the planted defect that breaks it:

- accounting: `offered = admitted + rate + noslot + full + expired` after
  every operation (a rejection counted without moving it out of admitted)
- rate: over any `E` ticks, at most `Burst + ceil(E / Interval)` offers
  are admitted by the gate, where `Interval` is `Window` divided by `Burst`
  rounded up. The ceiling is the refill progress a window can inherit from
  before it (the refill rounded down to a shorter interval)
- the clock only goes forward: a sample below the highest one seen is taken
  as that highest one, so it admits exactly what the highest clock would
  (a backwards sample used as it came). The dispatcher's clock is
  monotonic; this keeps the gate's rate whatever a caller passes
""".

-export([new/3, offer/2, reject/2, tallies/1, tokens/1]).
-export_type([gate/0, tallies/0, reason/0]).

-doc "Why an offered request was not admitted, or was admitted and then refused.".
-type reason() :: rate | noslot | full | expired.

-doc "What the gate has seen.".
-type tallies() :: #{
    offered := non_neg_integer(),
    admitted := non_neg_integer(),
    rate := non_neg_integer(),
    noslot := non_neg_integer(),
    full := non_neg_integer(),
    expired := non_neg_integer()
}.

-doc "A gate: its bucket and tallies.".
-opaque gate() :: #{
    bucket := chryso_root_bucket:bucket(),
    tallies := tallies(),
    seen := non_neg_integer()
}.

-doc """
A full gate of `Burst` tokens refilled with `Burst` tokens every `Window`
ticks, at `Now`. `Burst` 0 or `Window` 0 admits nothing ever.
""".
-spec new(Burst :: non_neg_integer(), Window :: non_neg_integer(), Now :: non_neg_integer()) ->
    gate().
new(Burst, Window, Now) when
    is_integer(Burst), Burst >= 0, is_integer(Window), Window >= 0, is_integer(Now), Now >= 0
->
    Bucket =
        case Burst > 0 andalso Window > 0 of
            true -> chryso_root_bucket:new(Burst, Window, Now, true);
            %% An off bucket with no tokens: nothing is ever admitted.
            false -> chryso_root_bucket:new(0, 0, Now, true)
        end,
    #{
        bucket => Bucket,
        seen => Now,
        tallies => #{offered => 0, admitted => 0, rate => 0, noslot => 0, full => 0, expired => 0}
    }.

-doc "Offer one request at `Now`: counted as offered, then admitted or refused as `rate`.".
-spec offer(Now :: non_neg_integer(), gate()) -> {admitted | rate, gate()}.
offer(Now, #{bucket := B, tallies := T, seen := Seen} = G) when is_integer(Now), Now >= 0 ->
    Clock = max(Now, Seen),
    case chryso_root_bucket:take(Clock, true, B) of
        {ok, B1} ->
            {admitted, G#{bucket := B1, seen := Clock, tallies := bump([offered, admitted], T)}};
        {limited, B1} ->
            {rate, G#{bucket := B1, seen := Clock, tallies := bump([offered, rate], T)}}
    end.

-doc """
An admitted request was refused after the gate, for `Reason`: it moves from
admitted to that rejection. Refused when nothing admitted is left to move.
""".
-spec reject(noslot | full | expired, gate()) -> {ok | refused, gate()}.
reject(Reason, #{tallies := #{admitted := 0}} = G) when
    Reason =:= noslot; Reason =:= full; Reason =:= expired
->
    {refused, G};
reject(Reason, #{tallies := #{admitted := A} = T} = G) when
    Reason =:= noslot; Reason =:= full; Reason =:= expired
->
    {ok, G#{tallies := bump([Reason], T#{admitted := A - 1})}}.

-doc "The tallies.".
-spec tallies(gate()) -> tallies().
tallies(#{tallies := T}) -> T.

-doc "Tokens held now, before any refill.".
-spec tokens(gate()) -> non_neg_integer().
tokens(#{bucket := B}) -> chryso_root_bucket:tokens(B).

bump(Keys, T) ->
    lists:foldl(fun(K, Acc) -> Acc#{K := maps:get(K, Acc) + 1} end, T, Keys).
