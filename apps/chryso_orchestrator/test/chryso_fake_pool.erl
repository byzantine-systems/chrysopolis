-module(chryso_fake_pool).
-moduledoc """
Test device: a pool of workers behind the `chryso_pool_device` callbacks,
read as real `/dev/chrysopool` and `/dev/chrysostat` bytes through the
codec, so `chryso_pool_page` and `chryso_pool_port` run unchanged against it.

Identities and workers are kept as terms and rendered to pages on every
read. Ticks are microseconds since the fake started, on one clock for Root's
counter and the workers' heartbeat stamps, so a stamp is never later than the
counter of a read that follows it, as on one core.

The bump restates `runtime_pool_round_decide` (`runtime_pool_device.c`), in
its order: `bad_slot`, `dormant`, `invalid_identity`, `stale`, `exhausted`,
then `ok` with the round raised by one and the slot notified. The notified
worker restates `worker_live_on_wake` (`liveness.c`): only a ready worker
answers, a stall never answers, and an answer moves the echo to the round
when the round is newer.

| Mode | On a notify | Page | Root row |
|---|---|---|---|
| `idle` | answers | written | live |
| `spin` | answers, progress moves | written | live |
| `stall` | quiet | written, frozen | live |
| `dead` | quiet | frozen | stopped |
| `garbage` | quiet | seeded random bytes | live |
| `torn` | quiet | the last page under an odd sequence | live |

Each publication raises the page's `status_seq` by two, so a written page is
even and nonzero. Root's `seq` moves by two whenever a row changes, as Root
publishes every change. Root's page carries a row only for a slot Root has seen,
since the checker requires an `unset` row to be all zero. Controls set a slot's want (its identity, written while the
row is stopped as Root requires, then the row goes live and the worker comes
up ready at that generation, as the pool fixture does), its mode, a corrupt
identity, a round word near exhaustion, a dropped reply after the decision
was applied, and an `ebusy` open. The command channel has one opener, as the
real device does, and closes when its opener dies.

The request ops restate `runtime_pool_device.c` in its order too. Commit
needs Root's row `stopped` (`stop_row/1`; a fresh slot's row is `unset`, as
the real decision refuses) and a generation above both the identity's and
the row's, and restarts the request journal; `start/1` then brings the
worker up at that generation, as START_SLOT would. Publish, ack and hint
need the identity live at the command's generation. Each slot keeps both
journals as `chryso_journal` values (the BEAM's requests, capacity 15 with
2 kept for control; the worker's completions, credited against the BEAM's
ack), and replies carry `value` as the C answers do.

The worker serves on a wake: a publish, an ack or a hint. It takes requests
while it has completion credit and answers each WORK entry with an echo
completion. The wake mode decides what a wake does:

| Wake mode | A publish's wake | An ack's or hint's wake |
|---|---|---|
| `normal` | served | served |
| `quiet` | lost | served |
| `coalesce` | deferred to the next wake of any kind | served, with any deferred one |

`coalesce` is seL4's coalescing: notifications that arrive before the
worker runs merge into one, and the last is never lost. `quiet` is a lost
notification, which only a later wake (a tick's hint) recovers.

`wakes/1` counts the wakes a slot received, so a test can see the hints.
""".
-behaviour(chryso_pool_device).
-behaviour(gen_server).

-include("orchestrator_abi.hrl").

