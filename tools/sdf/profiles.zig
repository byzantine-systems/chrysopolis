//! The image profiles gen-sdf can describe, and what each one budgets for.
//!
//! Pure: no sdfgen, no files. A profile names one fixed topology. production
//! is the shipped one and carries no test affordance. Each test profile is
//! production plus named affordances (restart adds the crasher, the debug
//! channels and fixed addresses for the net queues, fallback the debug channels and the fallback peer, nomap the
//! debug channels without the control pages). pool is production plus the 16
//! worker slots, which is not a test affordance: production adopts it once
//! the pool is qualified. Until then the slots are a reserved tier in every
//! other profile, and in pool they are base PDs, never both.
//!
//! The board, the policy and the versions below are the inputs capacity.zig
//! checks against. The policy's two declared figures are upper bounds that
//! nix/check-image.py holds every assembled image to, measuring its
//! report.txt with the SDK's object sizes:
//! - pd_kernel_bytes, 128 KiB: the test image's kernel objects (TCBs, CNodes
//!   of 512 and 64 slots, VSpaces, page tables, scheduling contexts, replies,
//!   notifications, endpoints) plus IPC buffers and the monitor's stack take
//!   0.86 MiB against 13 x 128 KiB = 1.63 MiB
//! - kernel_image_reserve, 128 MiB: the image file (loader, kernel, capDL
//!   initialiser, spec and every ELF) plus the frames the ELF segments load
//!   into take 75 MiB in the largest image
//!
//! Laws (in this file), each killed by the planted defect beside it:
//! - parse(["--profile", name(p)]) is p for every profile, and every other
//!   argument vector in an enumerated set is rejected (unknown ignored)
//! - a spec with cpus other than 1 is rejected (cpus = 2 accepted)
//! - production carries no test affordance and keeps the control pages,
//!   and every other profile adds at least one (crasher left in production)
//! - the manifest names exactly the affordances the profile's spec sets
//!   (write emits a constant list)
//! - on the shipped board a fixed region below the SDK's memory, in its
//!   device window, costs no RAM (RAM starting at QEMU's 0x40000000)
//! - only pool carries the slots, its reserved tiers are every other
//!   profile's less the pool tier, its slot blocks are owned slot by slot and
//!   its slots are a CPU group at the ABI's bound (pool tier kept in pool)

const std = @import("std");
const cap = @import("capacity.zig");

pub const Profile = enum {
    production,
    restart,
    fallback,
    nomap,
    pool,
};

pub const Spec = struct {
    cpus: u8,
    crasher: bool,
    restart_debug: bool,
    fallback_peer: bool,
    /// The sDDF net queues at fixed physical addresses, so the testbed can
    /// read every hop's head and tail from outside the guest (W30). Placement
    /// only: no PD, map or channel changes.
    fixed_net_queues: bool,
    control_pages: bool,
    pool: bool,
};

pub fn spec(p: Profile) Spec {
    return switch (p) {
        .production => .{ .cpus = 1, .crasher = false, .restart_debug = false, .fallback_peer = false, .fixed_net_queues = false, .control_pages = true, .pool = false },
        .restart => .{ .cpus = 1, .crasher = true, .restart_debug = true, .fallback_peer = false, .fixed_net_queues = true, .control_pages = true, .pool = false },
        .fallback => .{ .cpus = 1, .crasher = false, .restart_debug = true, .fallback_peer = true, .fixed_net_queues = false, .control_pages = true, .pool = false },
        .nomap => .{ .cpus = 1, .crasher = false, .restart_debug = true, .fallback_peer = false, .fixed_net_queues = false, .control_pages = false, .pool = false },
        .pool => .{ .cpus = 1, .crasher = false, .restart_debug = false, .fallback_peer = false, .fixed_net_queues = false, .control_pages = true, .pool = true },
    };
}

pub const SpecError = error{ UnsupportedCpuCount, InvalidCombination };

/// The test affordances a profile adds to production, named as Spec's fields.
/// control_pages is not one: production has them, and nomap removes them.
pub const affordance_names = [_][]const u8{ "crasher", "restart_debug", "fallback_peer", "fixed_net_queues" };

