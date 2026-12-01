-module(chryso_arena).
-moduledoc """
Probes for the arena measurement: `/dev/chrysomem`
(`src/pd/beam/compat/syscall/runtime_sys_mem.c`) and allocate-and-free churn.

The device record is read through the generated `orchestrator_abi.hrl`
offsets, never a hand-written layout and never the codec, which probes may not
call (see `chryso_test`).

`churn/4` runs a workload in chunks. Each chunk runs in a fresh worker process
with a per-process `max_heap_size`, so a runaway worker dies alone, and ends
when the worker exits. The probe then samples the arena record, `erlang:memory/0`
and the carrier sizes of the allocators the workload uses, and prints the chunk
as one framed run before the next chunk starts. So a crash keeps every
completed chunk, and `logger_std_h:filesync/1` between chunks keeps a C-side
console line out of any frame.

Workloads:
- `null`: no work, the probe's own footprint, which every other workload is
  measured against;
- `heap`: process heaps (`eheap_alloc`);
- `binary_mbc`: 64 KiB refc binaries, which live in `binary_alloc`'s
  multiblock carriers;
- `binary_sbc`: 1 MiB refc binaries, above the single-block carrier threshold,
  so each gets its own carrier from mseg (one mmap and munmap each);
- `ets`: a table created, filled and deleted (`ets_alloc`);
- `literal`: `chryso_arena_lit` reloaded with `code:load_binary/3` and removed
  with `code:soft_purge/1`. A purge hands the literal area to the
  literal-area collector and returns before it is freed (erts_code_purger),
  and `erlang:memory(code)` drops at purge time, not at release, so the chunk
  waits, bounded, for `literal_alloc`'s live block size to stop falling and
  records whether it did.

`Cycles div Every` chunks run, so a remainder of cycles is not run.

`churn_held/4` runs the same chunks while a holder process keeps eight 1 MiB
refc binaries alive with their CRC-32s, and adds `held=ok|bad|lost` to every
sample: the arena reuses freed pages, so a page handed out twice would show
as a changed held binary.

`exhaust/1` holds 1 MiB binaries until the arena refuses one. The VM then
exits, so it never returns: the evidence is the console breadcrumb and Root's
lines, not a frame.
""".

-include("orchestrator_abi.hrl").

-export([device/1, churn/4, churn_held/4, exhaust/1]).

