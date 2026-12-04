-module(chryso_pool_page).
-moduledoc """
The bytes of one `/dev/chrysopool` snapshot and one Root status page as each
slot's `chryso_slot_observe` facts: Root's row for the slot and the slot's
status page, plus the page's counters as `stats` for the laws that will use
them. The want is the caller's, so it is not here.

A page reads:

| Bytes | Worker |
|---|---|
| every byte zero | `dormant`, never written |
| a valid magic and version, an odd or zero `status_seq` | `torn` |
| any other codec reject | `invalid`, with the reject in `stats` |
| a page whose `slot` or `class` is not this window's | `invalid`, reject `foreign` |
| otherwise | the decoded fields |

The snapshot is every slot's status page, then every slot's completion
window (16 + 16 pages of 4096 bytes for the shipped pool), then every slot's
64-byte identity header. A snapshot of the wrong length reads every slot
`torn`, with reject `size`.

`identities/2` reads the identity headers, which only the BEAM writes and
which outlive a BEAM restart. A header names a commit only when its seal is
the one `chryso_pool_identity:crc/4` computes from its slot, the slot's
class, its generation and its workload: `#{generation, workload}`. Anything
else, a never-written header included, is `none`. So a restarted BEAM learns
which workload a slot ran only from a commit some BEAM made, never from
bytes that merely look like one.

`completions/2` reads the windows. beam_server copies only the entries past
the BEAM's own `completion_ack` up to the head, and leaves the others zero,
so a window reads:

| Window | Result |
|---|---|
| every byte zero | `dormant` |
| a snapshot of the wrong length | `torn` |
| a header `check_completion_journal_header/1` rejects | `{invalid, Reject}` |
| otherwise | the generation, the head, and each copied entry in sequence order, checked by `check_completion_journal_entry/2`: `{Seq, Entry}` or `{Seq, {corrupt, Reject}}` |

Only the header and the entries taken are judged, never the whole page:
older slots may be rewritten once acknowledged, which is why the codec
splits the journal checker.
A Root page the codec rejects, or a row with an unknown state, is `unknown`.

The result holds integers and atoms only, never a slice of the snapshot, so
keeping it does not pin the 64 KiB read (a sub-binary keeps its parent
alive).

The layout (each slot's class, and the Root child of slot 0) is an argument,
since the Erlang projection does not carry the pool's shape.

`wants/2` checks the wants a caller supplies (each slot in the pool at most
once, a generation in 1..2^64-1, a CRC in 0..2^32-1), so a typo can never
pass for "no want". `report/2` flattens one slot and its conditions into
fields whose values are integers and atoms only, the shape a console frame
can carry.

Laws (`prop_pool_page`):

- a valid page decodes to the fields it was encoded from
- zero is dormant
- an odd sequence under a valid magic is torn and never dormant
- a stable page the codec rejects is invalid
- one slot's bytes never change another slot's result
- a foreign page is invalid
- the core's phase, reason and Root state sets equal the codec's
- any bytes at all give one result per slot from the closed set
- slot K's Root row is child `child_base + K`
- a decoded result holds no binary, so it never pins the snapshot it came from
- every report is a frame record (unique, unreserved keys, integer or atom
  values)
- `wants/2` accepts exactly the well-formed lists
- a window decodes to exactly the copied entries, in sequence order; an
  entry the split checker rejects reads `corrupt` and leaves the others
  alone; a zero window is dormant; a window holds no binary that pins the
  snapshot
""".

-export([slots/3, completions/2, identities/2, committed/3, wants/2, report/2]).
-export_type([layout/0, slot/0, stats/0, reject/0, want_spec/0, window/0, completion/0]).

-doc """
The pool's shape: `classes` holds each slot's class in slot order, and
`child_base` is Root's child id for slot 0.
""".
-type layout() :: #{classes := [non_neg_integer()], child_base := non_neg_integer()}.

-doc "Why a page reads `torn` or `invalid`, or `none` when it does not.".
-type reject() :: none | foreign | chryso_abi_codec:reject().

-doc """
The page's counters, kept out of the conditions until a law uses them, and
its `status_seq` (0 when the page was not decoded), which the slot
controller compares across reads of one generation.
""".
-type stats() :: #{
    reject := reject(),
    health := chryso_abi_codec:worker_health() | none,
    accepted := non_neg_integer(),
    completed := non_neg_integer(),
    failed := non_neg_integer(),
    queue_depth := non_neg_integer(),
    request_ack := non_neg_integer(),
    status_seq := non_neg_integer()
}.

