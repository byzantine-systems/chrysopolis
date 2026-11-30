//! Typed authority and invariant checks for the existing system ABI.
//!
//! The values below are the single authority. The host ABI tool serializes
//! them to JSON for pure Nix evaluation; both Zig builds validate that
//! projection before consuming it. No missing field has a fallback value.

const std = @import("std");

pub const driver_count = 4;
pub const page_size = 0x1000;
pub const non_crasher_pd_count = 13;

pub const Contract = struct {
    version: u32,
    microkit: struct {
        id_count: u8,
        absent_id: u8,
    },
    children: struct {
        crasher: u8,
        beam: u8,
    },
    drivers: [driver_count]Driver,
    giveup: struct {
        root_blk_channel: u8,
        blk_virt_channel: u8,
        // Root's end of the BEAM gone channel. Only the fallback test image
        // wires a dependent to it; elsewhere the id stays undeclared.
        root_beam_channel: u8,
    },
    // The test-only fallback peer's channel ends, in its own id space.
    fallback_peer: struct {
        beam_gone_channel: u8,
        timer_fault_channel: u8,
    },
    restart: struct {
        driver_budget: u32,
        beam_budget: u32,
        clock_min_hz: u64,
        clock_max_hz: u64,
        entry_fallback: u64,
        exit_fault_base: u64,
        exit_fault_size: u64,
        config_section: []const u8,
        config_words: u8,
        word_bytes: u8,
        pd_config_section: []const u8,
        pd_modes: u8,
    },
    memory: struct {
        heap: Region,
        snapshot: SnapshotRegion,
    },
    control: Control,
    pool: Pool,
    sections: struct {
        serial_client: []const u8,
        timer_client: []const u8,
        fs_client: []const u8,
        net_client: []const u8,
        lwip: []const u8,
    },
    config_sections: []const ConfigSection,
};

pub const Driver = struct {
    name: []const u8,
    child: u8,
    root_debug_channel: u8,
    root_fault_channel: u8,
    beam_debug_channel: u8,
    beam_fault_channel: u8,
};

pub const Region = struct {
    size: u64,
    vaddr: u64,
    setvar: []const u8,
};

pub const SnapshotRegion = struct {
    size: u64,
    vaddr: u64,
    setvar: []const u8,
    reset_stack_offset: u64,
    reset_stack_size: u64,
    survivors_offset: u64,
    survivors_size: u64,
    data_offset: u64,
};

pub const ConfigSection = struct {
    section: []const u8,
    blob: []const u8,
    elf: []const u8,
};

pub const ChannelPair = struct {
    root: u8,
    beam: u8,
};

pub const ControlRegion = struct {
    size: u64,
    root_vaddr: u64,
    beam_vaddr: u64,
    root_setvar: []const u8,
    beam_setvar: []const u8,
    root_cached: bool,
    beam_cached: bool,
};

pub const SpecRegion = struct {
    size: u64,
    root_vaddr: u64,
    beam_vaddr: u64,
    root_setvar: []const u8,
    beam_setvar: []const u8,
    root_cached: bool,
    beam_cached: bool,
    header_size: u32,
    bank_size: u32,
    banks: u8,
};

pub const Control = struct {
    abi_version: u32,
    pp_channel: ChannelPair,
    beam_dynamic_channel_floor: u8,
    status: ControlRegion,
    spec: SpecRegion,
    hard_budget_max: u32,
    command_rate: struct { tokens: u32, refill_ms: u32 },
    event_ring_entries: u32,
};

pub const WorkerClass = struct {
    name: []const u8,
    count: u8,
    priority: u8,
    budget: u32,
    period: u32,
    heap_size: u64,
    stack_size: u64,
};

pub const WorkerRegion = struct {
    size: u64,
    worker_vaddr: u64,
    beam_base_vaddr: u64,
    worker_setvar: []const u8,
    worker_cached: bool,
    beam_cached: bool,
};

pub const Pool = struct {
    elf: []const u8,
    child_base: u8,
    slots: u8,
    beam_window_stride: u64,
    // The most CPU the whole pool may claim, as a percentage of the one core:
    // the sum over slots of budget over period. Workers run above beam_server,
    // so a pool that could claim the whole core would starve its controller.
    utilisation_max_percent: u8,
    // beam_server's symbol for slot 0's status page. The other slots sit at
    // the ABI stride from it, and a zero value means the image has no pool.
    beam_status_setvar: []const u8,
    // Root's quarantine rule for a slot: the `faults`-th fault within its
    // leaky window (one fault leaks every `window_ms`) quarantines the slot
    // instead of holding it. Only a fenced RECLAIM_SLOT lifts it, so a
    // quarantine survives a BEAM reset. Drivers keep the lifetime budget.
    slot_window: struct { faults: u32, window_ms: u32 },
    classes: [2]WorkerClass,
    identity: WorkerRegion,
    status: WorkerRegion,
    transport: struct {
        beam_channel_base: u8,
        worker_channel: u8,
        beam_config_section: []const u8,
        journal_header_size: u32,
        journal_entry_size: u32,
        journal_entries: u8,
        journal_payload_size: u32,
        request: WorkerRegion,
        completion: WorkerRegion,
    },
    heap: struct {
        worker_vaddr: u64,
        setvar: []const u8,
    },
    runtime_profile: struct {
        wamr_slots: u8,
        module_staging_size: u64,
    },
};

