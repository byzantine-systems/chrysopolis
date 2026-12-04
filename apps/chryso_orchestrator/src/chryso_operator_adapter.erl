-module(chryso_operator_adapter).
-moduledoc """
The `chryso_controller_adapter` of the pool operator (`chryso_pool_set`):
it reads children, crashes and verdicts from `chryso_slot_keeper` and asks
the keeper to start controllers. A hung slot is reported to the slot lifecycle
(`chryso_pool_fleet`) as the intent `{hung, K, G}`. Its answer feeds nothing: the
next reading shows whether the slot still hangs.

The keeper reports crashes as ages, placed here on the operator's clock
(`Now - Age`). Every read carries every crash the keeper kept, as
`{crashed, Slot, Incarnation, At}` before the observation, so a crash is
level-triggered: the model counts an incarnation's crash once and ignores it
after. The order matters: the engine plans after every input, and an
observation that finds the slot gone would start it again before a crash
fed after it could spend the budget. A crashed incarnation is never among
the observed children, so nothing the crash needs comes from the
observation. The first read of an engine (read 1) also carries the kept crash
times as `{recovered, Windows}`, before its observation, so a restarted
operator spends the budgets its predecessor spent before it plans a start. When read 1 is lost, nothing is recovered and the
budgets start fresh: a lost first read must not quarantine the pool.

Params: `#{}`.
""".
-behaviour(chryso_controller_adapter).

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).

-doc false.
-spec read(map()) -> {atom(), term()}.
read(_Params) ->
    chryso_slot_keeper:read_request().

-doc false.
-spec observation(
    {reply, chryso_slot_keeper:read()} | lost, pos_integer(), non_neg_integer(), map()
) ->
    [chryso_pool_set:input()].
observation({reply, Read}, N, Now, _Params) ->
    #{children := Children, crashes := Crashes, windows := Windows, live := Live, hung := Hung} =
        Read,
    At = fun(Age) -> max(0, Now - Age) end,
    Recovered =
        case N of
            1 -> [{recovered, #{K => [At(A) || A <- Ages] || K := Ages <- Windows}}];
            _ -> []
        end,
    Recovered ++ [{crashed, K, Inc, At(Age)} || {K, Inc, Age} <- Crashes] ++
        [{observed, #{read => N, children => Children, live => Live, hung => Hung}}];
observation(lost, N, _Now, _Params) ->
    [{observed, #{read => N, children => unreadable, live => #{}}}].

-doc false.
-spec perform(chryso_pool_set:effect(), #{term() => integer()}, map()) ->
    {request, term(), {atom(), term()}}.
perform({start_child, K, Ref}, _Deadlines, _Params) ->
    {request, Ref, chryso_slot_keeper:start_request(K)};
perform({report_hung, K, Ref, G}, _Deadlines, _Params) ->
    {request, Ref, {chryso_pool_fleet, {intent, {hung, K, G}}}}.

-doc false.
-spec outcome(chryso_pool_set:effect(), term(), non_neg_integer(), map()) ->
    [chryso_pool_set:input()].
outcome({start_child, K, Ref}, {started, Inc}, _Mark, _Params) ->
    [{started, K, Ref, Inc}];
outcome({start_child, K, Ref}, {start_failed, Why}, _Mark, _Params) when is_atom(Why) ->
    [{start_failed, K, Ref, Why}];
outcome(_Effect, _Other, _Mark, _Params) ->
    [].

-doc false.
-spec deadline(chryso_pool_set:effect(), non_neg_integer(), map()) -> [chryso_pool_set:input()].
deadline({start_child, K, Ref}, _Mark, _Params) ->
    [{deadline, K, Ref}];
deadline({report_hung, _K, _Ref, _G}, _Mark, _Params) ->
    [].

-doc false.
-spec sent(pid(), map()) -> none.
sent(_Pid, _Params) ->
    none.

%% A revival acts once: nothing is kept across a restart.
-doc false.
-spec remember(term(), term(), term()) -> term().
remember(_Intent, _Reply, Kept) ->
    Kept.

-doc false.
-spec recall(term()) -> [].
recall(_Kept) ->
    [].
