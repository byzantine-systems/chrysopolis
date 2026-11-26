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
""".
-behaviour(chryso_pool_device).
-behaviour(gen_server).

-include("orchestrator_abi.hrl").

-export([read_pool/0, read_root/0, open_cmd/0, call/2, close/1]).
-export([start/1, stop/0, want/3, mode/2, corrupt_identity/1, near_exhaustion/1]).
-export([drop_next/0, busy_next/0, held/0, bumps/0, round/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(NAME, ?MODULE).
-define(PAGE, 4096).
-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(MODES, [idle, spin, stall, dead, garbage, torn]).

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
        worker => none
    }.

handle_call(read_pool, _From, #{slots := Slots} = S) ->
    Pages = [page(K, maps:get(K, Slots), S) || K <- lists:sort(maps:keys(Slots))],
    {reply, {ok, iolist_to_binary(Pages)}, S};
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
    {ok, #{slot := K, generation := G}} = chryso_abi_codec:decode_pool_command(Bin),
    Now = now(S),
    {Result, Round, Ticks, S1} = decide(K, G, Now, S),
    Reply = reply_bytes(Result, K, G, Round, Ticks),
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
page(K, #{class := C, worker := W}, _S) ->
    status_bytes(K, C, W).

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

reply_bytes(Result, K, G, Round, Ticks) ->
    Zero = chryso_abi_codec:pool_reply_from_binary(<<0:(64 * 8)>>),
    chryso_abi_codec:pool_reply_to_binary(Zero#{
        magic := ?CHRYSO_MAGIC_POOL_REPLY,
        version := ?CHRYSO_ABI_VERSION,
        result := chryso_abi_codec:pool_result_value(Result),
        slot := K,
        generation := G,
        round := Round,
        ticks := Ticks
    }).

now(#{origin := Origin}) ->
    erlang:monotonic_time(microsecond) - Origin.