-define(DEV, "/dev/chrysomem").
-define(SIZE, ?CHRYSO_ARENA_STATUS_SIZE).
%% A worker's heap cap in words: 128 MiB on this 64-bit target, well above any
%% workload here and well below the arena.
-define(MAX_HEAP, 16#1000000).
-define(CHUNK_TIMEOUT, 120000).
%% Bounded wait for the literal-area collector: attempts and gap in ms.
-define(SETTLE_TRIES, 50).
-define(SETTLE_MS, 20).
-define(HELD, 8).
-define(HELD_TIMEOUT, 30000).

-type workload() :: null | heap | binary_mbc | binary_sbc | ets | literal.
-type status() :: #{atom() => non_neg_integer()}.

-doc """
Check the device's local errors, then its record. Steps: a short read is
`emsgsize`, a second read is `eof`, opening for write is `eacces`, and a full
read yields a record with the arena magic and version.
""".
-spec device(atom()) -> ok.
device(Tag) ->
    Name = chryso_test:tag(Tag),
    {ok, Short} = file:open(?DEV, [read, raw, binary]),
    U1 = step(short_read, {error, emsgsize}, file:read(Short, ?SIZE - 1)),
    ok = file:close(Short),
    {ok, Once} = file:open(?DEV, [read, raw, binary]),
    First = file:read(Once, ?SIZE),
    U2 = step(record, ok, magic_ok(First)),
    U3 = step(second_read, eof, file:read(Once, ?SIZE)),
    ok = file:close(Once),
    U4 = step(open_write, {error, eacces}, file:open(?DEV, [write, raw])),
    Steps = [U1, U2, U3, U4],
    Unexpected = lists:sum([U || {U, _} <:- Steps]),
    chryso_test:emit_run("ARENA_DEV." ++ Name, [R || {_, R} <:- Steps], Unexpected).

-doc """
Run `Cycles` cycles of `Workload` in chunks of `Every`, one framed run per
chunk named `ARENA_CHURN.<TAG>.<chunk>`, holding one `sample` record.
""".
-spec churn(atom(), workload(), pos_integer(), pos_integer()) -> ok.
churn(Tag, Workload, Cycles, Every) when Every > 0, Cycles >= Every ->
    chunks(Tag, Workload, Cycles, Every, fun() -> [] end).

-doc """
As `churn/4`, with eight 1 MiB binaries held across every chunk and checked
against their CRC-32s after each one, recorded as `held`.
""".
-spec churn_held(atom(), workload(), pos_integer(), pos_integer()) -> ok.
churn_held(Tag, Workload, Cycles, Every) when Every > 0, Cycles >= Every ->
    {Holder, Ref} = spawn_monitor(fun holder/0),
    try
        chunks(Tag, Workload, Cycles, Every, fun() -> [{held, held(Holder, Ref)}] end)
    after
        exit(Holder, kill),
        true = erlang:demonitor(Ref, [flush])
    end.

-spec chunks(atom(), workload(), pos_integer(), pos_integer(), fun(() -> [{atom(), term()}])) ->
    ok.
chunks(Tag, Workload, Cycles, Every, Extra) ->
    Name = chryso_test:tag(Tag),
    Lit = literal_source(Workload),
    lists:foreach(
        fun(Chunk) -> chunk(Name, Workload, Every, Lit, Chunk, Extra) end,
        lists:seq(1, Cycles div Every)
    ).

%% The held binaries differ by their byte, so a page reused for another one
%% changes a CRC.
-spec holder() -> no_return().
holder() ->
    Held = [
        begin
            Bin = binary:copy(<<I>>, 1 bsl 20),
            {Bin, erlang:crc32(Bin)}
        end
     || I <- lists:seq(1, ?HELD)
    ],
    holder_loop(Held).

-spec holder_loop([{binary(), non_neg_integer()}]) -> no_return().
holder_loop(Held) ->
    receive
        {check, From, Tag} ->
            Intact = lists:all(fun({Bin, Crc}) -> erlang:crc32(Bin) =:= Crc end, Held),
            From ! {Tag, Intact},
            holder_loop(Held)
    end.

%% ok or bad from the holder, lost when it died or did not answer.
-spec held(pid(), reference()) -> ok | bad | lost.
held(Holder, Mon) ->
    Tag = make_ref(),
    Holder ! {check, self(), Tag},
    receive
        {Tag, true} -> ok;
        {Tag, false} -> bad;
        {'DOWN', Mon, process, Holder, _} -> lost
    after ?HELD_TIMEOUT -> lost
    end.

-doc """
Hold 1 MiB binaries until the arena refuses one, so ERTS exits on an
allocation failure. Never returns.
""".
-spec exhaust(atom()) -> no_return().
exhaust(Tag) ->
    chryso_test:emit("ARENA_EXHAUST|" ++ chryso_test:tag(Tag), start),
    flush_console(),
    hold([]).

-spec hold([binary()]) -> no_return().
hold(Held) ->
    hold([binary:copy(<<0>>, 1 bsl 20) | Held]).

%% One chunk: the worker runs to exit, then the sample is taken and printed.
-spec chunk(
    string(), workload(), pos_integer(), term(), pos_integer(), fun(() -> [{atom(), term()}])
) -> ok.
chunk(Name, Workload, Every, Lit, Chunk, Extra) ->
    Exit = run_worker(Workload, Every, Lit),
    Settled = settle(Workload),
    Fields =
        [{chunk, Chunk}, {cycles, Chunk * Every}, {workload, Workload}, {exit, exit_class(Exit)}] ++
            settled_field(Settled) ++ Extra() ++ status_fields() ++ memory_fields() ++
            carrier_fields(Workload),
    ok = chryso_test:emit_run(
        "ARENA_CHURN." ++ Name ++ "." ++ integer_to_list(Chunk),
        [{sample, Fields}],
        0
    ),
    flush_console().

%% Wait for the console handler to write everything queued, so the next
%% chunk's C-side lines cannot land inside this frame. A missing handler is
%% not a reason to abandon the measurement.
-spec flush_console() -> ok.
flush_console() ->
    _ = logger_std_h:filesync(default),
    ok.

-spec run_worker(workload(), pos_integer(), term()) -> term().
run_worker(Workload, Every, Lit) ->
    Limit = #{size => ?MAX_HEAP, kill => true, include_shared_binaries => true},
    {Pid, Ref} = spawn_opt(
        fun() -> work(Workload, Every, Lit) end,
        [monitor, {max_heap_size, Limit}]
    ),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> Reason
    after ?CHUNK_TIMEOUT ->
        exit(Pid, kill),
        %% The kill's 'DOWN' would otherwise stay in the caller's mailbox.
        true = erlang:demonitor(Ref, [flush]),
        timeout
    end.

-spec work(workload(), non_neg_integer(), term()) -> ok.
work(_Workload, 0, _Lit) ->
    ok;
work(Workload, N, Lit) ->
    ok = cycle(Workload, Lit),
    work(Workload, N - 1, Lit).

-spec cycle(workload(), term()) -> ok.
cycle(null, _) ->
    ok;
cycle(heap, _) ->
    %% A process builds a 64k-element list and exits, freeing its heap.
    {Pid, Ref} = spawn_monitor(fun() -> _ = lists:seq(1, 65536) end),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end;
cycle(binary_mbc, _) ->
    _ = [binary:copy(<<1>>, 65536) || _ <- lists:seq(1, 16)],
    ok;
cycle(binary_sbc, _) ->
    _ = [binary:copy(<<1>>, 1 bsl 20) || _ <- lists:seq(1, 4)],
    ok;
cycle(ets, _) ->
    T = ets:new(chryso_arena_churn, [set, private]),
    true = ets:insert(T, [{I, I} || I <- lists:seq(1, 1024)]),
    true = ets:delete(T),
    ok;
cycle(literal, {Mod, Path, Bin}) ->
    {module, Mod} = code:load_binary(Mod, Path, Bin),
    true = code:soft_purge(Mod),
    ok.

-spec literal_source(workload()) -> term().
literal_source(literal) ->
    Mod = chryso_arena_lit,
    case code:which(Mod) of
        Path when is_list(Path) ->
            {ok, Bin} = file:read_file(Path),
            {Mod, Path, Bin};
        Other ->
            %% Not loaded from a file: load_test_modules did not load it.
            error({literal_module_not_loaded, Mod, Other})
    end;
literal_source(_) ->
    none.

%% After a literal chunk, wait until literal_alloc's live blocks stop falling,
%% bounded.
-spec settle(workload()) -> {boolean(), non_neg_integer()} | none.
settle(literal) ->
    settle_loop(literal_blocks(), ?SETTLE_TRIES, 0);
settle(_) ->
    none.

-spec settle_loop(non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    {boolean(), non_neg_integer()}.
settle_loop(_Last, 0, Tries) ->
    {false, Tries};
settle_loop(Last, Left, Tries) ->
    receive
    after ?SETTLE_MS -> ok
    end,
    case literal_blocks() of
        Now when Now >= Last -> {true, Tries + 1};
        Now -> settle_loop(Now, Left - 1, Tries + 1)
    end.

-spec settled_field({boolean(), non_neg_integer()} | none) -> [{atom(), term()}].
settled_field(none) -> [];
settled_field({Settled, Tries}) -> [{lit_settled, Settled}, {lit_tries, Tries}].

-spec exit_class(term()) -> atom().
exit_class(normal) -> normal;
exit_class(killed) -> killed;
exit_class(timeout) -> timeout;
exit_class(_) -> crashed.

%% The arena record's fields, or one error field when the read fails.
-spec status_fields() -> [{atom(), term()}].
status_fields() ->
    case read_status() of
        {ok, S} -> maps:to_list(S);
        {error, Reason} -> [{status_error, Reason}]
    end.

-spec read_status() -> {ok, status()} | {error, term()}.
read_status() ->
    case file:open(?DEV, [read, raw, binary]) of
        {ok, F} ->
            Result = file:read(F, ?SIZE),
            ok = file:close(F),
            decode(Result);
        {error, _} = Error ->
            Error
    end.

-spec decode(term()) -> {ok, status()} | {error, term()}.
decode({ok, Bin}) when byte_size(Bin) =:= ?SIZE ->
    %% The generated magic is the record's eight bytes, as chryso_ctl matches
    %% the status page's.
    case binary:part(Bin, ?CHRYSO_ARENA_STATUS_MAGIC_OFFSET, 8) of
        ?CHRYSO_MAGIC_ARENA ->
            {ok, #{
                incarnation => field(Bin, ?CHRYSO_ARENA_STATUS_INCARNATION_OFFSET, 64),
                seq => field(Bin, ?CHRYSO_ARENA_STATUS_SEQ_OFFSET, 64),
                refused => field(Bin, ?CHRYSO_ARENA_STATUS_REFUSED_OFFSET, 64),
                fixed => field(Bin, ?CHRYSO_ARENA_STATUS_FIXED_OFFSET, 64),
                fixed_reloc => field(Bin, ?CHRYSO_ARENA_STATUS_FIXED_RELOCATED_OFFSET, 64),
                reloc_pages => field(Bin, ?CHRYSO_ARENA_STATUS_RELOCATED_PAGES_OFFSET, 64),
                mapped_bytes => field(Bin, ?CHRYSO_ARENA_STATUS_MAPPED_BYTES_OFFSET, 64),
                unmapped_bytes => field(Bin, ?CHRYSO_ARENA_STATUS_UNMAPPED_BYTES_OFFSET, 64),
                mapped_pages => field(Bin, ?CHRYSO_ARENA_STATUS_MAPPED_PAGES_OFFSET, 64),
                map_start => field(Bin, ?CHRYSO_ARENA_STATUS_MAP_START_OFFSET, 64),
                map_low => field(Bin, ?CHRYSO_ARENA_STATUS_MAP_LOW_OFFSET, 64),
                brk_high => field(Bin, ?CHRYSO_ARENA_STATUS_BRK_HIGH_OFFSET, 64),
                base => field(Bin, ?CHRYSO_ARENA_STATUS_ARENA_BASE_OFFSET, 64),
                size => field(Bin, ?CHRYSO_ARENA_STATUS_ARENA_SIZE_OFFSET, 64),
                map_top => field(Bin, ?CHRYSO_ARENA_STATUS_MAP_TOP_OFFSET, 64),
                live_pages => field(Bin, ?CHRYSO_ARENA_STATUS_LIVE_PAGES_OFFSET, 64),
                hole_pages => field(Bin, ?CHRYSO_ARENA_STATUS_HOLE_PAGES_OFFSET, 64),
                none_pages => field(Bin, ?CHRYSO_ARENA_STATUS_NONE_PAGES_OFFSET, 64),
                zeroed_pages => field(Bin, ?CHRYSO_ARENA_STATUS_ZEROED_PAGES_OFFSET, 64)
            }};
        _ ->
            {error, bad_magic}
    end;
decode({ok, _}) ->
    {error, bad_size};
decode(eof) ->
    {error, eof};
decode({error, _} = Error) ->
    Error.

-spec magic_ok(term()) -> ok | {error, term()}.
magic_ok(Result) ->
    case decode(Result) of
        {ok, _} -> ok;
        {error, _} = Error -> Error
    end.

-spec field(binary(), non_neg_integer(), pos_integer()) -> non_neg_integer().
field(Bin, Offset, Bits) ->
    <<_:Offset/binary, Value:Bits/little, _/binary>> = Bin,
    Value.

%% erlang:memory/0 raises notsup when an allocator is disabled.
-spec memory(atom()) -> non_neg_integer().
memory(Kind) ->
    %% `erlang:memory/1` raises `notsup` for a kind the emulator does not
    %% keep; that kind reads as 0, observed in its own process, not caught.
    case chryso_test:isolated(fun() -> erlang:memory(Kind) end) of
        {value, Bytes} -> Bytes;
        {exit, {notsup, _Stack}} -> 0
    end.

-spec memory_fields() -> [{atom(), non_neg_integer()}].
memory_fields() ->
    [
        {mem_total, memory(total)},
        {mem_binary, memory(binary)},
        {mem_ets, memory(ets)},
        {mem_code, memory(code)}
    ].

%% Carrier sizes of the allocator the workload exercises: total, from mseg and
%% from sys_alloc. The mseg keys exist only when ERTS has mseg, so an absent
%% key is recorded, never assumed zero.
-spec carrier_fields(workload()) -> [{atom(), term()}].
carrier_fields(Workload) ->
    Alloc = allocator(Workload),
    {Total, Mseg, Sys} = carriers(Alloc),
    [{alloc, Alloc}, {carriers, Total}, {mseg, Mseg}, {sys, Sys}].

-spec allocator(workload()) -> atom().
allocator(heap) -> eheap_alloc;
allocator(binary_mbc) -> binary_alloc;
allocator(binary_sbc) -> binary_alloc;
allocator(ets) -> ets_alloc;
allocator(literal) -> literal_alloc;
allocator(null) -> binary_alloc.

-spec carriers(atom()) -> {non_neg_integer(), non_neg_integer() | absent, non_neg_integer()}.
carriers(Alloc) ->
    case erlang:system_info({allocator, Alloc}) of
        Instances when is_list(Instances) ->
            lists:foldl(fun add_instance/2, {0, absent, 0}, Instances);
        _ ->
            {0, absent, 0}
    end.

-spec add_instance(term(), {non_neg_integer(), non_neg_integer() | absent, non_neg_integer()}) ->
    {non_neg_integer(), non_neg_integer() | absent, non_neg_integer()}.
add_instance({instance, _, Props}, Acc) when is_list(Props) ->
    lists:foldl(
        fun(Kind, A) -> add_carriers(proplists:get_value(Kind, Props, []), A) end,
        Acc,
        [mbcs, sbcs]
    );
add_instance(_, Acc) ->
    Acc.

-spec add_carriers(term(), {non_neg_integer(), non_neg_integer() | absent, non_neg_integer()}) ->
    {non_neg_integer(), non_neg_integer() | absent, non_neg_integer()}.
add_carriers(Info, {Total, Mseg, Sys}) when is_list(Info) ->
    Current =
        case lists:keyfind(carriers_size, 1, Info) of
            {carriers_size, Cur, _, _} when is_integer(Cur) -> Cur;
            _ -> 0
        end,
    Mseg1 =
        case lists:keyfind(mseg_alloc_carriers_size, 1, Info) of
            {_, M} when is_integer(M), Mseg =:= absent -> M;
            {_, M} when is_integer(M) -> Mseg + M;
            _ -> Mseg
        end,
    Sys1 =
        case lists:keyfind(sys_alloc_carriers_size, 1, Info) of
            {_, S} when is_integer(S) -> Sys + S;
            _ -> Sys
        end,
    {Total + Current, Mseg1, Sys1};
add_carriers(_, Acc) ->
    Acc.

%% literal_alloc's live block bytes over every instance and carrier kind.
%% Current OTP nests block sizes per allocation type under `blocks`, and older
%% ones report `blocks_size` directly, so both shapes are read.
-spec literal_blocks() -> non_neg_integer().
literal_blocks() ->
    case erlang:system_info({allocator, literal_alloc}) of
        Instances when is_list(Instances) ->
            lists:sum([blocks_of(I) || I <- Instances]);
        _ ->
            0
    end.

-spec blocks_of(term()) -> non_neg_integer().
blocks_of({instance, _, Props}) when is_list(Props) ->
    lists:sum([blocks_in(proplists:get_value(K, Props, [])) || K <- [mbcs, sbcs]]);
blocks_of(_) ->
    0.

-spec blocks_in(term()) -> non_neg_integer().
blocks_in(Info) when is_list(Info) ->
    case lists:keyfind(blocks, 1, Info) of
        {blocks, PerType} when is_list(PerType) ->
            lists:sum([type_size(T) || T <- PerType]);
        _ ->
            case lists:keyfind(blocks_size, 1, Info) of
                {blocks_size, Cur, _, _} when is_integer(Cur) -> Cur;
                _ -> 0
            end
    end;
blocks_in(_) ->
    0.

-spec type_size(term()) -> non_neg_integer().
type_size({_Type, Props}) when is_list(Props) ->
    case lists:keyfind(size, 1, Props) of
        {size, Cur, _, _} when is_integer(Cur) -> Cur;
        _ -> 0
    end;
type_size(_) ->
    0.

-spec step(atom(), term(), term()) -> {0 | 1, chryso_frame:record()}.
step(Name, Expected, Got) ->
    {Verdict, Unexpected} =
        case Got of
            Expected -> {ok, 0};
            _ -> {unexpected, 1}
        end,
    {Unexpected, {step, [{name, Name}, {got, Got}, {verdict, Verdict}]}}.
