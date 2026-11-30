//! Typed wire layouts for the planned Root control plane and fixed worker pool.
//!
//! These records describe bytes shared by different protection domains. Explicit
//! reserved members make every offset visible; no field may depend on an ABI's
//! implicit structure padding. The system ABI separately owns where the pages
//! are mapped and which child or channel owns them. No runtime code consumes
//! these definitions until the generated C and Erlang contracts are checked.

const std = @import("std");

pub const abi_version: u32 = 1;
pub const child_count: usize = 62;
pub const event_count: usize = 128;
pub const root_event_no_child: u8 = 255;
pub const fault_mr0_valid: u16 = 1;
pub const fault_mr1_valid: u16 = 2;
pub const down_interval_open: u16 = 4;
pub const journal_capacity: usize = 15;
pub const journal_payload_size: usize = 192;

fn wireMagic(comptime ascii: []const u8) u64 {
    if (ascii.len != 8) @compileError("wire magic must have exactly eight bytes");
    var value: u64 = 0;
    for (ascii, 0..) |byte, offset| {
        value |= @as(u64, byte) << @as(u6, @intCast(offset * 8));
    }
    return value;
}

pub const magic = struct {
    pub const status = wireMagic("CHRYSTA1");
    pub const spec = wireMagic("CHRYSPE1");
    pub const command = wireMagic("CHRYCMD1");
    pub const reply = wireMagic("CHRYREP1");
    pub const worker_identity = wireMagic("CHRYWID1");
    pub const worker_status = wireMagic("CHRYWST1");
    pub const request = wireMagic("CHRYREQ1");
    pub const completion = wireMagic("CHRYCMP1");
    pub const arena = wireMagic("CHRYMEM1");
    pub const erts_args = wireMagic("ERTSARG1");
    pub const pool_command = wireMagic("CHRYPOC1");
    pub const pool_reply = wireMagic("CHRYPOR1");
};

pub const RootChildWireState = enum(u8) {
    unset = 0,
    live = 1,
    stopped = 2,
    gone = 3,
    quarantined = 4,
};

pub const RootDesired = enum(u8) {
    unset = 0,
    running = 1,
    stopped = 2,
};

pub const RootEventKind = enum(u8) {
    unset = 0,
    boot = 1,
    fault = 2,
    restart = 3,
    stop = 4,
    giveup = 5,
    quarantine = 6,
    reclaim = 7,
    control = 8,
    spec_reject = 9,
};

/// `RootEvent.detail` of a `giveup` event.
pub const RootGiveupReason = enum(u32) {
    unset = 0,
    budget_exhausted = 1,
    window_exhausted = 2,
    lifetime_exhausted = 3,
    no_entry = 4,
};

/// `RootEvent.detail` of a `control` event: the request Root served.
pub const RootControlKind = enum(u32) {
    unset = 0,
    fault_inject = 1,
    // An accepted ROOT_PP_RESTART_CHILD; the outcome follows as its own event.
    restart_child = 2,
    // An accepted START_SLOT: b = the slot generation Root now holds.
    start_slot = 3,
    // An accepted STOP_CHILD of a pool slot: b = the generation it stopped.
    stop_slot = 4,
    // An accepted RECLAIM_SLOT: b = the generation of the slot it reclaimed.
    reclaim_slot = 5,
};

/// `RootEvent.detail` of a `spec_reject` event: why Root did not apply the
/// header or active bank it read. An inactive bank mid-write is not reported.
pub const RootSpecReject = enum(u32) {
    unset = 0,
    header = 1,
    bank_torn = 2,
    bank_checksum = 3,
    bank_malformed = 4,
    undeclared_child = 5,
    regressed = 6,
    conflict = 7,
    unstable_copy = 8,
};

pub const PpOpcode = enum(u16) {
    unset = 0,
    hello = 1,
    restart_child = 2,
    start_slot = 3,
    stop_child = 4,
    resume_child = 5,
    reclaim_slot = 6,
    sync = 7,
};

pub const CtlResult = enum(u16) {
    unset = 0,
    ok = 1,
    refused = 2,
    ignored = 3,
    rate_limited = 4,
    bad_arg = 5,
    bad_version = 6,
    internal_error = 7,
    already_done = 8,
    stale = 9,
};

/// `ArenaStatus.last_refused_call`: the memory syscall refused most recently.
pub const ArenaCall = enum(u16) {
    none = 0,
    brk = 1,
    mmap = 2,
    munmap = 3,
    mprotect = 4,
};

/// `ErtsArg.flag`: an ERTS allocator flag a test image may add. `none` marks an
/// unused entry.
pub const ErtsFlag = enum(u32) {
    none = 0,
    mm_mcs = 1,
    mb_mmsbc = 2,
    mm_scs = 3,
    mm_sco = 4,
    mm_scrpm = 5,
};

/// The value an ERTS flag accepts: 0 or 1 for the booleans, a size or count
/// that fits 32 bits for the rest. beam_server's runtime_erts_args.c states the
/// same rule.
pub fn ertsValueOk(flag: ErtsFlag, value: u64) bool {
    return switch (flag) {
        .none => value == 0,
        .mm_sco, .mm_scrpm => value <= 1,
        .mm_mcs, .mb_mmsbc, .mm_scs => value <= std.math.maxInt(u32),
    };
}

// This is a decoder result, never a byte in a wire record.
pub const AbiReject = enum(u8) {
    ok = 0,
    magic = 1,
    version = 2,
    size = 3,
    checksum = 4,
    reserved = 5,
    unknown_kind = 6,
    range = 7,
    torn = 8,
};

pub const WorkerHealth = enum(u32) {
    unknown = 0,
    healthy = 1,
    unhealthy = 2,
};

/// `WorkerIdentityHeader.desired`: what the BEAM wants this incarnation to do.
pub const SlotDesired = enum(u32) {
    unset = 0,
    run = 1,
    drain = 2,
};