-doc "One slot's facts.".
-type slot() :: #{
    slot := non_neg_integer(),
    root := chryso_slot_observe:root_row(),
    worker := chryso_slot_observe:worker(),
    stats := stats()
}.

-doc "One completion the worker published, its payload copied out of the snapshot.".
-type completion() :: #{
    request_id := non_neg_integer(),
    workload_id := non_neg_integer(),
    kind := chryso_abi_codec:completion_kind(),
    status := chryso_abi_codec:completion_status(),
    payload := binary()
}.

-doc "One slot's completion window.".
-type window() ::
    dormant
    | torn
    | {invalid, chryso_abi_codec:reject()}
    | #{
        generation := pos_integer(),
        head := non_neg_integer(),
        entries := [{pos_integer(), completion() | {corrupt, chryso_abi_codec:reject()}}]
    }.

-doc "A want as a caller writes it: slot, generation, identity CRC.".
-type want_spec() :: {non_neg_integer(), pos_integer(), non_neg_integer()}.

-define(PAGE, 4096).
-define(IDENTITY, 64).
%% One slot's share of a snapshot: its status page, its completion window
%% and its identity header.
-define(PER_SLOT, (2 * ?PAGE + ?IDENTITY)).
-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(U32, 16#FFFFFFFF).
%% Compared with =:=, which compiles to one exact test against a literal. A
%% head pattern of the same bits would extract a 32768-bit integer first.
-define(ZERO_PAGE, <<0:(?PAGE * 8)>>).

-doc "Each slot's facts, slot 0 first, from a pool snapshot and a Root page.".
-spec slots(Pool :: binary(), Root :: binary(), layout()) -> [slot()].
slots(Pool, Root, #{classes := Classes, child_base := Base}) ->
    Rows = root_rows(Root),
    Whole = byte_size(Pool) =:= length(Classes) * ?PER_SLOT,
    [
        slot(K, Class, Whole, Pool, row(Rows, Base + K))
     || {K, Class} <- lists:enumerate(0, Classes)
    ].

-doc "Each slot's completion window, slot 0 first, from a pool snapshot of `Slots` slots.".
-spec completions(Pool :: binary(), Slots :: non_neg_integer()) -> [window()].
completions(Pool, Slots) when byte_size(Pool) =:= Slots * ?PER_SLOT ->
    [window(binary:part(Pool, (Slots + K) * ?PAGE, ?PAGE)) || K <- lists:seq(0, Slots - 1)];
completions(_Pool, Slots) ->
    lists:duplicate(Slots, torn).

-doc """
Each slot's last commit, slot 0 first, from a pool snapshot: `none`, or
the generation and workload of a header the BEAM sealed for that slot.
""".
-spec identities(Pool :: binary(), layout()) ->
    [none | #{generation := pos_integer(), workload := non_neg_integer()}].
identities(Pool, #{classes := Classes}) ->
    N = length(Classes),
    case byte_size(Pool) =:= N * ?PER_SLOT of
        true ->
            [
                identity(K, Class, binary:part(Pool, 2 * N * ?PAGE + K * ?IDENTITY, ?IDENTITY))
             || {K, Class} <- lists:enumerate(0, Classes)
            ];
        false ->
            lists:duplicate(N, none)
    end.

-spec identity(non_neg_integer(), non_neg_integer(), binary()) ->
    none | #{generation := pos_integer(), workload := non_neg_integer()}.
identity(K, Class, Bytes) ->
    case chryso_abi_codec:worker_identity_header_from_binary(Bytes) of
        #{slot := K, class := Class, generation := G, workload_ref := W, crc32 := Crc} when
            G > 0
        ->
            case chryso_pool_identity:crc(K, Class, G, W) of
                Crc -> #{generation => G, workload => W};
                _ -> none
            end;
        _ ->
            none
    end.

-doc """
The generation and CRC of the identity last committed to slot `K` of `Slots`,
as its header states them, or `none`. The seal is not recomputed: the worker
checks it, and only a worker that took it reports this CRC.
""".
-spec committed(Pool :: binary(), K :: non_neg_integer(), Slots :: pos_integer()) ->
    none | #{generation := pos_integer(), identity_crc := non_neg_integer()}.
committed(Pool, K, Slots) when byte_size(Pool) =:= Slots * ?PER_SLOT ->
    Bytes = binary:part(Pool, 2 * Slots * ?PAGE + K * ?IDENTITY, ?IDENTITY),
    case chryso_abi_codec:worker_identity_header_from_binary(Bytes) of
        #{slot := K, generation := G, crc32 := Crc} when G > 0 ->
            #{generation => G, identity_crc => Crc};
        _ ->
            none
    end;
committed(_Pool, _K, _Slots) ->
    none.

-spec window(binary()) -> window().
window(Bytes) when Bytes =:= ?ZERO_PAGE ->
    dormant;
window(<<_:16/binary, G:64/little, Head:64/little, _/binary>> = Bytes) ->
    case chryso_abi_codec:check_completion_journal_header(Bytes) of
        ok ->
            Live = min(Head, 15),
            #{
                generation => G,
                head => Head,
                entries => [
                    {Seq, entry(Bytes, Seq)}
                 || Seq <- lists:seq(Head - Live + 1, Head),
                    Live > 0,
                    copied(Bytes, Seq)
                ]
            };
        {error, Reject} ->
            {invalid, Reject}
    end.

%% beam_server leaves the entries the BEAM already acked zero.
-spec copied(binary(), pos_integer()) -> boolean().
copied(Bytes, Seq) ->
    binary:part(Bytes, slot_at(Seq), 256) =/= <<0:2048>>.

-spec slot_at(pos_integer()) -> non_neg_integer().
slot_at(Seq) -> 256 + ((Seq - 1) rem 15) * 256.

-spec entry(binary(), pos_integer()) -> completion() | {corrupt, chryso_abi_codec:reject()}.
entry(Bytes, Seq) ->
    case chryso_abi_codec:check_completion_journal_entry(Bytes, Seq) of
        ok ->
            E = chryso_abi_codec:journal_entry_from_binary(binary:part(Bytes, slot_at(Seq), 256)),
            #{kind := KindWire, status := StatusWire, payload := P, payload_length := Len} = E,
            maybe
                {ok, Kind} ?= chryso_abi_codec:completion_kind_to_atom(KindWire),
                {ok, Status} ?= chryso_abi_codec:completion_status_to_atom(StatusWire),
                #{
                    request_id => maps:get(request_id, E),
                    workload_id => maps:get(workload_id, E),
                    kind => Kind,
                    status => Status,
                    %% A copy, so a held result never pins the snapshot.
                    payload => binary:copy(binary:part(P, 0, Len))
                }
            else
                error -> {corrupt, unknown_kind}
            end;
        {error, Reject} ->
            {corrupt, Reject}
    end.

-doc """
The wants for a pool of `Slots` slots, by slot, or `{error, bad_want}` when
any entry is malformed, out of range or repeats a slot.
""".
-spec wants(term(), non_neg_integer()) ->
    {ok, #{non_neg_integer() => chryso_slot_observe:want()}} | {error, bad_want}.
wants(List, Slots) when is_list(List) ->
    Valid = lists:all(fun(W) -> valid_want(W, Slots) end, List),
    Keys = [K || {K, _, _} <- List],
    case Valid andalso length(lists:usort(Keys)) =:= length(List) of
        true ->
            {ok, maps:from_list([{K, #{generation => G, identity_crc => C}} || {K, G, C} <- List])};
        false ->
            {error, bad_want}
    end;
wants(_List, _Slots) ->
    {error, bad_want}.

-spec valid_want(term(), non_neg_integer()) -> boolean().
valid_want({K, G, C}, Slots) when
    is_integer(K),
    K >= 0,
    K < Slots,
    is_integer(G),
    G >= 1,
    G =< ?U64,
    is_integer(C),
    C >= 0,
    C =< ?U32
->
    true;
valid_want(_W, _Slots) ->
    false.

-doc """
One slot and its conditions under `Want` as flat fields, values integers and
atoms only. The identity CRC is `icrc`, since a frame owns `crc`.
""".
-spec report(slot(), chryso_slot_observe:want()) -> [{atom(), atom() | integer()}].
report(#{slot := K, root := Root, worker := Worker, stats := #{reject := Reject}}, Want) ->
    C = chryso_slot_observe:conditions(#{root => Root, worker => Worker, want => Want}),
    Conditions = [launched, registered, initialized, failed, superseded],
    [{slot, K}] ++ root_fields(Root) ++ worker_fields(Worker) ++ [{reject, Reject}] ++
        [{Cond, element(1, maps:get(Cond, C))} || Cond <- Conditions] ++
        [{why, maps:get(reason, C)}, {wanted, element(2, maps:get(launched, C))}].

-spec root_fields(chryso_slot_observe:root_row()) -> [{atom(), atom() | integer()}].
root_fields(unknown) ->
    [{root, unknown}];
root_fields(#{state := State, slot_generation := G}) ->
    [{root, State}, {root_gen, G}].

-spec worker_fields(chryso_slot_observe:worker()) -> [{atom(), atom() | integer()}].
worker_fields(Kind) when is_atom(Kind) ->
    [{worker, Kind}];
worker_fields(#{
    generation := G,
    phase := Phase,
    reason := Reason,
    progress := P,
    round_echo := R,
    heartbeat_ticks := T,
    identity_crc := Crc
}) ->
    [
        {worker, page},
        {gen, G},
        {phase, Phase},
        {reason, Reason},
        {progress, P},
        {round, R},
        {ticks, T},
        {icrc, Crc}
    ].

-spec slot(
    non_neg_integer(),
    non_neg_integer(),
    boolean(),
    binary(),
    chryso_slot_observe:root_row()
) -> slot().
slot(K, _Class, false, _Pool, Root) ->
    #{slot => K, root => Root, worker => torn, stats => stats(size)};
slot(K, Class, true, Pool, Root) ->
    {Worker, Stats} = page(K, Class, binary:part(Pool, K * ?PAGE, ?PAGE)),
    #{slot => K, root => Root, worker => Worker, stats => Stats}.

-spec page(non_neg_integer(), non_neg_integer(), binary()) ->
    {chryso_slot_observe:worker(), stats()}.
page(_K, _Class, Bytes) when Bytes =:= ?ZERO_PAGE ->
    {dormant, stats(none)};
page(K, Class, Bytes) ->
    case chryso_abi_codec:decode_worker_status(Bytes) of
        {ok, #{header := H}} -> fields(K, Class, H);
        {error, torn} -> {torn, stats(torn)};
        {error, Reject} -> {invalid, stats(Reject)}
    end.

%% A page the checker passed still names its own window. Every enum was
%% checked, so the atom lookups only fail on a codec that disagrees with its
%% own checker, which reads as invalid rather than crashing the caller. Only
%% integers leave the header: its magic is a slice of the snapshot.
-spec fields(non_neg_integer(), non_neg_integer(), chryso_abi_codec:worker_status_header()) ->
    {chryso_slot_observe:worker(), stats()}.
fields(K, Class, #{slot := K, class := Class} = H) ->
    #{
        generation := G,
        phase := PhaseWire,
        fail_reason := ReasonWire,
        health := HealthWire,
        progress := Progress,
        round_echo := Round,
        heartbeat_ticks := Ticks,
        identity_crc32 := Crc
    } = H,
    maybe
        {ok, Phase} ?= chryso_abi_codec:worker_phase_to_atom(PhaseWire),
        {ok, Reason} ?= chryso_abi_codec:worker_fail_reason_to_atom(ReasonWire),
        {ok, Health} ?= chryso_abi_codec:worker_health_to_atom(HealthWire),
        Worker = #{
            generation => G,
            phase => Phase,
            reason => Reason,
            progress => Progress,
            round_echo => Round,
            heartbeat_ticks => Ticks,
            identity_crc => Crc
        },
        {Worker, counters(H, Health)}
    else
        error -> {invalid, stats(unknown_kind)}
    end;
fields(_K, _Class, _H) ->
    {invalid, stats(foreign)}.

-spec counters(chryso_abi_codec:worker_status_header(), chryso_abi_codec:worker_health()) ->
    stats().
counters(H, Health) ->
    #{
        reject => none,
        health => Health,
        accepted => maps:get(accepted_count, H),
        completed => maps:get(completed_count, H),
        failed => maps:get(failed_count, H),
        queue_depth => maps:get(queue_depth, H),
        request_ack => maps:get(request_ack, H),
        status_seq => maps:get(status_seq, H)
    }.

-spec stats(reject()) -> stats().
stats(Reject) ->
    #{
        reject => Reject,
        health => none,
        accepted => 0,
        completed => 0,
        failed => 0,
        queue_depth => 0,
        request_ack => 0,
        status_seq => 0
    }.

%% A tuple, so each slot's row is one element/2 rather than a list walk.
-spec root_rows(binary()) -> unknown | tuple().
root_rows(Bytes) ->
    case chryso_abi_codec:decode_root_status_page(Bytes) of
        {ok, #{children := Rows}} -> list_to_tuple(Rows);
        {error, _} -> unknown
    end.

-spec row(unknown | tuple(), non_neg_integer()) -> chryso_slot_observe:root_row().
row(Rows, Child) when is_tuple(Rows), Child < tuple_size(Rows) ->
    #{state := Wire, slot_generation := G} = element(Child + 1, Rows),
    case chryso_abi_codec:root_child_wire_state_to_atom(Wire) of
        {ok, State} -> #{state => State, slot_generation => G};
        error -> unknown
    end;
row(_Rows, _Child) ->
    unknown.