pub const values: Contract = .{
    .version = 1,
    .microkit = .{ .id_count = 62, .absent_id = 255 },
    .children = .{ .crasher = 4, .beam = 5 },
    .drivers = .{
        .{ .name = "serial", .child = 0, .root_debug_channel = 0, .root_fault_channel = 4, .beam_debug_channel = 58, .beam_fault_channel = 54 },
        .{ .name = "timer", .child = 1, .root_debug_channel = 1, .root_fault_channel = 5, .beam_debug_channel = 59, .beam_fault_channel = 55 },
        .{ .name = "blk", .child = 2, .root_debug_channel = 2, .root_fault_channel = 6, .beam_debug_channel = 60, .beam_fault_channel = 56 },
        .{ .name = "eth", .child = 3, .root_debug_channel = 3, .root_fault_channel = 7, .beam_debug_channel = 61, .beam_fault_channel = 57 },
    },
    .giveup = .{ .root_blk_channel = 10, .blk_virt_channel = 61, .root_beam_channel = 12 },
    .fallback_peer = .{ .beam_gone_channel = 0, .timer_fault_channel = 1 },
    .restart = .{
        .driver_budget = 8,
        .beam_budget = 64,
        // The selected QEMU virt board reports 62.5 MHz. These bounds reject
        // an unusable counter without treating that board value as an ABI.
        .clock_min_hz = 1_000_000,
        .clock_max_hz = 1_000_000_000,
        .entry_fallback = 2097152,
        .exit_fault_base = 3198156800,
        .exit_fault_size = 4096,
        .config_section = ".restart_config",
        .config_words = 3,
        .word_bytes = 8,
        .pd_config_section = ".pd_restart_config",
        .pd_modes = 2,
    },
    .memory = .{
        .heap = .{ .size = 536870912, .vaddr = 1073741824, .setvar = "beam_heap_start" },
        .snapshot = .{
            .size = 524288,
            .vaddr = 805306368,
            .setvar = "beam_snapshot_start",
            .reset_stack_offset = 4096,
            .reset_stack_size = 16384,
            .survivors_offset = 20480,
            .survivors_size = 4096,
            .data_offset = 24576,
        },
    },
    .control = .{
        .abi_version = 1,
        .pp_channel = .{ .root = 11, .beam = 53 },
        .beam_dynamic_channel_floor = 6,
        .status = .{
            .size = 16384,
            .root_vaddr = 0x40000000,
            .beam_vaddr = 0x32000000,
            .root_setvar = "root_status_start",
            .beam_setvar = "root_status_view",
            .root_cached = true,
            .beam_cached = true,
        },
        .spec = .{
            .size = 4096,
            .root_vaddr = 0x40004000,
            .beam_vaddr = 0x32004000,
            .root_setvar = "orchestrator_spec_view",
            .beam_setvar = "orchestrator_spec_start",
            .root_cached = true,
            .beam_cached = true,
            .header_size = 64,
            .bank_size = 2016,
            .banks = 2,
        },
        .hard_budget_max = 64,
        .command_rate = .{ .tokens = 32, .refill_ms = 1000 },
        .event_ring_entries = 128,
    },
    .pool = .{
        .elf = "worker.elf",
        .child_base = 6,
        .slots = 16,
        .beam_window_stride = 0x10000,
        .utilisation_max_percent = 50,
        .beam_status_setvar = "pool_status_view",
        .slot_window = .{ .faults = 3, .window_ms = 60000 },
        // 12 x 80/4000 + 4 x 250/4000 is 49% of the core.
        .classes = .{
            .{ .name = "small", .count = 12, .priority = 40, .budget = 80, .period = 4000, .heap_size = 4194304, .stack_size = 65536 },
            .{ .name = "large", .count = 4, .priority = 60, .budget = 250, .period = 4000, .heap_size = 16777216, .stack_size = 131072 },
        },
        .identity = .{
            .size = 4096,
            .worker_vaddr = 0x10000000,
            .beam_base_vaddr = 0x34000000,
            .worker_setvar = "worker_identity",
            .worker_cached = true,
            .beam_cached = true,
        },
        .status = .{
            .size = 4096,
            .worker_vaddr = 0x10001000,
            .beam_base_vaddr = 0x34001000,
            .worker_setvar = "worker_status",
            .worker_cached = true,
            .beam_cached = true,
        },
        .transport = .{
            .beam_channel_base = 6,
            .worker_channel = 0,
            .beam_config_section = ".pool_transport_config",
            .journal_header_size = 256,
            .journal_entry_size = 256,
            .journal_entries = 15,
            .journal_payload_size = 192,
            .request = .{
                .size = 4096,
                .worker_vaddr = 0x10002000,
                .beam_base_vaddr = 0x34002000,
                .worker_setvar = "worker_request_view",
                .worker_cached = true,
                .beam_cached = true,
            },
            .completion = .{
                .size = 4096,
                .worker_vaddr = 0x10003000,
                .beam_base_vaddr = 0x34003000,
                .worker_setvar = "worker_completion_start",
                .worker_cached = true,
                .beam_cached = true,
            },
        },
        .heap = .{ .worker_vaddr = 0x20000000, .setvar = "worker_heap_start" },
        .runtime_profile = .{ .wamr_slots = 4, .module_staging_size = 2097152 },
    },
    .sections = .{
        .serial_client = ".serial_client_config",
        .timer_client = ".timer_client_config",
        .fs_client = ".fs_client_config",
        .net_client = ".net_client_config",
        .lwip = ".lib_sddf_lwip_config",
    },
    .config_sections = &.{
        .{ .section = ".device_resources", .blob = "serial_driver_device_resources.data", .elf = "serial_driver.elf" },
        .{ .section = ".serial_driver_config", .blob = "serial_driver_config.data", .elf = "serial_driver.elf" },
        .{ .section = ".serial_virt_tx_config", .blob = "serial_virt_tx.data", .elf = "serial_virt_tx.elf" },
        .{ .section = ".serial_virt_rx_config", .blob = "serial_virt_rx.data", .elf = "serial_virt_rx.elf" },
        .{ .section = ".device_resources", .blob = "timer_driver_device_resources.data", .elf = "timer_driver.elf" },
        .{ .section = ".serial_client_config", .blob = "serial_client_beam_server.data", .elf = "beam_server.elf" },
        .{ .section = ".timer_client_config", .blob = "timer_client_beam_server.data", .elf = "beam_server.elf" },
        .{ .section = ".device_resources", .blob = "blk_driver_device_resources.data", .elf = "blk_driver.elf" },
        .{ .section = ".blk_driver_config", .blob = "blk_driver.data", .elf = "blk_driver.elf" },
        .{ .section = ".blk_virt_config", .blob = "blk_virt.data", .elf = "blk_virt.elf" },
        .{ .section = ".blk_client_config", .blob = "blk_client_fatfs.data", .elf = "fat.elf" },
        .{ .section = ".fs_server_config", .blob = "fs_server_fatfs.data", .elf = "fat.elf" },
        .{ .section = ".fs_client_config", .blob = "fs_client_beam_server.data", .elf = "beam_server.elf" },
        .{ .section = ".device_resources", .blob = "eth_driver_device_resources.data", .elf = "eth_driver.elf" },
        .{ .section = ".net_driver_config", .blob = "net_driver.data", .elf = "eth_driver.elf" },
        .{ .section = ".net_virt_rx_config", .blob = "net_virt_rx.data", .elf = "net_virt_rx.elf" },
        .{ .section = ".net_virt_tx_config", .blob = "net_virt_tx.data", .elf = "net_virt_tx.elf" },
        .{ .section = ".net_copy_config", .blob = "net_copy_net_copy.data", .elf = "net_copy.elf" },
        .{ .section = ".net_client_config", .blob = "net_client_beam_server.data", .elf = "beam_server.elf" },
        .{ .section = ".lib_sddf_lwip_config", .blob = "lib_sddf_lwip_config_beam_server.data", .elf = "beam_server.elf" },
    },
};