/// `WorkerStatusHeader.phase`: the worker's own boot and service machine.
pub const WorkerPhase = enum(u32) {
    unset = 0,
    booting = 1,
    scrubbing = 2,
    reconciling = 3,
    ready = 4,
    failed = 5,
    draining = 6,
    drained = 7,
};

/// `WorkerStatusHeader.fail_reason` while the phase is `failed`.
pub const WorkerFailReason = enum(u32) {
    none = 0,
    identity_magic = 1,
    identity_version = 2,
    identity_slot = 3,
    identity_class = 4,
    identity_generation = 5,
    identity_reserved = 6,
    identity_checksum = 7,
    identity_desired = 8,
    journal = 9,
};

pub const RequestKind = enum(u32) {
    work = 1,
    drain = 2,
    cancel = 3,
};

pub const CompletionKind = enum(u32) {
    work = 0x8001,
    drained = 0x8002,
    rejected = 0x8003,
};

pub const CompletionStatus = enum(u32) {
    ok = 0,
    bad_request = 1,
    stale_generation = 2,
    unsupported = 3,
    deadline_expired = 4,
    draining = 5,
    internal_error = 6,
    /// The request was cancelled before the worker started it. It never ran.
    cancelled = 7,
};

/// The workloads a native slot serves, named by a work entry's `workload_id`.
/// Any other value is answered `unsupported`.
///
/// - `echo` answers the payload.
/// - `checksum` answers the payload's CRC-32, 4 bytes little-endian.
/// - `spin` takes a 4-byte little-endian chunk count and burns that many
///   chunks of CPU, moving `progress` after each.
/// - `stall` takes the same count and burns as long without moving
///   `progress` or answering rounds, so the BEAM can tell a hung worker.
pub const NativeWorkload = enum(u32) {
    echo = 1,
    checksum = 2,
    spin = 3,
    stall = 4,
};

pub const SlotPhase = enum(u32) {
    unset = 0,
    unassigned = 1,
    staging = 2,
    starting = 3,
    ready = 4,
    draining = 5,
    stopping = 6,
    backoff = 7,
    quarantined = 8,
    gone = 9,
};

pub const SlotEvent = enum(u8) {
    prepare = 1,
    assign = 2,
    identity_committed = 3,
    matching_readiness = 4,
    scale_down = 5,
    drain_complete = 6,
    root_stopped = 7,
    timeout = 8,
    fault = 9,
    retry = 10,
    window_exhausted = 11,
    reclaim = 12,
    lifetime_exhausted = 13,
};

pub const Transition = struct {
    from: SlotPhase,
    to: SlotPhase,
    event: SlotEvent,
};

pub const slot_transitions = [_]Transition{
    .{ .from = .unassigned, .to = .staging, .event = .prepare },
    .{ .from = .unassigned, .to = .starting, .event = .assign },
    .{ .from = .staging, .to = .starting, .event = .identity_committed },
    .{ .from = .starting, .to = .ready, .event = .matching_readiness },
    .{ .from = .ready, .to = .draining, .event = .scale_down },
    .{ .from = .draining, .to = .stopping, .event = .drain_complete },
    .{ .from = .stopping, .to = .unassigned, .event = .root_stopped },
    .{ .from = .starting, .to = .backoff, .event = .timeout },
    .{ .from = .starting, .to = .backoff, .event = .fault },
    .{ .from = .ready, .to = .backoff, .event = .fault },
    .{ .from = .draining, .to = .stopping, .event = .timeout },
    .{ .from = .draining, .to = .backoff, .event = .fault },
    .{ .from = .backoff, .to = .starting, .event = .retry },
    .{ .from = .backoff, .to = .quarantined, .event = .window_exhausted },
    .{ .from = .quarantined, .to = .unassigned, .event = .reclaim },
    .{ .from = .backoff, .to = .gone, .event = .lifetime_exhausted },
    .{ .from = .quarantined, .to = .gone, .event = .lifetime_exhausted },
};

/// What became of one journal request, as the BEAM's ledger
/// (`chryso_request`) records it. `queued` waits in the BEAM, `published`
/// sits in the request journal, `active` was taken by the worker (its
/// `request_ack` reached the entry). `completed`, `cancelled`, `expired` and
/// `unknown` are terminal: `cancelled` never ran and only a cancel produces
/// it, `expired` reached its deadline before it was published, and `unknown`
/// was in flight when its slot was lost, so it may or may not have run.
pub const RequestState = enum(u8) {
    unset = 0,
    queued = 1,
    published = 2,
    active = 3,
    completed = 4,
    cancelled = 5,
    expired = 6,
    unknown = 7,
};

/// What moves a request. `publish` puts it in the journal; `publish_taken`
/// puts it there at or below an ack the worker already showed, so it is
/// active at once; `ack` is the worker's `request_ack` reaching it.
/// `complete` is a completion other than `cancelled`, `complete_cancelled`
/// the worker's `cancelled` answer to a CANCEL the BEAM published. `cancel`
/// settles a request the worker never saw, `expire` one whose deadline
/// passed while queued, and `lose` the loss of the slot. `withdraw` settles
/// a published request the worker's final `request_ack` stopped below: the
/// worker publishes its ack before any effect of an entry, so one past its
/// last ack never ran.
pub const RequestEvent = enum(u8) {
    publish = 1,
    publish_taken = 2,
    ack = 3,
    complete = 4,
    complete_cancelled = 5,
    cancel = 6,
    expire = 7,
    lose = 8,
    withdraw = 9,
};

pub const RequestTransition = struct {
    from: RequestState,
    to: RequestState,
    event: RequestEvent,
};

/// The terminal request states: no row leaves them.
pub const request_terminal = [_]RequestState{ .completed, .cancelled, .expired, .unknown };

