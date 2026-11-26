-module(chryso_pool).
-moduledoc """
Probe for the worker pool's status device, `/dev/chrysopool`
(`src/pd/beam/control/runtime_pool_dev.c`).

`slots/4` reads one pool snapshot and one Root status page, decodes them
through `chryso_pool_page`, joins each slot with the want the caller passes
(the generation and identity CRC the fixture wrote, from its console lines,
so the probe never derives a CRC itself), and derives the slot's conditions
with `chryso_slot_observe`. It prints one framed run with one `slot` record
per slot and judges nothing: the testbed holds the expectations.

The orchestrator's modules are loaded, never started, so the probe takes
neither `/dev/chrysoctl` nor a controller with it.
""".

-include("orchestrator_abi.hrl").

-export([slots/4]).

-define(POOL, "/dev/chrysopool").

-doc """
Print `POOL.<TAG>` with one `slot` record per slot of a pool of `Small`
small and `Large` large slots whose slot 0 is Root child `ChildBase`, each
judged against its entry in `Wants` (`{Slot, Generation, Crc}`). Malformed
wants, or a device or status failure, give one `error` record naming the
source and its reason instead.
""".
-spec slots(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), [
    chryso_pool_page:want_spec()
]) ->
    ok.
slots(Tag, {Small, Large}, ChildBase, Wants) ->
    Name = chryso_test:tag(Tag),
    ok = chryso_orch:load_modules(),
    Layout = #{
        classes => lists:duplicate(Small, 0) ++ lists:duplicate(Large, 1),
        child_base => ChildBase
    },
    Records =
        case
            {
                chryso_pool_page:wants(Wants, Small + Large),
                read_pool(Small + Large),
                chryso_ctl:read_page()
            }
        of
            {{ok, BySlot}, {ok, Pool}, {ok, Root}} ->
                [
                    {slot, chryso_pool_page:report(S, maps:get(K, BySlot, none))}
                 || #{slot := K} = S <- chryso_pool_page:slots(Pool, Root, Layout)
                ];
            {{error, Reason}, _, _} ->
                [{error, [{source, wants}, {reason, Reason}]}];
            {_, {error, Reason}, _} ->
                [{error, [{source, pool}, {reason, Reason}]}];
            {_, _, {error, Reason}} ->
                [{error, [{source, status}, {reason, Reason}]}]
        end,
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

%% One open, one read of the whole snapshot. The device answers the whole
%% snapshot or an errno, and reports a torn page in band, so there is
%% nothing to retry here. Every reason is an atom, which a frame can carry.
-spec read_pool(non_neg_integer()) -> {ok, binary()} | {error, atom()}.
read_pool(Slots) ->
    Size = Slots * ?CHRYSO_WORKER_STATUS_SIZE,
    case file:open(?POOL, [read, raw, binary]) of
        {ok, F} ->
            Result = file:read(F, Size),
            ok = file:close(F),
            case Result of
                {ok, Bytes} when byte_size(Bytes) =:= Size -> {ok, Bytes};
                {ok, _Bytes} -> {error, short};
                eof -> {error, eof};
                {error, Reason} when is_atom(Reason) -> {error, Reason};
                {error, _Reason} -> {error, read}
            end;
        {error, Reason} when is_atom(Reason) ->
            {error, Reason};
        {error, _Reason} ->
            {error, open}
    end.