pub fn load(allocator: std.mem.Allocator, path: []const u8) !Contract {
    const bytes = try std.fs.cwd().readFileAlloc(allocator, path, 1024 * 1024);
    const contract = try std.json.parseFromSliceLeaky(Contract, allocator, bytes, .{});
    try validate(contract);
    if (!contractEqual(contract, values)) return error.StaleSystemAbiProjection;
    return contract;
}

// std.meta.eql compares slices by identity. The JSON loader owns different
// string and array storage from the typed authority, so compare their contents.
fn contentEqual(comptime T: type, left: T, right: T) bool {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| blk: {
            if (pointer.size != .slice) @compileError("unsupported ABI pointer");
            if (left.len != right.len) break :blk false;
            for (left, right) |a, b| {
                if (!contentEqual(pointer.child, a, b)) break :blk false;
            }
            break :blk true;
        },
        .array => |array| blk: {
            for (0..array.len) |i| {
                if (!contentEqual(array.child, left[i], right[i])) break :blk false;
            }
            break :blk true;
        },
        .@"struct" => |record| blk: {
            inline for (record.fields) |field| {
                if (!contentEqual(field.type, @field(left, field.name), @field(right, field.name))) break :blk false;
            }
            break :blk true;
        },
        else => left == right,
    };
}

pub fn contractEqual(left: Contract, right: Contract) bool {
    return contentEqual(Contract, left, right);
}