/// Every legal request edge; (from, event) is unique, and nothing leaves a
/// terminal state, so an id reaches at most one terminal state. Both the
/// worker (`suite_exec`) and the ledger (`chryso_request:transitions/0`) are
/// held to this table.
pub const request_transitions = [_]RequestTransition{
    .{ .from = .queued, .to = .published, .event = .publish },
    .{ .from = .queued, .to = .active, .event = .publish_taken },
    .{ .from = .queued, .to = .cancelled, .event = .cancel },
    .{ .from = .queued, .to = .expired, .event = .expire },
    .{ .from = .published, .to = .active, .event = .ack },
    .{ .from = .published, .to = .completed, .event = .complete },
    .{ .from = .published, .to = .cancelled, .event = .complete_cancelled },
    .{ .from = .published, .to = .unknown, .event = .lose },
    .{ .from = .published, .to = .cancelled, .event = .withdraw },
    .{ .from = .active, .to = .completed, .event = .complete },
    .{ .from = .active, .to = .cancelled, .event = .complete_cancelled },
    .{ .from = .active, .to = .unknown, .event = .lose },
};

pub const Diagnostic = struct {
    path: []const u8 = "",
    invariant: []const u8 = "",
};

pub const RawTransition = struct {
    from: u32,
    to: u32,
    event: u8,
};

pub const raw_transitions = blk: {
    var rows: [slot_transitions.len]RawTransition = undefined;
    for (slot_transitions, 0..) |row, i| {
        rows[i] = .{
            .from = @intFromEnum(row.from),
            .to = @intFromEnum(row.to),
            .event = @intFromEnum(row.event),
        };
    }
    break :blk rows;
};

pub const raw_request_transitions = blk: {
    var rows: [request_transitions.len]RawTransition = undefined;
    for (request_transitions, 0..) |row, i| {
        rows[i] = .{
            .from = @intFromEnum(row.from),
            .to = @intFromEnum(row.to),
            .event = @intFromEnum(row.event),
        };
    }
    break :blk rows;
};

fn enumContains(comptime T: type, value: anytype) bool {
    inline for (@typeInfo(T).@"enum".fields) |field| {
        if (field.value == value) return true;
    }
    return false;
}

pub fn validateTransitions(rows: []const RawTransition, diagnostic: *Diagnostic) !void {
    diagnostic.* = .{};
    for (rows, 0..) |row, i| {
        if (!enumContains(SlotPhase, row.from) or !enumContains(SlotPhase, row.to) or
            row.from == @intFromEnum(SlotPhase.unset) or row.to == @intFromEnum(SlotPhase.unset))
        {
            diagnostic.* = .{ .path = "slot_transitions", .invariant = "declared nonzero phase" };
            return error.InvalidTransitionPhase;
        }
        if (!enumContains(SlotEvent, row.event)) {
            diagnostic.* = .{ .path = "slot_transitions", .invariant = "declared event" };
            return error.InvalidTransitionEvent;
        }
        for (rows[0..i]) |previous| {
            if (row.from == previous.from and row.event == previous.event) {
                diagnostic.* = .{ .path = "slot_transitions", .invariant = "unique from/event" };
                return error.DuplicateTransition;
            }
        }
    }
}

/// The request table's rules: declared nonzero states and declared events,
/// (from, event) unique, and no row leaving a terminal state.
pub fn validateRequestTransitions(rows: []const RawTransition, diagnostic: *Diagnostic) !void {
    diagnostic.* = .{};
    for (rows, 0..) |row, i| {
        if (!enumContains(RequestState, row.from) or !enumContains(RequestState, row.to) or
            row.from == @intFromEnum(RequestState.unset) or row.to == @intFromEnum(RequestState.unset))
        {
            diagnostic.* = .{ .path = "request_transitions", .invariant = "declared nonzero state" };
            return error.InvalidTransitionPhase;
        }
        if (!enumContains(RequestEvent, row.event)) {
            diagnostic.* = .{ .path = "request_transitions", .invariant = "declared event" };
            return error.InvalidTransitionEvent;
        }
        for (request_terminal) |terminal| {
            if (row.from == @intFromEnum(terminal)) {
                diagnostic.* = .{ .path = "request_transitions", .invariant = "terminal states absorb" };
                return error.TerminalTransition;
            }
        }
        for (rows[0..i]) |previous| {
            if (row.from == previous.from and row.event == previous.event) {
                diagnostic.* = .{ .path = "request_transitions", .invariant = "unique from/event" };
                return error.DuplicateTransition;
            }
        }
    }
}

pub const AtomicField = struct {
    record: []const u8,
    field: []const u8,
    width: u8,
};

// The C projection replaces these integer fields with lock-free _Atomic fields.
// The wire widths and offsets remain those of the extern structs below.
pub const atomic_fields = [_]AtomicField{
    .{ .record = "RootStatusHeader", .field = "seq", .width = 8 },
    .{ .record = "SpecHeader", .field = "active_bank", .width = 4 },
    .{ .record = "SpecBank", .field = "bank_seq", .width = 4 },
    .{ .record = "WorkerIdentityHeader", .field = "completion_ack", .width = 8 },
    .{ .record = "WorkerIdentityHeader", .field = "round", .width = 8 },
    .{ .record = "WorkerStatusHeader", .field = "request_ack", .width = 8 },
    .{ .record = "WorkerStatusHeader", .field = "status_seq", .width = 8 },
    .{ .record = "JournalHeader", .field = "published_seq", .width = 8 },
};

pub const RootStatusHeader = extern struct {
    magic: u64,
    abi_version: u32,
    child_count: u32,
    seq: u64,
    root_generation: u64,
    beam_incarnation: u64,
    now_ticks: u64,
    cntfrq: u64,
    event_head: u64,
    event_dropped: u64,
    // The spec Root last applied (observedGeneration); 0 is the compiled-in safe policy.
    applied_spec_generation: u64,
    applied_bank: u32,
    reserved0: u32 = 0,
};

