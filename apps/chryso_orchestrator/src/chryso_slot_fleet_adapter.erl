-module(chryso_slot_fleet_adapter).
-moduledoc """
The `chryso_controller_adapter` of the slot lifecycle (`chryso_slot_fleet`).
It reads every slot from one pool snapshot (`chryso_pool_port`), commits
identities through the port, STARTs and STOPs slots through
`chryso_root_port`, fenced by the snapshot's Root generation and sequence,
and tells `chryso_dispatch` to drain a slot, to abandon what it holds
when the drain timed out, or to settle a faulted slot's requests before a
newer generation is committed (B6.10). A RECLAIM_SLOT goes to Root as a
START or STOP does.

A commit's success carries the identity CRC `chryso_pool_identity`
computes from what was committed, so readiness is judged under the CRC the
BEAM wrote. Root's results are classed as `chryso_effect` classes them:
`ok` and `already_done` acted, `stale` and `rate_limited` retry, anything
else refused. An answer that is no outcome (never sent, or lost) feeds
nothing, so the deadline settles it, and a lost read feeds nothing either:
a slot is never judged from an unread pool.

Kept across a restart: nothing here. A restarted fleet rebuilds each slot
from its first snapshot (`chryso_slot_life:adopt/2`): the owner comes from
the identity page, and an incarnation it did not start is STOPped before
anything is committed to the slot.

Params: `#{classes := [Class], child_base := Base}`.
""".
-behaviour(chryso_controller_adapter).

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).

-type params() :: #{classes := [non_neg_integer()], child_base := non_neg_integer()}.

-doc false.
-spec read(params()) -> {atom(), term()}.
read(_Params) ->
    chryso_pool_port:snapshot_request().

-doc false.
-spec observation(
    {reply, chryso_pool_port:snapshot()} | lost, pos_integer(), non_neg_integer(), params()
) ->
    [term()].
observation({reply, Snapshot}, N, _Now, _Params) ->
    [{observed, Snapshot#{read => N}}];
observation(lost, _N, _Now, _Params) ->
    [].

-doc false.
-spec perform(term(), #{term() => integer()}, params()) -> {request, term(), {atom(), term()}}.
perform({commit, K, Ref, G, Workload}, _Deadlines, _Params) ->
    {request, Ref, chryso_pool_port:commit_request(K, G, Workload)};
perform({Kind, K, _Ref, G} = Effect, _Deadlines, _Params) when
    Kind =:= drain; Kind =:= abandon; Kind =:= settle
->
    %% The dispatcher holds the slot's journal: only it publishes the DRAIN
    %% and answers what it still holds.
    {request, element(3, Effect), {chryso_dispatch, {Kind, K, G}}};
perform({Op, K, Ref, G, Fence}, Deadlines, #{child_base := Base}) when
    Op =:= start; Op =:= stop; Op =:= reclaim
->
    At = maps:get(Ref, Deadlines, erlang:monotonic_time(millisecond) + 1000),
    {request, Ref, chryso_root_port:slot_command_request(Ref, Op, Base + K, Fence, G, At)}.

-doc false.
-spec outcome(term(), term(), non_neg_integer(), params()) -> [term()].
outcome({commit, K, Ref, G, Workload}, ok, _Mark, #{classes := Classes}) ->
    Crc = chryso_pool_identity:crc(K, lists:nth(K + 1, Classes), G, Workload),
    [{to, K, {committed, Ref, Crc}}];
outcome({commit, K, Ref, _G, _W}, {refused, Why}, _Mark, _Params) ->
    [{to, K, {commit_refused, Ref, Why}}];
outcome({Op, K, Ref, _G, _Fence}, {ok, Result}, _Mark, _Params) when
    Op =:= start; Op =:= stop; Op =:= reclaim
->
    [{to, K, {root_reply, Ref, class(Result)}}];
outcome({Kind, K, Ref, _G}, ok, _Mark, _Params) when
    Kind =:= drain; Kind =:= abandon; Kind =:= settle
->
    [{to, K, {answered, Ref}}];
outcome(_Effect, _NoOutcome, _Mark, _Params) ->
    [].

class(Result) when Result =:= ok; Result =:= already_done -> acted;
class(Result) when Result =:= stale; Result =:= rate_limited -> retry;
class(Result) -> {refused, Result}.

-doc false.
-spec deadline(term(), non_neg_integer(), params()) -> [term()].
deadline(Effect, _Mark, _Params) ->
    K = element(2, Effect),
    Ref = element(3, Effect),
    [{to, K, {deadline, Ref}}].

-doc false.
-spec sent(pid(), params()) -> none.
sent(_Pid, _Params) ->
    none.

-doc false.
-spec remember(term(), term(), term()) -> none.
remember(_Intent, _Reply, _Kept) ->
    none.

-doc false.
-spec recall(term()) -> [].
recall(_Kept) ->
    [].