pub fn validate(contract: Contract) !void {
    if (contract.version != 1) return error.UnsupportedAbiVersion;
    if (contract.microkit.id_count != 62) return error.InvalidMicrokitIdCount;
    if (contract.microkit.absent_id < contract.microkit.id_count) return error.InvalidAbsentId;
    if (contract.restart.config_words != 3 or contract.restart.word_bytes != 8) return error.InvalidRestartConfigLayout;
    if (contract.restart.pd_modes != 2) return error.InvalidPdRestartModeCount;
    if (contract.restart.driver_budget == 0 or contract.restart.beam_budget == 0) return error.InvalidRestartBudget;
    if (contract.restart.clock_min_hz < 1000 or contract.restart.clock_min_hz > contract.restart.clock_max_hz or
        contract.restart.clock_max_hz > 4_294_967_295) return error.InvalidRootClockBounds;
    if (contract.restart.exit_fault_size == 0 or contract.restart.exit_fault_size % page_size != 0) return error.InvalidExitFaultRange;
    if (contract.restart.exit_fault_base % page_size != 0) return error.InvalidExitFaultRange;
    if (contract.control.abi_version != 1 or contract.control.beam_dynamic_channel_floor == 0) return error.InvalidControlVersion;
    if (contract.control.status.size != 16384 or contract.control.spec.size != 4096 or
        contract.control.spec.header_size != 64 or contract.control.spec.bank_size != 2016 or
        contract.control.spec.banks != 2 or contract.control.event_ring_entries != 128)
        return error.InvalidControlGeometry;
    if (contract.pool.slots != 16 or contract.pool.child_base != 6 or
        contract.pool.beam_window_stride < 4 * page_size or
        contract.pool.beam_window_stride % page_size != 0)
        return error.InvalidPoolGeometry;
    if (contract.pool.transport.journal_header_size != 256 or contract.pool.transport.journal_entry_size != 256 or
        contract.pool.transport.journal_entries != 15 or contract.pool.transport.journal_payload_size != 192)
        return error.InvalidJournalGeometry;
    try validateControlRegion(contract.control.status);
    try validateControlRegion(contract.control.spec);
    try validateWorkerRegion(contract.pool.identity);
    try validateWorkerRegion(contract.pool.status);
    try validateWorkerRegion(contract.pool.transport.request);
    try validateWorkerRegion(contract.pool.transport.completion);

    const heap = contract.memory.heap;
    const snapshot = contract.memory.snapshot;
    if (heap.size == 0 or heap.size % page_size != 0 or heap.vaddr % page_size != 0) return error.InvalidHeapRegion;
    if (snapshot.size == 0 or snapshot.size % page_size != 0 or snapshot.vaddr % page_size != 0) return error.InvalidSnapshotRegion;
    if (rangesOverlap(heap.vaddr, heap.size, snapshot.vaddr, snapshot.size)) return error.OverlappingRuntimeRegions;
    if (rangesOverlap(heap.vaddr, heap.size, contract.restart.exit_fault_base, contract.restart.exit_fault_size)) return error.ExitFaultRangeMapped;
    if (rangesOverlap(snapshot.vaddr, snapshot.size, contract.restart.exit_fault_base, contract.restart.exit_fault_size)) return error.ExitFaultRangeMapped;

    const reset_stack_top = try std.math.add(u64, snapshot.reset_stack_offset, snapshot.reset_stack_size);
    const survivors_end = try std.math.add(u64, snapshot.survivors_offset, snapshot.survivors_size);
    if (snapshot.reset_stack_offset < page_size or reset_stack_top > snapshot.survivors_offset) return error.InvalidResetStackLayout;
    // src/pd/beam/restart/restart.c's _reset installs this top as SP (AAPCS64 wants it
    // 16-byte aligned) and loads it with a 16-bit `mov` immediate.
    if (reset_stack_top % 16 != 0 or reset_stack_top > 0xffff) return error.InvalidResetStackLayout;
    if (survivors_end > snapshot.data_offset or snapshot.data_offset >= snapshot.size) return error.InvalidSnapshotDataLayout;

    var child_ids = [_]u8{ contract.children.crasher, contract.children.beam, 0, 0, 0, 0 };
    // Root's fixed channels, filled through a cursor so a new one cannot
    // overwrite another by position.
    var root_channels: [driver_count * 2 + 2]u8 = undefined;
    var root_len: usize = driver_count * 2;
    var beam_channels: [driver_count * 2]u8 = undefined;
    const driver_names = [_][]const u8{ "serial", "timer", "blk", "eth" };
    for (contract.drivers, 0..) |driver, i| {
        if (!std.mem.eql(u8, driver.name, driver_names[i])) return error.InvalidDriverOrder;
        child_ids[i + 2] = driver.child;
        root_channels[i] = driver.root_debug_channel;
        root_channels[i + driver_count] = driver.root_fault_channel;
        beam_channels[i] = driver.beam_debug_channel;
        beam_channels[i + driver_count] = driver.beam_fault_channel;
        if (driver.root_debug_channel != i) return error.NonDenseRootDebugChannels;
        if (driver.root_fault_channel != i + driver_count) return error.NonDenseRootFaultChannels;
    }
    for ([_]u8{ contract.giveup.root_blk_channel, contract.giveup.root_beam_channel }) |id| {
        root_channels[root_len] = id;
        root_len += 1;
    }
    std.debug.assert(root_len == root_channels.len);
    try validateIds(&child_ids, contract.microkit.id_count);
    try validateIds(root_channels[0..root_len], contract.microkit.id_count);
    try validateIds(&beam_channels, contract.microkit.id_count);
    try validateIds(&.{contract.giveup.blk_virt_channel}, contract.microkit.id_count);
    try validateIds(&.{ contract.fallback_peer.beam_gone_channel, contract.fallback_peer.timer_fault_channel }, contract.microkit.id_count);

    if (contract.config_sections.len == 0) return error.EmptyConfigSectionMap;
    for (contract.config_sections, 0..) |mapping, i| {
        if (mapping.section.len == 0 or mapping.section[0] != '.' or mapping.blob.len == 0 or mapping.elf.len == 0) {
            return error.InvalidConfigSectionMapping;
        }
        for (contract.config_sections[0..i]) |previous| {
            if (std.mem.eql(u8, mapping.blob, previous.blob)) return error.DuplicateConfigBlob;
            if (std.mem.eql(u8, mapping.elf, previous.elf) and std.mem.eql(u8, mapping.section, previous.section)) {
                return error.DuplicateElfSectionMapping;
            }
        }
    }
    var diagnostic: Diagnostic = .{};
    try validateSemantics(contract, &diagnostic);
}