pub const RootChildStatus = extern struct {
    state: u8,
    desired: u8,
    flags: u16,
    lifetime_count: u32,
    effective_budget: u32,
    fault_label: u32,
    // Raw fault IPC words; their interpretation depends on fault_label.
    fault_mr0: u64,
    fault_mr1: u64,
    last_fault_ticks: u64,
    last_restart_ticks: u64,
    // When Root first started the child; restarts update last_restart_ticks.
    boot_ticks: u64,
    cumulative_down_ticks: u64,
    slot_generation: u64,
    window_count: u32,
    reserved: u32 = 0,
};

/// One record of Root's lossy event ring. Payload by kind:
/// - boot: child 255, a = root_generation, b = beam_incarnation.
/// - fault: detail = seL4 fault label (0 if wider than 32 bits), a/b = the raw
///   fault IPC words, present as `flags` says.
/// - restart: a = lifetime_count, b = window_count after the charge.
/// - giveup: detail = RootGiveupReason, a = lifetime_count, b = window_count.
/// - control: detail = RootControlKind, child = its target; for
///   restart_child, a = the status seq the command observed.
/// - spec_reject: child 255, detail = RootSpecReject, a = the candidate
///   generation (0 when unreadable), b = the bank it concerns (0 for header
///   and unstable_copy). Root records a reason once until it changes.
/// No field carries an address, capability slot or other PD-local handle.
pub const RootEvent = extern struct {
    ticks: u64,
    kind: u8,
    child: u8,
    // The low two bits say whether a/b came from valid fault IPC words.
    flags: u16 = 0,
    detail: u32,
    a: u64,
    b: u64,
};

/// Root's status page: Root is the only writer and never reads it back.
///
/// Freshness contract for readers:
/// - Root publishes at the tail of its callbacks (init, fault, notified), not
///   on a heartbeat. A quiet page that stops changing proves nothing about
///   whether Root, or any child, is alive.
/// - A copy is consistent only if `seq` was the same nonzero even value
///   before and after it; retry a bounded number of times, then report torn.
/// - Identify a snapshot by (root_generation, beam_incarnation, seq). Within
///   one generation none of these, `event_head`, a row's `lifetime_count` or
///   its `cumulative_down_ticks` decreases; an equal seq means equal bytes.
/// - Age is `reader_ticks - now_ticks`, meaningful only when `cntfrq` is
///   nonzero and equals the reader's counter frequency. It is an observation,
///   never a health or readiness verdict.
/// - Child rows are authoritative. The event ring is diagnostic and may
///   overwrite: `event_dropped` counts Root's overwrites, while a reader's own
///   loss is `max(head - 128, 0) - previous_head` when that is positive.
/// - Root stops publishing, keeping the last even snapshot, before `seq`,
///   `event_head` or `beam_incarnation` could wrap; fault handling continues.
/// - Ordering relies on the one-core image serializing Root and the BEAM; an
///   SMP image needs a separate payload-ordering proof and is rejected.
pub const RootStatusPage = extern struct {
    header: RootStatusHeader,
    children: [child_count]RootChildStatus,
    events: [event_count]RootEvent,
    reserved_tail: [7240]u8 = [_]u8{0} ** 7240,
};

/// BEAM's committed policy page: the BEAM is the only writer, Root reads it.
///
/// Commit protocol, one bank at a time, always the inactive one:
/// - open: `bank_seq` becomes the next odd value (release);
/// - write: generation, length, record_count, budget[], desired[];
/// - seal: `crc32` is CRC-32/IEEE (seed 0xFFFFFFFF, reflected 0xEDB88320,
///   final complement) over all 2016 bank bytes with `crc32` and `bank_seq`
///   read as zero;
/// - close: `bank_seq` becomes the next even value (release);
/// - flip: `active_bank` selects the bank (release).
///
/// Root prefers the active bank and falls back to any other sealed bank, and
/// applies a bank only if its generation is newer than the one it holds, or
/// equal with identical budget[] and desired[]. Generation 0 means no spec. A
/// zero header or a bank whose `bank_seq` is 0 was never written. The writer
/// refuses to reopen a bank at `bank_seq` 0xffff_fffe rather than wrap it.
/// The CRC detects torn or corrupted writes, not a hostile writer; Root's
/// clamps bound what any accepted bank can do.
pub const SpecHeader = extern struct {
    magic: u64,
    abi_version: u32,
    active_bank: u32,
    reserved: [48]u8 = [_]u8{0} ** 48,
};

pub const SpecBank = extern struct {
    generation: u64,
    length: u32,
    crc32: u32,
    record_count: u32,
    bank_seq: u32,
    budget: [child_count]u32,
    desired: [child_count]u8,
    reserved_tail: [1682]u8 = [_]u8{0} ** 1682,
};

/// `PoolCommand.op`: what the BEAM asks of one pool slot through
/// /dev/chrysopool. Later ops append; none moves the record.
///
/// - `commit_identity` writes the slot's identity at a new generation and
///   restarts its request journal, only while Root holds the slot stopped.
/// - `publish_request` publishes one request entry into the slot's request
///   journal against the worker's `request_ack`, and notifies the worker.
/// - `ack_completion` moves the BEAM's `completion_ack` forward, never past
///   the worker's completion head, and notifies the worker (it may have been
///   waiting for completion credit).
/// - `hint` notifies the worker when a request it has not taken waits, or
///   when its status page shows jobs it left queued (a worker returns after
///   a bounded number of batches per wake and cannot wake itself), and does
///   nothing otherwise. Notifications are hints, so a hint is safe to
///   repeat; it is how the BEAM's scan tick reaches a worker that has no
///   timer of its own.
pub const PoolOp = enum(u16) {
    unset = 0,
    bump_round = 1,
    commit_identity = 2,
    publish_request = 3,
    ack_completion = 4,
    hint = 5,
};