/// The names of p's affordances, from its spec.
pub fn affordances(comptime p: Profile) []const []const u8 {
    const names = comptime blk: {
        const s = spec(p);
        var list: []const []const u8 = &.{};
        for (affordance_names) |name| {
            if (@field(s, name)) list = list ++ .{name};
        }
        break :blk list;
    };
    return names;
}

/// affordances for a profile known only at run time.
pub fn affordancesOf(p: Profile) []const []const u8 {
    return switch (p) {
        inline else => |q| affordances(q),
    };
}

/// The generator emits a one-core image only. SMP enters with its own profile.
pub fn validate(s: Spec) SpecError!void {
    if (s.cpus != 1) return error.UnsupportedCpuCount;
    // The peer takes over beam_server's end of the timer fault-injection
    // channel and maps Root's status page.
    if (s.fallback_peer and (!s.restart_debug or !s.control_pages)) return error.InvalidCombination;
    // Root publishes each slot's row on the status page, and the BEAM starts a
    // slot only after reading that row.
    if (s.pool and !s.control_pages) return error.InvalidCombination;
}

pub const Args = struct {
    dtb: []const u8,
    sddf: []const u8,
    out: []const u8,
    profile: Profile,
};

pub const usage = "usage: gen-sdf <board.dtb> <sddf-path> <output-dir> --profile <production|restart|fallback|nomap|pool>\n";

/// args excludes the program name. Exactly three paths and one --profile.
pub fn parse(args: []const []const u8) error{Usage}!Args {
    if (args.len != 5) return error.Usage;
    if (!std.mem.eql(u8, args[3], "--profile")) return error.Usage;
    for (args[0..3]) |path| {
        if (path.len == 0 or std.mem.startsWith(u8, path, "--")) return error.Usage;
    }
    const profile = std.meta.stringToEnum(Profile, args[4]) orelse return error.Usage;
    return .{ .dtb = args[0], .sddf = args[1], .out = args[2], .profile = profile };
}

pub const microkit_version = "2.3.0";
pub const sdfgen_version = "0.35.0";

/// qemu_virt_aarch64 in the SDK's debug configuration. The memory is what the
/// SDK's board/qemu_virt_aarch64/debug/platform_gen.json gives the kernel,
/// which the Microkit tool's boot emulation also reads: [0x60000000,
/// 0xc0000000). QEMU's -m 2G starts at 0x40000000, and the SDK treats the 512
/// MiB below 0x60000000 as device memory. check-capacity-manifest holds these
/// numbers to that file.
pub const board: cap.Board = .{
    .name = "qemu_virt_aarch64",
    .ram_base = 0x6000_0000,
    .ram_size = 0x6000_0000,
    .paddr_top = 0xa000_0000,
    .cores = 1,
};

pub const policy: cap.Policy = .{
    .kernel_image_reserve = 128 * 1024 * 1024,
    .headroom = 256 * 1024 * 1024,
    .pd_kernel_bytes = 128 * 1024,
};

pub const WorkerClass = struct { count: u64, heap: u64, stack: u64 };

/// The system ABI's numbers the reserved tiers and blocks are built from.
pub const Abi = struct {
    classes: []const WorkerClass,
    pool_utilisation_max_percent: u8,
    slot_pages_bytes: u64,
    pool_child_base: u8,
    pool_slots: u8,
    pool_beam_channel_base: u8,
    beam_stack: u64,
    pp_root_channel: u8,
    pp_beam_channel: u8,
    beam_test_first: u8,
    beam_test_count: u8,
};

fn each(count: u64, bytes: u64) error{Overflow}!u64 {
    return std.math.mul(u64, count, bytes);
}

/// The prefix every worker slot's PD name starts with: slot k is worker<k>.
pub const worker_prefix = "worker";