fn validateControlRegion(region: anytype) !void {
    if (region.size == 0 or region.size % page_size != 0 or
        region.root_vaddr % page_size != 0 or region.beam_vaddr % page_size != 0)
        return error.InvalidControlRegion;
    if (!region.root_cached or !region.beam_cached) return error.UncachedControlRegion;
}

fn validateWorkerRegion(region: WorkerRegion) !void {
    if (region.size != page_size or region.worker_vaddr % page_size != 0 or
        region.beam_base_vaddr % page_size != 0)
        return error.InvalidWorkerRegion;
    if (!region.worker_cached or !region.beam_cached) return error.UncachedWorkerRegion;
}

pub fn validateIds(ids: []const u8, id_count: u8) !void {
    for (ids, 0..) |id, i| {
        if (id >= id_count) return error.IdOutOfRange;
        for (ids[0..i]) |previous| {
            if (id == previous) return error.DuplicateId;
        }
    }
}

pub fn rangesOverlap(a_start: u64, a_size: u64, b_start: u64, b_size: u64) bool {
    const a_end = std.math.add(u64, a_start, a_size) catch return true;
    const b_end = std.math.add(u64, b_start, b_size) catch return true;
    return a_start < b_end and b_start < a_end;
}

pub const Diagnostic = struct {
    path: []const u8 = "",
    invariant: []const u8 = "",
};

const Mapping = struct {
    path: []const u8,
    start: u64,
    size: u64,
};

fn reject(diagnostic: *Diagnostic, path: []const u8, invariant: []const u8) error{InvalidSemanticAbi} {
    diagnostic.* = .{ .path = path, .invariant = invariant };
    return error.InvalidSemanticAbi;
}

fn checkMapping(mapping: Mapping, diagnostic: *Diagnostic) !void {
    if (mapping.size == 0 or mapping.size % page_size != 0 or mapping.start % page_size != 0)
        return reject(diagnostic, mapping.path, "nonzero page-aligned range");
    _ = std.math.add(u64, mapping.start, mapping.size) catch
        return reject(diagnostic, mapping.path, "address plus size does not overflow");
}

fn checkVSpace(mappings: []const Mapping, diagnostic: *Diagnostic) !void {
    for (mappings, 0..) |mapping, i| {
        try checkMapping(mapping, diagnostic);
        for (mappings[0..i]) |earlier| {
            if (rangesOverlap(mapping.start, mapping.size, earlier.start, earlier.size))
                return reject(diagnostic, mapping.path, "no overlap within one VSpace");
        }
    }
}

// These declarations describe VSpaces, not SDF mappings. Inspect the generated
// SDF and Microkit report before using the regions.
/// The pool's claim on the core in basis points (1/100 of a percent), each
/// class rounded up so the bound is never understated. Needs every period
/// nonzero, which validateSemantics checks first. The widest term,
/// 255 x maxInt(u32) x 10000, fits u64.
pub fn poolUtilisationBasisPoints(pool: Pool) u64 {
    var total: u64 = 0;
    for (pool.classes) |class| {
        const claimed = @as(u64, class.count) * class.budget * 10_000;
        total += (claimed + class.period - 1) / class.period;
    }
    return total;
}