/// `PoolReply.result`: beam_server's decision on a pool command, made from
/// a copy of the slot's identity page before anything is written.
pub const PoolResult = enum(u16) {
    unset = 0,
    ok = 1,
    bad_slot = 2,
    dormant = 3,
    invalid_identity = 4,
    stale = 5,
    exhausted = 6,
    /// publish_request: no credit, the worker has not taken enough.
    full = 7,
    /// A position the peer wrote contradicts the journal (an ack past the
    /// head, or more than capacity behind it). Nothing was written.
    corrupt = 8,
    /// publish_request: the entry breaks a request journal rule.
    invalid_entry = 9,
    /// commit_identity: Root's page does not show the slot stopped, or
    /// could not be read.
    not_stopped = 10,
    /// hint: no request waits, so no notification was sent.
    idle = 11,
};

pub const SpecPage = extern struct {
    header: SpecHeader,
    banks: [2]SpecBank,
};

// The device framing of one PPC. On the PPC itself the label is the
// opcode alone and exactly four MRs carry args; the reply label is the
// CtlResult and four MRs carry values. Any other word count is bad_arg and
// no MR is read.
//
// State-changing args are {child/slot, expected root_generation, observed
// RootStatusHeader.seq, operation value}: the lifetime_count for
// restart_child, the slot generation for slot opcodes. Every completed
// command publishes, so seq advances and one observation succeeds at most
// once. Root repeats the reply of its last completed command as
// already_done for an identical retry and answers any other mismatch with
// stale {root_generation, seq, lifetime_count, 0}. With publication stopped
// a state change is refused rather than left unfenced.
//
// HELLO: args {caller abi_version, 0, 0, 0}; values {abi_version,
// root_generation, beam_incarnation, cntfrq}, bad_version on mismatch.
// SYNC: args zero; values {seq, accepted, rate_limited, rejected}, refused
// while publication is stopped. RESTART_CHILD: values {RootEventKind of the
// outcome, RootGiveupReason or 0, lifetime_count, seq after publication}.
// START_SLOT: args {slot, root_generation, seq, generation}; runs a stopped
// slot at a generation newer than its own, never charging its fault budget,
// and is refused on a quarantined slot. STOP_CHILD: the same args with the
// slot's running generation; stops that incarnation only. RECLAIM_SLOT: the
// same args with a quarantined slot's generation; returns it to stopped,
// clearing its fault window and leaving lifetime_count as it was. All three
// reply {slot generation, seq after publication, lifetime_count, 0}, and
// stale {root_generation, seq, slot generation, 0}. RESUME_CHILD is refused. Every well-formed request
// spends a rate token; an empty bucket answers rate_limited.
pub const CtlCommand = extern struct {
    magic: u64,
    version: u16,
    opcode: u16,
    reserved0: u32 = 0,
    args: [4]u64,
    reserved: [16]u8 = [_]u8{0} ** 16,
};

pub const CtlReply = extern struct {
    magic: u64,
    version: u16,
    result: u16,
    reserved0: u32 = 0,
    values: [4]u64,
    reserved: [16]u8 = [_]u8{0} ** 16,
};

/// One command to a pool slot, written to /dev/chrysopool by the BEAM and
/// decided inside beam_server; no PPC. BUMP_ROUND: `slot` and the identity
/// `generation` the BEAM believes the slot runs. beam_server checks a copy
/// of the slot's identity page and, only when the slot exists, its identity
/// is valid, names that slot and carries that generation, and the round is
/// below its maximum, raises the identity's `round` by one and notifies the
/// worker. `body` is the op's own record: `PoolEmptyBody` for BUMP_ROUND and
/// HINT, `PoolCommitBody`, `JournalEntry` (with `generation` and `sequence`
/// zero, which the journal fills) for PUBLISH_REQUEST, and `PoolAckBody`.
/// Each has its own generated checker, chosen by `op`.
pub const PoolCommand = extern struct {
    magic: u64,
    version: u16,
    op: u16,
    slot: u16,
    reserved0: u16 = 0,
    generation: u64,
    reserved1: [40]u8 = [_]u8{0} ** 40,
    body: [256]u8 = [_]u8{0} ** 256,
};

/// The answer to one PoolCommand, read back from /dev/chrysopool. For
/// BUMP_ROUND: the slot and generation decided on, the round now in the
/// identity page (unchanged on a refusal), and the counter value when it
/// was raised (zero on a refusal). `value` is the op's own answer: the
/// sequence published (PUBLISH_REQUEST), or for a PUBLISH_REQUEST the
/// journal refused (full, corrupt, exhausted, invalid_entry) the worker's
/// request_ack it was judged against, since the worker may move it right
/// after; the ack now stored (ACK_COMPLETION); the request head (HINT); zero
/// otherwise.
pub const PoolReply = extern struct {
    magic: u64,
    version: u16,
    result: u16,
    slot: u16,
    reserved0: u16 = 0,
    generation: u64,
    round: u64,
    ticks: u64,
    value: u64,
    reserved: [16]u8 = [_]u8{0} ** 16,
};

/// `PoolCommand.body` for BUMP_ROUND and HINT: nothing.
pub const PoolEmptyBody = extern struct {
    reserved: [256]u8 = [_]u8{0} ** 256,
};

/// `PoolCommand.body` for COMMIT_IDENTITY: the workload the new generation
/// runs. Slot and class come from the command and the pool's layout.
pub const PoolCommitBody = extern struct {
    workload_ref: u64,
    reserved: [248]u8 = [_]u8{0} ** 248,
};

/// `PoolCommand.body` for ACK_COMPLETION: the new `completion_ack`, which
/// must move forward.
pub const PoolAckBody = extern struct {
    ack: u64,
    reserved: [248]u8 = [_]u8{0} ** 248,
};

