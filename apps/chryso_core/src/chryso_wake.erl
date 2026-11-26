-module(chryso_wake).
-moduledoc """
When a controller wants to run next, as a value: the scheduling contract a
reconciler's `plan` returns. One controller often answers for many keys (the
pool operator for every slot), so wakes combine, and the engine arms one
timer for the result.

| Constructor | Meaning | `next/1` |
|---|---|---|
| `converged()` | nothing due: run again on the next observation or intent | `none` |
| `wait()` | something is pending that only an observation can settle | `none` |
| `at(T, Why)` | run at time `T`, to `requeue` a scheduled refresh or `retry` after a failure | `T` |
| `blocked(Reason)` | the intent is invalid: no timer, run again only when intent or observation changes | `none` |

`combine/2` keeps the earliest time (and every reason given for it), and
the union of everything else. A blocked key never hides another key's
timer: one bad key must not stop the others, so combining is not "the most
severe wins".

`combine` makes wakes a semilattice, and `next/1` is a homomorphism from it
to the earlier of two times. Laws (`prop_wake`), each with the planted
defect that breaks it:

- `combine` is associative, commutative and idempotent, with `converged()`
  its identity, so the order in which keys are folded never matters (the
  first argument's reasons kept on a tie)
- `next(combine(A, B))` is the earlier of `next(A)` and `next(B)`, with
  `none` above every time (the later time kept)
- a blocked key never yields or hides a time: `next(combine(blocked(R),
  W)) = next(W)` (blocked dominating everything)
- every constructor and the tie of two timers are reached
""".

-export([converged/0, wait/0, at/2, blocked/1, combine/2, next/1, view/1, all/1]).
-export_type([wake/0, why/0, view/0]).

-doc "Why a timer is set.".
-type why() :: requeue | retry.

-doc "The one observation of a wake.".
-type view() :: #{
    at := none | {integer(), [why()]},
    wait := boolean(),
    blocked := [atom()]
}.

-doc "When to run next.".
-opaque wake() :: view().

-define(IS_WHY(W), (W =:= requeue orelse W =:= retry)).

-doc "Nothing due: the identity of `combine/2`.".
-spec converged() -> wake().
converged() ->
    #{at => none, wait => false, blocked => []}.

-doc "Pending on an observation, with no timer of its own.".
-spec wait() -> wake().
wait() ->
    (converged())#{wait := true}.

-doc "Run at time `T`, to `requeue` or to `retry`.".
-spec at(T :: integer(), Why :: why()) -> wake().
at(T, Why) when is_integer(T), ?IS_WHY(Why) ->
    (converged())#{at := {T, [Why]}}.

-doc "The intent is invalid for `Reason`: no timer.".
-spec blocked(Reason :: atom()) -> wake().
blocked(Reason) when is_atom(Reason) ->
    (converged())#{blocked := [Reason]}.

-doc "Both wakes: the earliest time, and the union of the rest.".
-spec combine(A :: wake(), B :: wake()) -> wake().
combine(#{at := AtA, wait := WA, blocked := BA}, #{at := AtB, wait := WB, blocked := BB}) ->
    #{at => earliest(AtA, AtB), wait => WA orelse WB, blocked => lists:umerge(BA, BB)}.

-spec earliest(none | {integer(), [why()]}, none | {integer(), [why()]}) ->
    none | {integer(), [why()]}.
earliest(none, At) -> At;
earliest(At, none) -> At;
earliest({T, WA}, {T, WB}) -> {T, lists:umerge(WA, WB)};
earliest({TA, _} = A, {TB, _}) when TA < TB -> A;
earliest(_, B) -> B.

-doc "Every wake in `Wakes`, combined: `converged()` for none.".
-spec all(Wakes :: [wake()]) -> wake().
all(Wakes) ->
    lists:foldl(fun combine/2, converged(), Wakes).

-doc "The time to run at, or `none` when only an observation or intent can.".
-spec next(Wake :: wake()) -> none | integer().
next(#{at := none}) -> none;
next(#{at := {T, _}}) -> T.

-doc "The wake's one observation.".
-spec view(Wake :: wake()) -> view().
view(Wake) ->
    Wake.
