-module(chryso_slot_adapter).
-moduledoc """
The `chryso_controller_adapter` of one slot's liveness controller
(`chryso_slot_live`): it reads the slot through `chryso_pool_port`, sends
round bumps through it, and keeps the slot's want across a controller
restart. Each read carries the slot's last committed identity as its want, so
the controller watches whatever the slot lifecycle started.

A bump that was never sent or whose answer was lost is no outcome: its
deadline settles it as `issue_lost`. A read that was lost feeds nothing, so
it never answers a round (the batch rule counts only absorbed reads).

Params: `#{slot := K}`.
""".
-behaviour(chryso_controller_adapter).

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).

-type params() :: #{slot := non_neg_integer()}.

-doc false.
-spec read(params()) -> {atom(), term()}.
read(#{slot := K}) ->
    chryso_pool_port:read_request(K).

-doc false.
-spec observation(
    {reply, chryso_pool_port:read()} | lost, pos_integer(), non_neg_integer(), params()
) ->
    [chryso_slot_live:input()].
observation({reply, Read}, N, _Now, _Params) ->
    [{observed, Read#{read => N}}];
observation(lost, _N, _Now, _Params) ->
    [].

-doc false.
-spec perform(chryso_slot_live:effect(), #{term() => integer()}, params()) ->
    {request, pos_integer(), {atom(), term()}}.
perform({bump, Ref, K, G}, _Deadlines, _Params) ->
    {request, Ref, chryso_pool_port:bump_request(K, G)}.

-doc false.
-spec outcome(chryso_slot_live:effect(), chryso_pool_port:answer(), non_neg_integer(), params()) ->
    [chryso_slot_live:input()].
outcome({bump, Ref, _, _}, {ok, Round, Ticks}, Mark, _Params) ->
    [{reply, Ref, {ok, Round, Ticks}, Mark}];
outcome({bump, Ref, _, _}, {refused, Why}, Mark, _Params) ->
    [{reply, Ref, {refused, Why}, Mark}];
outcome(_Effect, {not_sent, _Why}, _Mark, _Params) ->
    [];
outcome(_Effect, lost, _Mark, _Params) ->
    [].

-doc false.
-spec deadline(chryso_slot_live:effect(), non_neg_integer(), params()) ->
    [chryso_slot_live:input()].
deadline({bump, Ref, _, _}, Mark, _Params) ->
    [{deadline, Ref, Mark}].

-doc false.
-spec sent(pid(), params()) -> none.
sent(_Pid, _Params) ->
    none.

-doc false.
-spec remember({want, chryso_slot_live:want()}, ok, term()) -> chryso_slot_live:want().
remember({want, Want}, ok, _Kept) ->
    Want.

-doc false.
-spec recall(none | chryso_slot_live:want()) -> [chryso_slot_live:input()].
recall(none) ->
    [];
recall(Want) ->
    [{want, Want}].