/// beam_server's arena counters, one record per open of /dev/chrysomem. Written
/// and read inside beam_server only: the device copies the counters in one
/// cothread step, so there is no sequence lock. Counters saturate and cover one
/// BEAM incarnation. `calls` is indexed brk, mmap, munmap, mprotect. A refusal
/// is a result in [-4095, -1], or a brk that returned another break.
/// `fixed_relocated` counts MAP_FIXED requests answered at another address and
/// `relocated_pages` the pages they consumed. `brk_high` and `map_low` are the
/// highest break and lowest mapping returned, 0 until the first. `map_start` is
/// the top before the first observed mmap, so under a bump allocator
/// `map_start - map_low == mapped_pages * page size`. `incarnation` is the
/// snapshot generation: 1 on the cold boot, then one more per restart.
/// The arena's own view follows: `map_top` is its lowest mapped page (the top
/// while nothing is mapped), `live_pages` the pages mapped now, `hole_pages`
/// the free pages above `map_top`, `none_pages` the live `PROT_NONE` pages and
/// `zeroed_pages` the pages it zeroed. A recycler breaks the bump equation on
/// purpose and keeps `arena_base + arena_size - map_top ==
/// (live_pages + hole_pages) * page size`.
pub const ArenaStatus = extern struct {
    magic: u64,
    version: u16,
    last_refused_call: u16,
    last_refused_errno: u32,
    seq: u64,
    arena_base: u64,
    arena_size: u64,
    calls: [4]u64,
    refused: u64,
    fixed: u64,
    fixed_relocated: u64,
    mapped_bytes: u64,
    unmapped_bytes: u64,
    brk_high: u64,
    map_low: u64,
    last_refused_len: u64,
    mapped_pages: u64,
    incarnation: u64,
    relocated_pages: u64,
    map_start: u64,
    map_top: u64,
    live_pages: u64,
    hole_pages: u64,
    none_pages: u64,
    zeroed_pages: u64,
    reserved: [48]u8 = [_]u8{0} ** 48,
};

pub const ErtsArg = extern struct {
    flag: u32,
    reserved: u32 = 0,
    value: u64,
};

/// Extra ERTS emulator flags for one test image, patched into beam_server's
/// `.erts_args_config`. It denotes a finite map from flag to value, so the
/// bytes are canonical: present flags first in increasing enum order, no
/// duplicates, then `none` entries with value 0. The checker covers magic,
/// version, reserved bytes and flag membership. beam_server checks the order
/// and each flag's value range, and adds nothing unless all of it holds.
pub const ErtsArgs = extern struct {
    magic: u64,
    version: u16,
    reserved0: u16 = 0,
    reserved1: u32 = 0,
    entries: [4]ErtsArg,
    reserved: [48]u8 = [_]u8{0} ** 48,
};

/// One slot's assignment, written by the BEAM, read by the worker.
///
/// - The body (magic to crc32, `identity_body_size` bytes) changes only while
///   Root holds the slot stopped, so a running worker never sees it torn.
///   `crc32` is CRC-32/IEEE (the spec bank's) over the body with `crc32` read
///   as zero. It detects a BEAM that crashed mid-write, not a hostile writer.
/// - `desired`, `round` and `completion_ack` change while the worker runs.
///   Each is one naturally aligned word, read by the worker on every wakeup.
/// - `round` is the BEAM's liveness round: the worker echoes it in its status
///   page, and an idle worker answers every round although it has no timer.
/// - Generation 0 is never assigned; the slot is dormant.
pub const WorkerIdentityHeader = extern struct {
    magic: u64,
    abi_version: u32,
    slot: u16,
    class: u16,
    generation: u64,
    workload_ref: u64,
    crc32: u32,
    desired: u32,
    completion_ack: u64,
    round: u64,
    reserved: [8]u8 = [_]u8{0} ** 8,
};

/// The identity body ends where the fields the BEAM may change at run time
/// begin, so the layout is the only authority for its size.
pub const identity_body_size: usize = @offsetOf(WorkerIdentityHeader, "desired");

pub const WorkerIdentity = extern struct {
    header: WorkerIdentityHeader,
    reserved_tail: [4032]u8 = [_]u8{0} ** 4032,
};

/// One slot's service state, written by the worker with the seqlock protocol
/// (`status_seq` odd while writing, then the next even value), read by the
/// BEAM. A new incarnation writes its header, phase `booting` and its own
/// generation, before anything else, so a page left by the previous
/// generation never reads as this one's.
///
/// - `round_echo` is the last identity round the worker answered.
/// - `progress` moves while a long step (the heap scrub, one operation) runs,
///   so a busy worker is told apart from a hung one.
/// - `identity_crc32` repeats the identity body checksum the worker accepted.
pub const WorkerStatusHeader = extern struct {
    magic: u64,
    abi_version: u32,
    slot: u16,
    class: u16,
    generation: u64,
    phase: u32,
    health: u32,
    request_ack: u64,
    heartbeat_ticks: u64,
    accepted_count: u64,
    completed_count: u64,
    queue_depth: u32,
    reserved0: u32 = 0,
    failed_count: u64,
    status_seq: u64,
    round_echo: u64,
    progress: u64,
    fail_reason: u32,
    identity_crc32: u32,
    reserved1: [16]u8 = [_]u8{0} ** 16,
};

pub const WorkerStatus = extern struct {
    header: WorkerStatusHeader,
    reserved_tail: [3968]u8 = [_]u8{0} ** 3968,
};

pub const JournalHeader = extern struct {
    magic: u64,
    abi_version: u32,
    slot: u16,
    reserved0: u16 = 0,
    generation: u64,
    published_seq: u64,
    capacity: u32,
    entry_size: u32,
    reserved: [216]u8 = [_]u8{0} ** 216,
};

pub const JournalEntry = extern struct {
    generation: u64,
    sequence: u64,
    request_id: u64,
    workload_id: u64,
    deadline_ticks: u64,
    kind: u32,
    status: u32,
    payload_length: u16,
    flags: u16,
    reserved0: u32 = 0,
    payload: [journal_payload_size]u8,
    reserved1: [8]u8 = [_]u8{0} ** 8,
};

pub const JournalPage = extern struct {
    header: JournalHeader,
    entries: [journal_capacity]JournalEntry,
};