-export([read_pool/0, read_root/0, open_cmd/0, call/2, close/1]).
-export([start/1, stop/0, want/3, mode/2, corrupt_identity/1, near_exhaustion/1]).
-export([drop_next/0, busy_next/0, held/0, bumps/0, round/1]).
-export([stop_row/1, start/2, wake_mode/2, wakes/1, queued/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(NAME, ?MODULE).
-define(PAGE, 4096).
-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(MODES, [idle, spin, stall, dead, garbage, torn]).
-define(WAKE_MODES, [normal, quiet, coalesce]).
-define(CAPACITY, 15).
-define(RESERVE, 2).

%% --- controls ---------------------------------------------------------------------

%% Layout as `chryso_pool_page:layout()`.
start(Layout) ->
    gen_server:start({local, ?NAME}, ?MODULE, Layout, []).

stop() ->
    case whereis(?NAME) of
        undefined -> ok;
        _ -> gen_server:stop(?NAME)
    end.

want(K, G, Crc) -> gen_server:call(?NAME, {want, K, G, Crc}).
mode(K, Mode) -> gen_server:call(?NAME, {mode, K, Mode}).
corrupt_identity(K) -> gen_server:call(?NAME, {corrupt, K}).
%% The round word one bump short of exhaustion.
near_exhaustion(K) -> gen_server:call(?NAME, {near, K}).
drop_next() -> gen_server:call(?NAME, drop_next).
busy_next() -> gen_server:call(?NAME, busy_next).
held() -> gen_server:call(?NAME, held).
%% Every bump the device applied, per slot (ok results only).
bumps() -> gen_server:call(?NAME, bumps).
round(K) -> gen_server:call(?NAME, {round, K}).
%% Root's row for slot K stopped at its generation, as Root holds a slot.
stop_row(K) -> gen_server:call(?NAME, {stop_row, K}).
%% START_SLOT at generation G: the row goes live and the worker comes up
%% ready at G with an empty completion journal.
start(K, G) -> gen_server:call(?NAME, {start, K, G}).
wake_mode(K, Mode) -> gen_server:call(?NAME, {wake_mode, K, Mode}).
wakes(K) -> gen_server:call(?NAME, {wakes, K}).
%% The jobs slot K's worker shows queued on its status page, as a real worker
%% does when a wake's bounded batches left work. This fake worker serves to
%% the end on every wake, so only this control makes the count nonzero.
queued(K, N) -> gen_server:call(?NAME, {queued, K, N}).

%% --- chryso_pool_device -------------------------------------------------------------

read_pool() -> gen_server:call(?NAME, read_pool).
read_root() -> gen_server:call(?NAME, read_root).
open_cmd() -> gen_server:call(?NAME, open).
call(_Handle, Command) -> gen_server:call(?NAME, {command, Command}).
close(Handle) -> gen_server:call(?NAME, {close, Handle}).

%% --- gen_server -------------------------------------------------------------------

init(#{classes := Classes, child_base := Base}) ->
    Slots = maps:from_list([{K, slot(C)} || {K, C} <- lists:enumerate(0, Classes)]),
    {ok, #{
        origin => erlang:monotonic_time(microsecond) - 1,
        base => Base,
        slots => Slots,
        seq => 2,
        drop => false,
        busy => false,
        held => none,
        bumps => #{}
    }}.

slot(Class) ->
    #{
        class => Class,
        identity => none,
        mode => idle,
        row => {unset, 0},
        worker => none,
        requests => none,
        completions => none,
        bodies => #{},
        ack => 0,
        request_ack => 0,
        wake_mode => normal,
        pending => false,
        wakes => 0,
        queued => 0,
        draining => false
    }.

handle_call(read_pool, _From, #{slots := Slots} = S) ->
    Keys = lists:sort(maps:keys(Slots)),
    Pages = [page(K, maps:get(K, Slots), S) || K <- Keys],
    Windows = [window_bytes(K, maps:get(K, Slots)) || K <- Keys],
    Identities = [identity_bytes(K, maps:get(K, Slots)) || K <- Keys],
    {reply, {ok, iolist_to_binary([Pages, Windows, Identities])}, S};
handle_call({stop_row, K}, _From, #{slots := Slots} = S) ->
    #{K := #{row := {_, G}} = Slot} = Slots,
    {reply, ok, root_changed(S#{slots := Slots#{K := Slot#{row := {stopped, G}}}})};
handle_call({start, K, G}, _From, #{slots := Slots} = S) ->
    #{K := #{identity := #{generation := G, crc := Crc}} = Slot} = Slots,
    Worker = #{
        generation => G,
        phase => ready,
        echo => 0,
        ticks => 0,
        progress => 0,
        seq => 0,
        crc => Crc
    },
    Slot1 = Slot#{
        row := {live, G},
        worker := Worker,
        completions := chryso_journal:new(G, ?CAPACITY, 0),
        ack := 0,
        request_ack := 0,
        draining := false
    },
    {reply, ok, root_changed(publish(K, S#{slots := Slots#{K := Slot1}}))};
handle_call({wake_mode, K, Mode}, _From, #{slots := Slots} = S) ->
    true = lists:member(Mode, ?WAKE_MODES),
    #{K := Slot} = Slots,
    {reply, ok, S#{slots := Slots#{K := Slot#{wake_mode := Mode, pending := false}}}};
handle_call({queued, K, N}, _From, #{slots := Slots} = S) when is_integer(N), N >= 0 ->
    #{K := Slot} = Slots,
    {reply, ok, S#{slots := Slots#{K := Slot#{queued := N}}}};
handle_call({wakes, K}, _From, #{slots := Slots} = S) ->
    {reply, maps:get(wakes, maps:get(K, Slots)), S};
handle_call(read_root, _From, S) ->
    {reply, {ok, root_bytes(S)}, S};
handle_call({want, K, G, Crc}, _From, #{slots := Slots} = S) ->
    #{K := Slot} = Slots,
    Worker = #{
        generation => G,
        phase => ready,
        echo => 0,
        ticks => 0,
        progress => 0,
        %% The want's own publication makes it 2.
        seq => 0,
        crc => Crc
    },
    Slot1 = Slot#{
        identity => #{generation => G, crc => Crc, round => 0, valid => true},
        row => {live, G},
        worker => Worker
    },
    {reply, ok, root_changed(publish(K, S#{slots := Slots#{K := Slot1}}))};
handle_call({mode, K, Mode}, _From, #{slots := Slots} = S) ->
    true = lists:member(Mode, ?MODES),
    #{K := Slot} = Slots,
    Row =
        case {Mode, maps:get(row, Slot)} of
            {dead, {_, G}} -> {stopped, G};
            {_, {stopped, G}} when Mode =/= dead -> {live, G};
            {_, R} -> R
        end,
    S1 = S#{slots := Slots#{K := Slot#{mode := Mode, row := Row}}},
    case Row =:= maps:get(row, Slot) of
        true -> {reply, ok, S1};
        false -> {reply, ok, root_changed(S1)}
    end;
handle_call({corrupt, K}, _From, S) ->
    {reply, ok, identity_set(K, valid, false, S)};
handle_call({near, K}, _From, S) ->
    {reply, ok, identity_set(K, round, ?U64 - 1, S)};
handle_call({round, K}, _From, #{slots := Slots} = S) ->
    Round =
        case maps:get(K, Slots) of
            #{identity := #{round := R}} -> R;
            #{} -> 0
        end,
    {reply, Round, S};
handle_call({command, Bin}, _From, #{drop := Drop} = S) ->
    {ok, #{op := Op, slot := K, generation := G, body := Body}} =
        chryso_abi_codec:decode_pool_command(Bin),
    Now = now(S),
    {Result, Round, Ticks, Value, S1} = command(Op, K, G, Body, Now, S),
    Reply = reply_bytes(Result, K, G, Round, Ticks, Value),
    case Drop of
        true -> {reply, {error, eio}, S1#{drop := false}};
        false -> {reply, {ok, Reply}, S1}
    end;
handle_call(open, _From, #{busy := true} = S) ->
    {reply, {error, ebusy}, S#{busy := false}};
handle_call(open, {Opener, _}, #{held := none} = S) ->
    H = monitor(process, Opener),
    {reply, {ok, H}, S#{held := H}};
handle_call(open, _From, S) ->
    {reply, {error, ebusy}, S};
handle_call({close, H}, _From, #{held := H} = S) ->
    demonitor(H, [flush]),
    {reply, ok, S#{held := none}};
handle_call({close, _Stale}, _From, S) ->
    {reply, ok, S};
handle_call(drop_next, _From, S) ->
    {reply, ok, S#{drop := true}};
handle_call(busy_next, _From, S) ->
    {reply, ok, S#{busy := true}};
handle_call(held, _From, #{held := H} = S) ->
    {reply, H =/= none, S};
handle_call(bumps, _From, #{bumps := B} = S) ->
    {reply, B, S}.

handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info({'DOWN', H, process, _, _}, #{held := H} = S) ->
    {noreply, S#{held := none}};
handle_info(_Msg, S) ->
    {noreply, S}.

%% --- the request ops, as runtime_pool_device.c decides them ---------------------

command(?CHRYSO_POOL_OP_BUMP_ROUND, K, G, _Body, Now, S) ->
    {Result, Round, Ticks, S1} = decide(K, G, Now, S),
    {Result, Round, Ticks, 0, S1};
command(_Op, K, _G, _Body, _Now, #{slots := Slots} = S) when not is_map_key(K, Slots) ->
    {bad_slot, 0, 0, 0, S};
command(?CHRYSO_POOL_OP_COMMIT_IDENTITY, K, G, Body, _Now, #{slots := Slots} = S) ->
    #{K := #{identity := Identity, row := {RowState, RowGen}} = Slot} = Slots,
    PageGen =
        case Identity of
            #{generation := IG} -> IG;
            none -> 0
        end,
    #{workload_ref := Ref} = chryso_abi_codec:pool_commit_body_from_binary(Body),
    if
        RowState =/= stopped ->
            {not_stopped, 0, 0, 0, S};
        G =< PageGen; G =< RowGen ->
            {stale, 0, 0, 0, S};
        true ->
            Slot1 = Slot#{
                %% Sealed as beam_server seals it, so a lifecycle's readiness
                %% join sees the CRC it committed.
                identity := #{
                    generation => G,
                    crc => chryso_pool_identity:crc(K, maps:get(class, Slot), G, Ref),
                    round => 0,
                    valid => true,
                    workload => Ref
                },
                requests := chryso_journal:new(G, ?CAPACITY, ?RESERVE),
                bodies := #{},
                request_ack := 0
            },
            {ok, 0, 0, 0, S#{slots := Slots#{K := Slot1}}}
    end;
command(Op, K, G, Body, _Now, #{slots := Slots} = S) ->
    #{K := Slot} = Slots,
    case live(Slot, G) of
        ok -> request_op(Op, K, G, Body, Slot, S);
        Why -> {Why, 0, 0, 0, S}
    end.

live(#{identity := none}, _G) -> dormant;
live(#{identity := #{valid := false}}, _G) -> invalid_identity;
live(#{identity := #{generation := IG}}, G) when IG =/= G -> stale;
live(_Slot, _G) -> ok.

request_op(?CHRYSO_POOL_OP_PUBLISH_REQUEST, K, G, Body, Slot, #{slots := Slots} = S) ->
    #{requests := Requests, request_ack := RAck, bodies := Bodies} = Slot,
    E = chryso_abi_codec:journal_entry_from_binary(Body),
    #{request_id := Id, kind := KindWire, payload := P, payload_length := Len} = E,
    {ok, Kind} = chryso_abi_codec:request_kind_to_atom(KindWire),
    Item = #{id => Id, control => Kind =/= work, kind => Kind, payload => binary:part(P, 0, Len)},
    case Requests =/= none andalso chryso_journal:generation(Requests) =:= G of
        false ->
            {corrupt, 0, 0, RAck, S};
        true ->
            case chryso_journal:publish(Item, RAck, Kind =/= work, Requests) of
                {ok, Requests1} ->
                    Slot1 = Slot#{
                        requests := Requests1,
                        bodies := Bodies#{Id => maps:get(workload_id, E)}
                    },
                    S1 = S#{slots := Slots#{K := Slot1}},
                    Head = chryso_journal:head(Requests1),
                    {ok, 0, 0, Head, wake(K, publish, S1)};
                {full, _} ->
                    {full, 0, 0, RAck, S};
                {invalid, _} ->
                    {invalid_entry, 0, 0, RAck, S};
                {Why, _} ->
                    {Why, 0, 0, RAck, S}
            end
    end;
request_op(?CHRYSO_POOL_OP_ACK_COMPLETION, K, _G, Body, Slot, #{slots := Slots} = S) ->
    #{ack := Ack} = chryso_abi_codec:pool_ack_body_from_binary(Body),
    #{ack := Stored, completions := Completions} = Slot,
    Head =
        case Completions of
            none -> 0;
            _ -> chryso_journal:head(Completions)
        end,
    case Ack =< Stored orelse Ack > Head of
        true ->
            {corrupt, 0, 0, 0, S};
        false ->
            S1 = S#{slots := Slots#{K := Slot#{ack := Ack}}},
            {ok, 0, 0, Ack, wake(K, ack, S1)}
    end;
request_op(?CHRYSO_POOL_OP_HINT, K, _G, _Body, Slot, S) ->
    #{requests := Requests, request_ack := RAck, queued := Queued} = Slot,
    Head =
        case Requests of
            none -> 0;
            _ -> chryso_journal:head(Requests)
        end,
    case Head =< RAck andalso Queued =:= 0 of
        true -> {idle, 0, 0, Head, S};
        false -> {ok, 0, 0, Head, wake(K, hint, S)}
    end.

%% A wake as the slot's wake mode treats it, counted either way.
wake(K, Source, #{slots := Slots} = S) ->
    #{K := #{wakes := N, wake_mode := Mode, pending := Pending} = Slot} = Slots,
    Counted = S#{slots := Slots#{K := Slot#{wakes := N + 1}}},
    _ = Pending,
    case {Mode, Source} of
        {quiet, publish} -> Counted;
        {coalesce, publish} -> set_pending(K, true, Counted);
        _ -> serve(K, set_pending(K, false, Counted))
    end.

set_pending(K, P, #{slots := Slots} = S) ->
    #{K := Slot} = Slots,
    S#{slots := Slots#{K := Slot#{pending := P}}}.

%% The worker takes requests while it has completion credit, answering each
%% WORK entry with an echo completion; a control entry is taken unanswered.
serve(K, #{slots := Slots} = S) ->
    case Slots of
        #{K := #{worker := #{phase := ready, generation := G}, mode := M} = Slot} when
            M =:= idle; M =:= spin
        ->
            #{requests := Requests, completions := Completions, request_ack := RAck, ack := Ack} =
                Slot,
            case
                Requests =/= none andalso Completions =/= none andalso
                    chryso_journal:head(Completions) - Ack < ?CAPACITY andalso
                    chryso_journal:take(G, RAck, Requests)
            of
                {ok, Seq, #{kind := drain, id := Id}} when not map_get(draining, Slot) ->
                    %% exec.c: a DRAIN starts draining, and its drained
                    %% completion follows every job accepted before it,
                    %% which this worker has answered already.
                    Drained = #{id => Id, control => false, payload => <<>>, ckind => drained},
                    {ok, Completions1} = chryso_journal:publish(Drained, Ack, true, Completions),
                    Slot1 = Slot#{
                        completions := Completions1, request_ack := Seq, draining := true
                    },
                    serve(K, publish(K, S#{slots := Slots#{K := Slot1}}));
                {ok, Seq, #{control := false, id := Id}} when map_get(draining, Slot) ->
                    %% Work after the DRAIN is answered draining, never run.
                    Refused = #{id => Id, control => false, payload => <<>>, status => draining},
                    {ok, Completions1} = chryso_journal:publish(Refused, Ack, true, Completions),
                    Slot1 = Slot#{completions := Completions1, request_ack := Seq},
                    serve(K, publish(K, S#{slots := Slots#{K := Slot1}}));
                {ok, Seq, #{control := false} = Item} ->
                    {ok, Completions1} = chryso_journal:publish(Item, Ack, true, Completions),
                    Slot1 = Slot#{completions := Completions1, request_ack := Seq},
                    serve(K, publish(K, S#{slots := Slots#{K := Slot1}}));
                {ok, Seq, #{control := true}} ->
                    serve(K, publish(K, S#{slots := Slots#{K := Slot#{request_ack := Seq}}}));
                _ ->
                    S
            end;
        #{} ->
            S
    end.

%% --- the bump decision and the worker's answer -----------------------------------

%% runtime_pool_round_decide, in its order.
decide(K, _G, _Now, #{slots := Slots} = S) when not is_map_key(K, Slots) ->
    {bad_slot, 0, 0, S};
decide(K, G, Now, #{slots := Slots} = S) ->
    #{K := Slot} = Slots,
    case maps:get(identity, Slot) of
        none ->
            {dormant, 0, 0, S};
        #{valid := false, round := R} ->
            {invalid_identity, R, 0, S};
        #{generation := IG, round := R} when IG =/= G ->
            {stale, R, 0, S};
        #{round := ?U64} ->
            {exhausted, ?U64, 0, S};
        #{round := R} = Identity ->
            Round = R + 1,
            Slot1 = Slot#{identity := Identity#{round := Round}},
            S1 = S#{
                slots := Slots#{K := Slot1},
                bumps := maps:update_with(K, fun(N) -> N + 1 end, 1, maps:get(bumps, S))
            },
            {ok, Round, Now, notify(K, Round, Now, S1)}
    end.

%% worker_live_on_wake: only a ready worker in an answering mode answers, and
%% only a newer round moves its echo. A spinning worker's progress moves on
%% every wake.
notify(K, Round, Now, #{slots := Slots} = S) ->
    #{K := #{mode := Mode, worker := Worker} = Slot} = Slots,
    case {Mode, Worker} of
        {_, none} ->
            S;
        {M, #{phase := ready, echo := Echo} = W} when M =:= idle; M =:= spin ->
            W1 =
                case Round > Echo of
                    true -> W#{echo := Round, ticks := max(Now, maps:get(ticks, W))};
                    false -> W
                end,
            W2 =
                case M of
                    spin -> W1#{progress := maps:get(progress, W1) + 1};
                    idle -> W1
                end,
            publish(K, S#{slots := Slots#{K := Slot#{worker := W2}}});
        _ ->
            S
    end.

%% One publication: the page's sequence moves by two.
publish(K, #{slots := Slots} = S) ->
    case Slots of
        #{K := #{worker := #{seq := Seq} = W} = Slot} ->
            S#{slots := Slots#{K := Slot#{worker := W#{seq := Seq + 2}}}};
        #{} ->
            S
    end.

%% Root publishes a new even sequence whenever a row changes, so a reader's
%% newest-wins register never sees two different rows under one stamp.
root_changed(#{seq := Seq} = S) ->
    S#{seq := Seq + 2}.

%% The slot's identity header as beam_server copies it into a snapshot: all
%% zero before any want or commit, otherwise its fields and seal.
identity_bytes(_K, #{identity := none}) ->
    <<0:(64 * 8)>>;
identity_bytes(K, #{class := Class, identity := #{generation := G, crc := Crc} = Id}) ->
    chryso_abi_codec:worker_identity_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_WORKER_IDENTITY,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => K,
        class => Class,
        generation => G,
        workload_ref => maps:get(workload, Id, 0),
        crc32 => Crc,
        desired => 0,
        completion_ack => 0,
        round => maps:get(round, Id, 0)
    }).

identity_set(K, Field, Value, #{slots := Slots} = S) ->
    #{K := #{identity := Identity} = Slot} = Slots,
    true = is_map(Identity),
    S#{slots := Slots#{K := Slot#{identity := Identity#{Field := Value}}}}.

%% --- bytes ------------------------------------------------------------------------

page(_K, #{worker := none}, _S) ->
    <<0:(?PAGE * 8)>>;
page(K, #{mode := garbage, worker := #{seq := Seq}}, _S) ->
    {Bytes, _} = rand:bytes_s(?PAGE, rand:seed_s(exsss, {K + 1, Seq, 7})),
    Bytes;
page(K, #{mode := torn, class := C, worker := W}, _S) ->
    status_bytes(K, C, W#{seq := maps:get(seq, W) bor 1});
page(K, #{class := C, worker := W, request_ack := RAck}, _S) ->
    status_bytes(K, C, W#{request_ack => RAck}).

%% The completion window beam_server would copy: the header, and only the
%% entries past the BEAM's ack up to the head.
window_bytes(_K, #{completions := none}) ->
    <<0:(?PAGE * 8)>>;
window_bytes(K, #{completions := J, ack := Ack, bodies := Bodies}) ->
    G = chryso_journal:generation(J),
    Head = chryso_journal:head(J),
    Header = chryso_abi_codec:journal_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_COMPLETION,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => K,
        generation => G,
        published_seq => Head,
        capacity => ?CAPACITY,
        entry_size => 256
    }),
    Copied = maps:from_list([
        {(Seq - 1) rem ?CAPACITY, completion_entry(G, Seq, Item, Bodies)}
     || Seq <- lists:seq(Ack + 1, Head),
        {ok, _, Item} <- [chryso_journal:take(G, Seq - 1, J)]
    ]),
    iolist_to_binary([
        Header | [maps:get(I, Copied, <<0:2048>>) || I <- lists:seq(0, ?CAPACITY - 1)]
    ]).

completion_entry(G, Seq, #{id := Id, payload := P} = Item, Bodies) ->
    Kind =
        case maps:get(ckind, Item, work) of
            work -> ?CHRYSO_COMPLETION_KIND_WORK;
            drained -> ?CHRYSO_COMPLETION_KIND_DRAINED
        end,
    Status =
        case maps:get(status, Item, ok) of
            ok -> ?CHRYSO_COMPLETION_STATUS_OK;
            draining -> ?CHRYSO_COMPLETION_STATUS_DRAINING
        end,
    chryso_abi_codec:journal_entry_to_binary(#{
        generation => G,
        sequence => Seq,
        request_id => Id,
        workload_id => maps:get(Id, Bodies, 0),
        deadline_ticks => 0,
        kind => Kind,
        status => Status,
        payload_length => byte_size(P),
        flags => 0,
        payload => <<P/binary, 0:((192 - byte_size(P)) * 8)>>
    }).

status_bytes(K, Class, W) ->
    #{
        generation := G,
        phase := Phase,
        echo := Echo,
        ticks := Ticks,
        progress := Progress,
        seq := Seq,
        crc := Crc
    } = W,
    Zero = chryso_abi_codec:worker_status_from_binary(<<0:(?CHRYSO_WORKER_STATUS_SIZE * 8)>>),
    #{header := H} = Zero,
    chryso_abi_codec:worker_status_to_binary(Zero#{
        header := H#{
            magic := ?CHRYSO_MAGIC_WORKER_STATUS,
            abi_version := ?CHRYSO_ABI_VERSION,
            slot := K,
            class := Class,
            generation := G,
            phase := chryso_abi_codec:worker_phase_value(Phase),
            health := chryso_abi_codec:worker_health_value(healthy),
            heartbeat_ticks := Ticks,
            status_seq := Seq,
            request_ack := maps:get(request_ack, W, 0),
            round_echo := Echo,
            progress := Progress,
            identity_crc32 := Crc
        }
    }).

root_bytes(#{base := Base, slots := Slots, seq := Seq} = S) ->
    Children = maps:from_list([
        {Base + K, #{
            state => State,
            lifetime => 0,
            budget => 0,
            last_restart => 0,
            slot_generation => G
        }}
     || K := #{row := {State, G}} <- Slots, State =/= unset
    ]),
    chryso_status_bytes:encode(#{
        root_generation => 1,
        beam_incarnation => 1,
        seq => Seq,
        now => now(S),
        cntfrq => 1000000,
        children => Children
    }).

reply_bytes(Result, K, G, Round, Ticks, Value) ->
    Zero = chryso_abi_codec:pool_reply_from_binary(<<0:(64 * 8)>>),
    chryso_abi_codec:pool_reply_to_binary(Zero#{
        magic := ?CHRYSO_MAGIC_POOL_REPLY,
        version := ?CHRYSO_ABI_VERSION,
        result := chryso_abi_codec:pool_result_value(Result),
        slot := K,
        generation := G,
        round := Round,
        ticks := Ticks,
        value := Value
    }).

now(#{origin := Origin}) ->
    erlang:monotonic_time(microsecond) - Origin.