pub fn validateSemantics(contract: Contract, diagnostic: *Diagnostic) !void {
    diagnostic.* = .{};
    const pool = contract.pool;
    const control = contract.control;
    if (contract.microkit.id_count != 62)
        return reject(diagnostic, "microkit.id_count", "Microkit channel and child ID count is 62");
    if (@as(u16, non_crasher_pd_count) + pool.slots + 1 > 63)
        return reject(diagnostic, "pool.slots", "base PDs plus workers plus crasher fit the PD limit");
    const last_child = std.math.add(u16, pool.child_base, pool.slots) catch unreachable;
    if (last_child > contract.microkit.id_count)
        return reject(diagnostic, "pool.child_base", "last worker child is below the ID count");

    var child_ids: [62]u8 = undefined;
    var child_len: usize = 0;
    child_ids[child_len] = contract.children.crasher;
    child_len += 1;
    child_ids[child_len] = contract.children.beam;
    child_len += 1;
    for (contract.drivers) |driver| {
        child_ids[child_len] = driver.child;
        child_len += 1;
    }
    for (0..pool.slots) |slot| {
        child_ids[child_len] = @intCast(@as(u16, pool.child_base) + @as(u16, @intCast(slot)));
        child_len += 1;
    }
    validateIds(child_ids[0..child_len], contract.microkit.id_count) catch
        return reject(diagnostic, "pool.child_base", "worker and existing child IDs are unique and in range");

    var root_channels: [driver_count * 2 + 3]u8 = undefined;
    var beam_channels: [driver_count * 2 + 1 + 62]u8 = undefined;
    var root_len: usize = 0;
    var beam_len: usize = 0;
    for (contract.drivers) |driver| {
        root_channels[root_len] = driver.root_debug_channel;
        root_len += 1;
        root_channels[root_len] = driver.root_fault_channel;
        root_len += 1;
        beam_channels[beam_len] = driver.beam_debug_channel;
        beam_len += 1;
        beam_channels[beam_len] = driver.beam_fault_channel;
        beam_len += 1;
    }
    root_channels[root_len] = contract.giveup.root_blk_channel;
    root_len += 1;
    root_channels[root_len] = contract.giveup.root_beam_channel;
    root_len += 1;
    root_channels[root_len] = control.pp_channel.root;
    root_len += 1;
    beam_channels[beam_len] = control.pp_channel.beam;
    beam_len += 1;
    for (0..pool.slots) |slot| {
        const id = @as(u16, pool.transport.beam_channel_base) + @as(u16, @intCast(slot));
        if (id >= contract.microkit.id_count)
            return reject(diagnostic, "pool.transport.beam_channel_base", "worker channel IDs are in range");
        beam_channels[beam_len] = @intCast(id);
        beam_len += 1;
    }
    validateIds(root_channels[0..root_len], contract.microkit.id_count) catch
        return reject(diagnostic, "control.pp_channel.root", "Root channel IDs are unique and in range");
    validateIds(beam_channels[0..beam_len], contract.microkit.id_count) catch
        return reject(diagnostic, "pool.transport.beam_channel_base", "BEAM channel IDs are unique and in range");
    for (beam_channels[0..beam_len]) |id| {
        if (id < control.beam_dynamic_channel_floor)
            return reject(diagnostic, "control.beam_dynamic_channel_floor", "fixed BEAM channels are above the dynamic floor");
    }
    if (pool.transport.worker_channel >= contract.microkit.id_count)
        return reject(diagnostic, "pool.transport.worker_channel", "worker channel ID is in range");

    if (control.status.size != 16384)
        return reject(diagnostic, "control.status.size", "status page matches wire layout and capacity");
    if (control.event_ring_entries != 128)
        return reject(diagnostic, "control.event_ring_entries", "event capacity matches wire layout");
    if (control.spec.size != 4096)
        return reject(diagnostic, "control.spec.size", "spec page matches wire layout");
    if (control.spec.header_size != 64)
        return reject(diagnostic, "control.spec.header_size", "spec header matches wire layout");
    if (control.spec.bank_size != 2016)
        return reject(diagnostic, "control.spec.bank_size", "spec bank matches wire layout");
    if (control.spec.banks != 2)
        return reject(diagnostic, "control.spec.banks", "spec has two banks");
    if (pool.identity.size != 4096)
        return reject(diagnostic, "pool.identity.size", "worker page matches wire envelope");
    if (pool.status.size != 4096)
        return reject(diagnostic, "pool.status.size", "worker page matches wire envelope");
    if (pool.transport.request.size != 4096)
        return reject(diagnostic, "pool.transport.request.size", "journal page matches wire envelope");
    if (pool.transport.completion.size != 4096)
        return reject(diagnostic, "pool.transport.completion.size", "journal page matches wire envelope");
    if (pool.transport.journal_header_size != 256)
        return reject(diagnostic, "pool.transport.journal_header_size", "journal header matches wire layout");
    if (pool.transport.journal_entry_size != 256)
        return reject(diagnostic, "pool.transport.journal_entry_size", "journal entry matches wire layout");
    if (pool.transport.journal_entries != 15)
        return reject(diagnostic, "pool.transport.journal_entries", "journal capacity matches wire layout");
    if (pool.transport.journal_payload_size != 192)
        return reject(diagnostic, "pool.transport.journal_payload_size", "journal payload matches wire layout");

    if (!control.status.root_cached)
        return reject(diagnostic, "control.status.root_cached", "mapping is cacheable");
    if (!control.status.beam_cached)
        return reject(diagnostic, "control.status.beam_cached", "mapping is cacheable");
    if (!control.spec.root_cached)
        return reject(diagnostic, "control.spec.root_cached", "mapping is cacheable");
    if (!control.spec.beam_cached)
        return reject(diagnostic, "control.spec.beam_cached", "mapping is cacheable");
    const worker_regions = [_]WorkerRegion{ pool.identity, pool.status, pool.transport.request, pool.transport.completion };
    const worker_paths = [_][]const u8{ "pool.identity", "pool.status", "pool.transport.request", "pool.transport.completion" };
    const worker_cached_paths = [_][]const u8{ "pool.identity.worker_cached", "pool.status.worker_cached", "pool.transport.request.worker_cached", "pool.transport.completion.worker_cached" };
    const beam_cached_paths = [_][]const u8{ "pool.identity.beam_cached", "pool.status.beam_cached", "pool.transport.request.beam_cached", "pool.transport.completion.beam_cached" };
    for (worker_regions, worker_cached_paths, beam_cached_paths) |region, worker_path, beam_path| {
        if (!region.worker_cached)
            return reject(diagnostic, worker_path, "mapping is cacheable");
        if (!region.beam_cached)
            return reject(diagnostic, beam_path, "mapping is cacheable");
    }

    if (control.hard_budget_max < contract.restart.driver_budget or control.hard_budget_max < contract.restart.beam_budget)
        return reject(diagnostic, "control.hard_budget_max", "hard limit covers driver and BEAM budgets");
    if (control.command_rate.tokens == 0)
        return reject(diagnostic, "control.command_rate.tokens", "rate is nonzero");
    if (control.command_rate.refill_ms == 0)
        return reject(diagnostic, "control.command_rate.refill_ms", "refill period is nonzero");
    var class_total: u16 = 0;
    for (pool.classes, 0..) |class, i| {
        class_total += class.count;
        if (class.budget == 0 or class.period == 0 or class.budget > class.period)
            return reject(diagnostic, if (i == 0) "pool.classes[0].budget" else "pool.classes[1].budget", "budget is positive and at most period");
        if (class.heap_size == 0 or class.heap_size % page_size != 0)
            return reject(diagnostic, if (i == 0) "pool.classes[0].heap_size" else "pool.classes[1].heap_size", "heap size is a nonzero page multiple");
        if (class.stack_size == 0 or class.stack_size % page_size != 0)
            return reject(diagnostic, if (i == 0) "pool.classes[0].stack_size" else "pool.classes[1].stack_size", "stack size is a nonzero page multiple");
        if (pool.runtime_profile.module_staging_size > class.heap_size)
            return reject(diagnostic, "pool.runtime_profile.module_staging_size", "module staging fits worker heap");
    }
    if (class_total != pool.slots)
        return reject(diagnostic, "pool.classes", "sum of class counts equals slots");
    if (pool.slot_window.faults == 0 or pool.slot_window.window_ms == 0)
        return reject(diagnostic, "pool.slot_window", "a slot window has faults and a length");
    if (pool.utilisation_max_percent == 0 or pool.utilisation_max_percent > 100)
        return reject(diagnostic, "pool.utilisation_max_percent", "a percentage of one core");
    if (poolUtilisationBasisPoints(pool) > @as(u64, pool.utilisation_max_percent) * 100)
        return reject(diagnostic, "pool.classes", "pool utilisation fits utilisation_max_percent");
    if (pool.runtime_profile.wamr_slots == 0 or pool.runtime_profile.wamr_slots > pool.slots)
        return reject(diagnostic, "pool.runtime_profile.wamr_slots", "WAMR slots fit worker pool");

    const root_maps = [_]Mapping{
        .{ .path = "control.status.root_vaddr", .start = control.status.root_vaddr, .size = control.status.size },
        .{ .path = "control.spec.root_vaddr", .start = control.spec.root_vaddr, .size = control.spec.size },
    };
    try checkVSpace(&root_maps, diagnostic);

    var beam_maps: [5 + 4 * 62]Mapping = undefined;
    beam_maps[0] = .{ .path = "memory.heap.vaddr", .start = contract.memory.heap.vaddr, .size = contract.memory.heap.size };
    beam_maps[1] = .{ .path = "memory.snapshot.vaddr", .start = contract.memory.snapshot.vaddr, .size = contract.memory.snapshot.size };
    beam_maps[2] = .{ .path = "restart.exit_fault_base", .start = contract.restart.exit_fault_base, .size = contract.restart.exit_fault_size };
    beam_maps[3] = .{ .path = "control.status.beam_vaddr", .start = control.status.beam_vaddr, .size = control.status.size };
    var beam_map_len: usize = 4;
    beam_maps[beam_map_len] = .{ .path = "control.spec.beam_vaddr", .start = control.spec.beam_vaddr, .size = control.spec.size };
    beam_map_len += 1;
    for (0..pool.slots) |slot| {
        const offset = std.math.mul(u64, @intCast(slot), pool.beam_window_stride) catch
            return reject(diagnostic, "pool.beam_window_stride", "worker window address does not overflow");
        for (worker_regions, worker_paths) |region, path| {
            const start = std.math.add(u64, region.beam_base_vaddr, offset) catch
                return reject(diagnostic, path, "worker window address does not overflow");
            beam_maps[beam_map_len] = .{ .path = path, .start = start, .size = region.size };
            beam_map_len += 1;
        }
    }
    try checkVSpace(beam_maps[0..beam_map_len], diagnostic);

    for (pool.classes) |class| {
        const worker_maps = [_]Mapping{
            .{ .path = "pool.identity.worker_vaddr", .start = pool.identity.worker_vaddr, .size = pool.identity.size },
            .{ .path = "pool.status.worker_vaddr", .start = pool.status.worker_vaddr, .size = pool.status.size },
            .{ .path = "pool.transport.request.worker_vaddr", .start = pool.transport.request.worker_vaddr, .size = pool.transport.request.size },
            .{ .path = "pool.transport.completion.worker_vaddr", .start = pool.transport.completion.worker_vaddr, .size = pool.transport.completion.size },
            .{ .path = "pool.heap.worker_vaddr", .start = pool.heap.worker_vaddr, .size = class.heap_size },
        };
        try checkVSpace(&worker_maps, diagnostic);
    }
}