fn assertNoImplicitPadding(comptime T: type) void {
    const info = @typeInfo(T).@"struct";
    var next_offset: usize = 0;
    inline for (info.fields) |field| {
        if (@offsetOf(T, field.name) != next_offset)
            @compileError(@typeName(T) ++ " has implicit padding before " ++ field.name);
        next_offset += @sizeOf(field.type);
    }
    if (@sizeOf(T) != next_offset)
        @compileError(@typeName(T) ++ " has implicit tail padding");
}

pub fn validateReservedDefaults(comptime T: type, diagnostic: *Diagnostic) !void {
    diagnostic.* = .{};
    inline for (@typeInfo(T).@"struct".fields) |field| {
        if (comptime std.mem.startsWith(u8, field.name, "reserved") or std.mem.startsWith(u8, field.name, "pad")) {
            const declared = field.defaultValue() orelse {
                diagnostic.* = .{ .path = @typeName(T) ++ "." ++ field.name, .invariant = "reserved field has a zero default" };
                return error.InvalidReservedDefault;
            };
            if (!std.meta.eql(declared, std.mem.zeroes(field.type))) {
                diagnostic.* = .{ .path = @typeName(T) ++ "." ++ field.name, .invariant = "reserved field has a zero default" };
                return error.InvalidReservedDefault;
            }
        }
    }
}

comptime {
    for (.{
        RootStatusHeader, RootChildStatus,      RootEvent,      RootStatusPage,
        SpecHeader,       SpecBank,             SpecPage,       CtlCommand,
        CtlReply,         WorkerIdentityHeader, WorkerIdentity, WorkerStatusHeader,
        WorkerStatus,     JournalHeader,        JournalEntry,   JournalPage,
        ArenaStatus,      ErtsArg,              ErtsArgs,       PoolCommand,
        PoolReply,        PoolEmptyBody,        PoolCommitBody, PoolAckBody,
    }) |T| assertNoImplicitPadding(T);
}

pub fn validate(diagnostic: *Diagnostic) !void {
    diagnostic.* = .{};
    inline for (.{
        RootStatusHeader, RootChildStatus,      RootEvent,      RootStatusPage,
        SpecHeader,       SpecBank,             SpecPage,       CtlCommand,
        CtlReply,         WorkerIdentityHeader, WorkerIdentity, WorkerStatusHeader,
        WorkerStatus,     JournalHeader,        JournalEntry,   JournalPage,
        ArenaStatus,      ErtsArg,              ErtsArgs,       PoolCommand,
        PoolReply,        PoolEmptyBody,        PoolCommitBody, PoolAckBody,
    }) |T| try validateReservedDefaults(T, diagnostic);
    if (@sizeOf(RootStatusPage) != 16384 or @offsetOf(RootStatusPage, "events") != 5048) {
        diagnostic.* = .{ .path = "RootStatusPage", .invariant = "size and event offset" };
        return error.InvalidWireLayout;
    }
    if (@sizeOf(SpecPage) != 4096 or @sizeOf(SpecBank) != 2016 or
        @offsetOf(SpecBank, "bank_seq") != 20)
    {
        diagnostic.* = .{ .path = "SpecPage", .invariant = "bank size and sequence offset" };
        return error.InvalidWireLayout;
    }
    if (@sizeOf(WorkerIdentity) != 4096 or @sizeOf(WorkerStatus) != 4096 or
        @sizeOf(JournalPage) != 4096 or @sizeOf(JournalEntry) != 256)
    {
        diagnostic.* = .{ .path = "worker pages", .invariant = "page and entry sizes" };
        return error.InvalidWireLayout;
    }
    if (@offsetOf(RootStatusHeader, "seq") % @alignOf(u64) != 0 or
        @offsetOf(SpecHeader, "active_bank") % @alignOf(u32) != 0 or
        @offsetOf(SpecBank, "bank_seq") % @alignOf(u32) != 0 or
        @offsetOf(WorkerIdentityHeader, "completion_ack") % @alignOf(u64) != 0 or
        @offsetOf(WorkerIdentityHeader, "round") % @alignOf(u64) != 0 or
        @offsetOf(WorkerStatusHeader, "request_ack") % @alignOf(u64) != 0 or
        @offsetOf(WorkerStatusHeader, "status_seq") % @alignOf(u64) != 0 or
        @offsetOf(JournalHeader, "published_seq") % @alignOf(u64) != 0)
    {
        diagnostic.* = .{ .path = "atomic_fields", .invariant = "natural alignment" };
        return error.InvalidAtomicAlignment;
    }
    try validateTransitions(&raw_transitions, diagnostic);
    try validateRequestTransitions(&raw_request_transitions, diagnostic);
}