/// Future occupants, each with its PDs, Root children and memory. VMM guest RAM
/// and WAMR module staging enter with the profiles that select them.
pub fn tiers(abi: Abi, p: cap.Policy) error{Overflow}![4]cap.Tier {
    var pool: cap.Usage = .zero;
    for (abi.classes) |class| {
        var per = try std.math.add(u64, class.heap, class.stack);
        per = try std.math.add(u64, per, abi.slot_pages_bytes);
        per = try std.math.add(u64, per, p.pd_kernel_bytes);
        pool = try pool.add(.{ .pds = class.count, .children = class.count, .memory_bytes = try each(class.count, per) });
    }
    return .{
        .{ .name = "pool", .usage = pool },
        .{ .name = "smp", .usage = .{ .pds = 3, .memory_bytes = try each(3, try std.math.add(u64, abi.beam_stack, p.pd_kernel_bytes)) } },
        .{ .name = "shmem_dist", .usage = .{ .pds = 2, .memory_bytes = try each(2, try std.math.add(u64, p.default_stack, p.pd_kernel_bytes)) } },
        .{ .name = "vmm", .usage = .{ .pds = 4, .children = 4, .memory_bytes = try each(4, try std.math.add(u64, p.default_stack, p.pd_kernel_bytes)) } },
    };
}

/// The tiers a profile still reserves: all of them, except that a profile
/// with the slots counts them as base PDs and drops the pool tier.
pub const Tiers = struct {
    items: [4]cap.Tier,
    len: usize,

    pub fn slice(self: *const Tiers) []const cap.Tier {
        return self.items[0..self.len];
    }
};

pub fn tiersFor(s: Spec, abi: Abi, p: cap.Policy) error{Overflow}!Tiers {
    const all = try tiers(abi, p);
    if (!s.pool) return .{ .items = all, .len = all.len };
    var out: Tiers = .{ .items = undefined, .len = 0 };
    for (all) |tier| {
        if (std.mem.eql(u8, tier.name, "pool")) continue;
        out.items[out.len] = tier;
        out.len += 1;
    }
    return out;
}

/// The slots' share of the core, held to the ABI's bound, or null for a
/// profile without the slots.
pub fn cpuGroup(s: Spec, abi: Abi) ?cap.CpuGroup {
    if (!s.pool) return null;
    return .{ .label = "pool", .prefix = worker_prefix, .count = abi.pool_slots, .max_permille = @as(u64, abi.pool_utilisation_max_percent) * 10 };
}

/// Ids held for an occupant. With the slots, slot k alone holds Root child
/// pool_child_base + k and beam_server channel pool_beam_channel_base + k.
/// Without them nothing may hold either block. The control channel belongs to
/// its two ends, and the BEAM's test block to Root.
pub fn reservations(abi: Abi, s: Spec) [5]cap.Reservation {
    const slots: cap.Owner = if (s.pool) .{ .indexed = worker_prefix } else .none;
    return .{
        .{ .label = "pool children", .pd = "root", .space = .child, .first = abi.pool_child_base, .count = abi.pool_slots, .owner = slots },
        .{ .label = "pool channels", .pd = "beam_server", .space = .channel, .first = abi.pool_beam_channel_base, .count = abi.pool_slots, .owner = slots },
        .{ .label = "root control", .pd = "root", .space = .channel, .first = abi.pp_root_channel, .count = 1, .owner = .{ .peer = "beam_server" } },
        .{ .label = "beam control", .pd = "beam_server", .space = .channel, .first = abi.pp_beam_channel, .count = 1, .owner = .{ .peer = "root" } },
        .{ .label = "beam test block", .pd = "beam_server", .space = .channel, .first = abi.beam_test_first, .count = abi.beam_test_count, .owner = .{ .peer = "root" } },
    };
}

test "parse accepts exactly one profile and three paths" {
    inline for (@typeInfo(Profile).@"enum".fields) |field| {
        const p: Profile = @enumFromInt(field.value);
        const a = try parse(&.{ "b.dtb", "sddf", "out", "--profile", @tagName(p) });
        try std.testing.expectEqual(p, a.profile);
        try std.testing.expectEqualStrings("out", a.out);
    }
    const rejected = [_][]const []const u8{
        &.{},
        &.{ "b.dtb", "sddf", "out" },
        &.{ "b.dtb", "sddf", "out", "--with-crasher" },
        &.{ "b.dtb", "sddf", "out", "--with-crasher", "--with-restart-debug" },
        &.{ "b.dtb", "sddf", "out", "--profile" },
        &.{ "b.dtb", "sddf", "out", "--profile", "smp" },
        &.{ "b.dtb", "sddf", "out", "--profile", "Production" },
        &.{ "b.dtb", "sddf", "out", "--profile", "restart", "--profile", "restart" },
        &.{ "b.dtb", "sddf", "out", "--profile", "restart", "--with-crasher" },
        &.{ "b.dtb", "sddf", "out", "--prof", "restart" },
        &.{ "b.dtb", "sddf", "--profile", "restart", "out" },
        &.{ "b.dtb", "", "out", "--profile", "restart" },
    };
    for (rejected) |args| try std.testing.expectError(error.Usage, parse(args));
}