test "typed ABI is valid and rejects conflicting values" {
    try validate(values);

    var bad = values;
    bad.children.beam = bad.children.crasher;
    try std.testing.expectError(error.DuplicateId, validate(bad));

    bad = values;
    bad.memory.snapshot.vaddr = bad.memory.heap.vaddr;
    try std.testing.expectError(error.OverlappingRuntimeRegions, validate(bad));

    bad = values;
    bad.version = 2;
    try std.testing.expectError(error.UnsupportedAbiVersion, validate(bad));

    bad = values;
    bad.restart.clock_min_hz = bad.restart.clock_max_hz + 1;
    try std.testing.expectError(error.InvalidRootClockBounds, validate(bad));
}

test "required ABI fields cannot be omitted" {
    try std.testing.expectError(error.MissingField, std.json.parseFromSliceLeaky(Contract, std.testing.allocator, "{}", .{}));
}

test "new control and pool geometry is required" {
    var bad = values;
    bad.control.status.root_cached = false;
    try std.testing.expectError(error.UncachedControlRegion, validate(bad));

    bad = values;
    bad.control.status.root_vaddr += 1;
    try std.testing.expectError(error.InvalidControlRegion, validate(bad));

    bad = values;
    bad.pool.transport.request.beam_cached = false;
    try std.testing.expectError(error.UncachedWorkerRegion, validate(bad));

    bad = values;
    bad.pool.transport.request.beam_base_vaddr += 1;
    try std.testing.expectError(error.InvalidWorkerRegion, validate(bad));

    bad = values;
    bad.pool.transport.journal_entries = 16;
    try std.testing.expectError(error.InvalidJournalGeometry, validate(bad));
}