test "wire records have pinned sizes and offsets" {
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(RootStatusHeader));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(RootChildStatus));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(RootEvent));
    try std.testing.expectEqual(@as(usize, 16384), @sizeOf(RootStatusPage));
    try std.testing.expectEqual(@as(usize, 5048), @offsetOf(RootStatusPage, "events"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(RootStatusHeader, "seq"));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(SpecHeader));
    try std.testing.expectEqual(@as(usize, 2016), @sizeOf(SpecBank));
    try std.testing.expectEqual(@as(usize, 4096), @sizeOf(SpecPage));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(SpecPage, "banks"));
    try std.testing.expectEqual(@as(usize, 2080), @offsetOf(SpecPage, "banks") + @sizeOf(SpecBank));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(SpecBank, "bank_seq"));
    try std.testing.expectEqual(@as(usize, 334), @offsetOf(SpecBank, "reserved_tail"));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(CtlCommand));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(CtlReply));
    try std.testing.expectEqual(@as(usize, 320), @sizeOf(PoolCommand));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(PoolCommand, "body"));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(PoolReply));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(PoolReply, "value"));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(PoolEmptyBody));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(PoolCommitBody));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(PoolAckBody));
    try std.testing.expectEqual(@sizeOf(JournalEntry), @sizeOf(PoolCommitBody));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(ArenaStatus));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(ErtsArg));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(ErtsArgs));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ErtsArgs, "entries"));
    try std.testing.expectEqual(@as(usize, 208), @offsetOf(ArenaStatus, "reserved"));
    try std.testing.expectEqual(@as(usize, 168), @offsetOf(ArenaStatus, "map_top"));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(WorkerIdentityHeader));
    try std.testing.expectEqual(@as(usize, 4096), @sizeOf(WorkerIdentity));
    // Every identity and status field the worker or the BEAM reads is pinned
    // by offset, so a layout edit fails here before it reaches a codec.
    try std.testing.expectEqual(@as(usize, 36), identity_body_size);
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(WorkerIdentityHeader, "crc32"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(WorkerIdentityHeader, "completion_ack"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(WorkerIdentityHeader, "round"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(WorkerIdentityHeader, "reserved"));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(WorkerStatusHeader));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(WorkerStatusHeader, "status_seq"));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(WorkerStatusHeader, "round_echo"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(WorkerStatusHeader, "progress"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(WorkerStatusHeader, "fail_reason"));
    try std.testing.expectEqual(@as(usize, 108), @offsetOf(WorkerStatusHeader, "identity_crc32"));
    try std.testing.expectEqual(@as(usize, 112), @offsetOf(WorkerStatusHeader, "reserved1"));
    try std.testing.expectEqual(@as(usize, 4096), @sizeOf(WorkerStatus));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(JournalHeader));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(JournalEntry));
    try std.testing.expectEqual(@as(usize, 4096), @sizeOf(JournalPage));
}

test "magic integer represents its declared raw bytes" {
    try std.testing.expectEqual(@as(u64, 0x3141545359524843), magic.status);
    inline for ("CHRYSTA1", 0..) |byte, offset| {
        try std.testing.expectEqual(byte, @as(u8, @truncate(magic.status >> @as(u6, @intCast(offset * 8)))));
    }
}

test "journal enum values match the protocol sketch" {
    try std.testing.expectEqual(@as(u32, 1), @intFromEnum(RequestKind.work));
    try std.testing.expectEqual(@as(u32, 3), @intFromEnum(RequestKind.cancel));
    try std.testing.expectEqual(@as(u32, 0x8001), @intFromEnum(CompletionKind.work));
    try std.testing.expectEqual(@as(u32, 0x8003), @intFromEnum(CompletionKind.rejected));
    try std.testing.expectEqual(@as(u32, 0), @intFromEnum(CompletionStatus.ok));
    try std.testing.expectEqual(@as(u32, 6), @intFromEnum(CompletionStatus.internal_error));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(WorkerHealth));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(SlotPhase));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(SlotDesired));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(WorkerPhase));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(WorkerFailReason));
}

test "typed contract and transition table are valid" {
    var diagnostic: Diagnostic = .{};
    try validate(&diagnostic);
    try std.testing.expectEqualStrings("", diagnostic.path);
}

test "transition validation rejects undeclared and duplicate edges" {
    var diagnostic: Diagnostic = .{};
    var bad = raw_transitions;
    bad[0].to = 99;
    try std.testing.expectError(error.InvalidTransitionPhase, validateTransitions(&bad, &diagnostic));
    try std.testing.expectEqualStrings("declared nonzero phase", diagnostic.invariant);

    bad = raw_transitions;
    bad[1].event = bad[0].event;
    try std.testing.expectError(error.DuplicateTransition, validateTransitions(&bad, &diagnostic));
    try std.testing.expectEqualStrings("unique from/event", diagnostic.invariant);
}

test "request transition validation rejects undeclared, duplicate and terminal edges" {
    var diagnostic: Diagnostic = .{};
    var bad = raw_request_transitions;
    bad[0].to = 99;
    try std.testing.expectError(error.InvalidTransitionPhase, validateRequestTransitions(&bad, &diagnostic));
    try std.testing.expectEqualStrings("declared nonzero state", diagnostic.invariant);

    bad = raw_request_transitions;
    bad[1].event = bad[0].event;
    try std.testing.expectError(error.DuplicateTransition, validateRequestTransitions(&bad, &diagnostic));
    try std.testing.expectEqualStrings("unique from/event", diagnostic.invariant);

    bad = raw_request_transitions;
    bad[0].from = @intFromEnum(RequestState.completed);
    try std.testing.expectError(error.TerminalTransition, validateRequestTransitions(&bad, &diagnostic));
    try std.testing.expectEqualStrings("terminal states absorb", diagnostic.invariant);
}

test "reserved fields default to zero" {
    var diagnostic: Diagnostic = .{};
    const BadReserved = extern struct { value: u32, reserved: u32 = 1 };
    try std.testing.expectError(error.InvalidReservedDefault, validateReservedDefaults(BadReserved, &diagnostic));
    try std.testing.expect(std.mem.endsWith(u8, diagnostic.path, ".BadReserved.reserved"));
    try std.testing.expectEqualStrings("reserved field has a zero default", diagnostic.invariant);

    const command: CtlCommand = .{
        .magic = magic.command,
        .version = abi_version,
        .opcode = @intFromEnum(PpOpcode.hello),
        .args = .{ 0, 0, 0, 0 },
    };
    try std.testing.expectEqual(@as(u32, 0), command.reserved0);
    for (command.reserved) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    const event: RootEvent = .{ .ticks = 0, .kind = 0, .child = 0, .detail = 0, .a = 0, .b = 0 };
    try std.testing.expectEqual(@as(u16, 0), event.flags);

    const status = std.mem.zeroes(RootStatusPage);
    const spec = std.mem.zeroes(SpecPage);
    const journal = std.mem.zeroes(JournalPage);
    for (status.reserved_tail) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (spec.header.reserved) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (spec.banks[0].reserved_tail) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (journal.header.reserved) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}