test "only one CPU is supported" {
    inline for (@typeInfo(Profile).@"enum".fields) |field| {
        try validate(spec(@enumFromInt(field.value)));
    }
    var s = spec(.production);
    s.cpus = 2;
    try std.testing.expectError(error.UnsupportedCpuCount, validate(s));
    s.cpus = 0;
    try std.testing.expectError(error.UnsupportedCpuCount, validate(s));
    var peer = spec(.fallback);
    peer.restart_debug = false;
    try std.testing.expectError(error.InvalidCombination, validate(peer));
    peer = spec(.fallback);
    peer.control_pages = false;
    try std.testing.expectError(error.InvalidCombination, validate(peer));
}

test "production is the base every other profile adds to" {
    const base = spec(.production);
    try std.testing.expect(!base.crasher and !base.restart_debug and !base.fallback_peer and !base.fixed_net_queues and base.control_pages and !base.pool);
    inline for (@typeInfo(Profile).@"enum".fields) |field| {
        const p: Profile = @enumFromInt(field.value);
        if (p != .production) {
            const s = spec(p);
            try std.testing.expect(s.crasher or s.restart_debug or s.fallback_peer or !s.control_pages or s.pool);
        }
    }
}

/// The shipped system ABI's numbers, written out so the laws do not depend on
/// the build options gen-sdf takes them from.
const test_abi: Abi = .{
    .classes = &.{ .{ .count = 12, .heap = 4 << 20, .stack = 64 << 10 }, .{ .count = 4, .heap = 16 << 20, .stack = 128 << 10 } },
    .pool_utilisation_max_percent = 50,
    .slot_pages_bytes = 4 * 4096,
    .pool_child_base = 6,
    .pool_slots = 16,
    .pool_beam_channel_base = 6,
    .beam_stack = 2 << 20,
    .pp_root_channel = 11,
    .pp_beam_channel = 53,
    .beam_test_first = 54,
    .beam_test_count = 8,
};

test "tiers carve the pool from the worker classes" {
    const abi = test_abi;
    const t = try tiers(abi, policy);
    try std.testing.expectEqual(16, t[0].usage.pds);
    try std.testing.expectEqual(16, t[0].usage.children);
    // 12 x (4 MiB + 64 KiB + 16 KiB + 128 KiB) + 4 x (16 MiB + 128 KiB + 16 KiB + 128 KiB)
    try std.testing.expectEqual(12 * ((4 << 20) + (208 << 10)) + 4 * ((16 << 20) + (272 << 10)), t[0].usage.memory_bytes);
    var total: cap.Usage = .zero;
    for (t) |tier| total = try total.add(tier.usage);
    try std.testing.expectEqual(25, total.pds);
}