test "the pool may not claim the core its controller runs on" {
    // 12 x 80/4000 + 4 x 250/4000.
    try std.testing.expectEqual(@as(u64, 4900), poolUtilisationBasisPoints(values.pool));
    var diagnostic: Diagnostic = .{};
    try validateSemantics(values, &diagnostic);

    // The budgets this pool had before the bound existed claimed 500% of the core.
    var bad = values;
    bad.pool.classes[0].budget = 1000;
    bad.pool.classes[1].budget = 2000;
    try std.testing.expectEqual(@as(u64, 50_000), poolUtilisationBasisPoints(bad.pool));
    try std.testing.expectError(error.InvalidSemanticAbi, validateSemantics(bad, &diagnostic));
    try std.testing.expectEqualStrings("pool utilisation fits utilisation_max_percent", diagnostic.invariant);

    // The boundary: 260 per large slot is exactly 50%, 261 is over.
    var edge = values;
    edge.pool.classes[1].budget = 260;
    try std.testing.expectEqual(@as(u64, 5000), poolUtilisationBasisPoints(edge.pool));
    try validateSemantics(edge, &diagnostic);
    edge.pool.classes[1].budget = 261;
    try std.testing.expectError(error.InvalidSemanticAbi, validateSemantics(edge, &diagnostic));

    // A share that is not a whole basis point rounds up, never down.
    edge = values;
    edge.pool.classes[1] = .{ .name = "large", .count = 1, .priority = 60, .budget = 1, .period = 3, .heap_size = 16777216, .stack_size = 131072 };
    edge.pool.classes[0].count = 15;
    try std.testing.expectEqual(@as(u64, 15 * 200 + 3334), poolUtilisationBasisPoints(edge.pool));

    bad = values;
    bad.pool.utilisation_max_percent = 0;
    try std.testing.expectError(error.InvalidSemanticAbi, validateSemantics(bad, &diagnostic));
}
