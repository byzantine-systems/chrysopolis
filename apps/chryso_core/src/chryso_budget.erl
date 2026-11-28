-module(chryso_budget).
-moduledoc """
Disruption budgets: how many members of a pool an operator may disrupt at
once (restart, stop, roll to a new generation). A budget is a limit, valid
in a window of the model's own clock.

| Limit | Cap over a pool of `Total` |
|---|---|
| `{percent, P}` | `ceil(Total * P / 100)`, so a non-empty pool with `P > 0` allows one |
| `{count, N}` | `N` |
| `zero` | 0: frozen |
| `unlimited` | `infinity` |

`new/1` validates a list of budgets, each a map with exactly the keys
`limit` and `window`, counts and window bounds below 2^64, into the opaque
`budgets()` the other functions take.

`cap/3` is a homomorphism from budgets under `++` to caps under `min`, with
identity `infinity` (no budget limits nothing): the most restrictive
applicable budget wins, and order and repeats do not matter. A budget
outside its window `[From, Until)` does not apply. Callers that want a
default limit pass it as a budget.

`allowed/5` subtracts the members already disrupting and those not ready,
so a rollout that breaks members throttles itself, and is never negative.
The formula follows Karpenter's disruption budgets
(https://karpenter.sh/docs/concepts/disruption/#nodepool-disruption-budgets).
""".

-export([new/1, to_list/1, cap/3, allowed/5]).
-export_type([budgets/0, budget/0, limit/0, window/0, cap/0]).

-define(U64, 16#FFFFFFFFFFFFFFFF).

-doc "How many members a budget lets go at once.".
-type limit() :: {percent, 0..100} | {count, non_neg_integer()} | zero | unlimited.

-doc "When a budget applies, in the model's milliseconds: always, or `[From, Until)`.".
-type window() :: always | {non_neg_integer(), non_neg_integer()}.

-doc "A limit and the window it applies in.".
-type budget() :: #{limit := limit(), window := window()}.

-doc "Validated budgets, built by `new/1`.".
-opaque budgets() :: [budget()].

-doc "A cap on concurrent disruptions.".
-type cap() :: non_neg_integer() | infinity.

-doc "Validate budgets: the set, or the first malformed one.".
-spec new(Budgets :: term()) -> {ok, budgets()} | {error, {bad_budget, term()}}.
new(Budgets) when is_list(Budgets) ->
    case [B || B <- Budgets, not valid(B)] of
        [] -> {ok, Budgets};
        [Bad | _] -> {error, {bad_budget, Bad}}
    end;
new(Other) ->
    {error, {bad_budget, Other}}.

-doc "The budgets, in the order given.".
-spec to_list(Budgets :: budgets()) -> [budget()].
to_list(Budgets) ->
    Budgets.

-spec valid(term()) -> boolean().
valid(#{limit := L, window := W} = B) when map_size(B) =:= 2 ->
    valid_limit(L) andalso valid_window(W);
valid(_) ->
    false.

-spec valid_limit(term()) -> boolean().
valid_limit({percent, P}) -> is_integer(P) andalso P >= 0 andalso P =< 100;
valid_limit({count, N}) -> is_integer(N) andalso N >= 0 andalso N =< ?U64;
valid_limit(zero) -> true;
valid_limit(unlimited) -> true;
valid_limit(_) -> false.

-spec valid_window(term()) -> boolean().
valid_window(always) ->
    true;
valid_window({From, Until}) ->
    is_integer(From) andalso is_integer(Until) andalso 0 =< From andalso From < Until andalso
        Until =< ?U64;
valid_window(_) ->
    false.

-doc "The cap the budgets applicable at `Now` put on a pool of `Total`.".
-spec cap(Budgets :: budgets(), Total :: non_neg_integer(), Now :: non_neg_integer()) -> cap().
cap(Budgets, Total, Now) when is_integer(Total), Total >= 0, is_integer(Now), Now >= 0 ->
    lists:foldl(
        fun(#{limit := L, window := W}, Acc) ->
            case applies(W, Now) of
                true -> least(limit(L, Total), Acc);
                false -> Acc
            end
        end,
        infinity,
        Budgets
    ).

-doc """
How many more members may be disrupted now: the cap, less those disrupting
and those not ready, never below zero.
""".
-spec allowed(
    Budgets :: budgets(),
    Total :: non_neg_integer(),
    Disrupting :: non_neg_integer(),
    NotReady :: non_neg_integer(),
    Now :: non_neg_integer()
) -> cap().
allowed(Budgets, Total, Disrupting, NotReady, Now) when
    is_integer(Disrupting), Disrupting >= 0, is_integer(NotReady), NotReady >= 0
->
    case cap(Budgets, Total, Now) of
        infinity -> infinity;
        Cap -> max(0, Cap - Disrupting - NotReady)
    end.

-spec applies(window(), non_neg_integer()) -> boolean().
applies(always, _Now) -> true;
applies({From, Until}, Now) -> From =< Now andalso Now < Until.

-spec limit(limit(), non_neg_integer()) -> cap().
limit({percent, P}, Total) -> (Total * P + 99) div 100;
limit({count, N}, _Total) -> N;
limit(zero, _Total) -> 0;
limit(unlimited, _Total) -> infinity.

-spec least(cap(), cap()) -> cap().
least(infinity, B) -> B;
least(A, infinity) -> A;
least(A, B) -> min(A, B).