test "the manifest names exactly the profile's affordances" {
    const pds = [_]cap.Pd{
        .{ .name = "root" },
        .{ .name = "beam_server", .parent = "root", .child_id = @enumFromInt(5) },
    };
    const mrs = [_]cap.Mr{.{ .name = "heap", .size = 0x1000 }};
    const t: cap.Topology = .{ .pds = &pds, .mrs = &mrs, .maps = &.{}, .channels = &.{}, .irqs = &.{} };
    const in: cap.Input = .{ .root = "root", .board = board, .policy = policy, .cpus = 1, .tiers = &.{}, .reservations = &.{} };
    var d: cap.Diagnostic = .{};
    const m = try cap.check(t, in, &d);
    inline for (@typeInfo(Profile).@"enum".fields) |field| {
        const p: Profile = @enumFromInt(field.value);
        const s = spec(p);
        var buf: [16 * 1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try cap.write(&m, t, in, .{
            .profile = @tagName(p),
            .microkit = microkit_version,
            .sdfgen = sdfgen_version,
            .affordances = affordancesOf(p),
            .control_pages = s.control_pages,
            .pool_slots = if (s.pool) 16 else 0,
        }, &w);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
        defer parsed.deinit();
        const listed = parsed.value.object.get("affordances").?.array.items;
        var count: usize = 0;
        inline for (affordance_names) |name| {
            var found = false;
            for (listed) |item| {
                if (std.mem.eql(u8, item.string, name)) found = true;
            }
            try std.testing.expectEqual(@field(s, name), found);
            count += @intFromBool(@field(s, name));
        }
        try std.testing.expectEqual(count, listed.len);
        try std.testing.expectEqual(s.control_pages, parsed.value.object.get("control_pages").?.bool);
        try std.testing.expectEqual(@as(i64, if (s.pool) 16 else 0), parsed.value.object.get("pool_slots").?.integer);
    }
}

test "a fixed region in the SDK's device window costs no RAM" {
    const pds = [_]cap.Pd{
        .{ .name = "root" },
        .{ .name = "beam_server", .parent = "root", .child_id = @enumFromInt(5) },
    };
    const in: cap.Input = .{ .root = "root", .board = board, .policy = policy, .cpus = 1, .tiers = &.{}, .reservations = &.{} };
    const plain = [_]cap.Mr{.{ .name = "heap", .size = 0x1000 }};
    const windowed = plain ++ [_]cap.Mr{.{ .name = "window", .size = 0x1000, .paddr = 0x5000_0000 }};
    var d: cap.Diagnostic = .{};
    const before = try cap.check(.{ .pds = &pds, .mrs = &plain, .maps = &.{}, .channels = &.{}, .irqs = &.{} }, in, &d);
    const after = try cap.check(.{ .pds = &pds, .mrs = &windowed, .maps = &.{}, .channels = &.{}, .irqs = &.{} }, in, &d);
    try std.testing.expectEqual(before.mr_bytes, after.mr_bytes);
    try std.testing.expectEqual(before.mmio_bytes + 0x1000, after.mmio_bytes);
    // The kernel's memory starts where the SDK says, not where QEMU's RAM does.
    try std.testing.expectEqual(0x6000_0000, board.ram_base);
    try std.testing.expectEqual(0xc000_0000, board.ram_base + board.ram_size);
}

test "the slots are base PDs in pool and a reserved tier everywhere else" {
    inline for (@typeInfo(Profile).@"enum".fields) |field| {
        const p: Profile = @enumFromInt(field.value);
        const s = spec(p);
        try std.testing.expectEqual(p == .pool, s.pool);
        try validate(s);

        const kept = try tiersFor(s, test_abi, policy);
        var has_pool_tier = false;
        for (kept.slice()) |tier| {
            if (std.mem.eql(u8, tier.name, "pool")) has_pool_tier = true;
        }
        // Counted once: as base PDs in pool, as the reserved tier elsewhere.
        try std.testing.expectEqual(!s.pool, has_pool_tier);
        try std.testing.expectEqual((try tiers(test_abi, policy)).len - @intFromBool(s.pool), kept.len);

        const r = reservations(test_abi, s);
        for (r[0..2]) |block| {
            switch (block.owner) {
                .indexed => |prefix| {
                    try std.testing.expect(s.pool);
                    try std.testing.expectEqualStrings(worker_prefix, prefix);
                },
                .none => try std.testing.expect(!s.pool),
                .peer => return error.TestUnexpectedResult,
            }
        }

        if (cpuGroup(s, test_abi)) |group| {
            try std.testing.expect(s.pool);
            try std.testing.expectEqual(@as(u8, 16), group.count);
            try std.testing.expectEqual(@as(u64, 500), group.max_permille);
        } else try std.testing.expect(!s.pool);
    }

    // The slots publish rows on Root's page, so pool needs the control pages.
    var no_pages = spec(.pool);
    no_pages.control_pages = false;
    try std.testing.expectError(error.InvalidCombination, validate(no_pages));
}
