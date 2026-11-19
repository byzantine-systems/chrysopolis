//! The image profiles gen-sdf can describe, and what each one budgets for.
//!
//! Pure: no sdfgen, no files. A profile names one fixed topology. production
//! is the shipped one and carries no test affordance. Each other profile is
//! production plus named affordances (restart adds the crasher and the debug
//! channels, fallback the debug channels and the fallback peer, nomap the
//! debug channels without the control pages).
//!
//! The board, the policy and the versions below are the inputs capacity.zig
//! checks against. The policy's two declared figures come from the test
//! image's report.txt and are replaced per image by the image gate:
//! - pd_kernel_bytes, 128 KiB: the report lists 14 TCBs (13 PDs plus the
//!   monitor), 27 CNodes 16 KiB apart, 116 page tables of 4 KiB, 14
//!   scheduling contexts, 14 replies, 13 notifications, 3 endpoints and 14
//!   IPC buffers, about 0.95 MiB against 14 x 128 KiB = 1.75 MiB
//! - kernel_image_reserve, 128 MiB: the image is 41.7 MiB (loader, kernel,
//!   capDL initialiser, spec and every ELF) and the ELF segments load into
//!   9043 frames of 4 KiB (35.3 MiB), about 77 MiB together
//!
//! Laws (in this file), each killed by the planted defect beside it:
//! - P1 parse(["--profile", name(p)]) is p for every profile, and every other
//!   argument vector in an enumerated set is rejected (unknown ignored)
//! - P2 a spec with cpus other than 1 is rejected (cpus = 2 accepted)
//! - P3 production carries no test affordance and keeps the control pages,
//!   and every other profile adds at least one (crasher left in production)

const std = @import("std");
const cap = @import("capacity.zig");

pub const Profile = enum {
    production,
    restart,
    fallback,
    nomap,
};

pub const Spec = struct {
    cpus: u8,
    crasher: bool,
    restart_debug: bool,
    fallback_peer: bool,
    control_pages: bool,
};

pub fn spec(p: Profile) Spec {
    return switch (p) {
        .production => .{ .cpus = 1, .crasher = false, .restart_debug = false, .fallback_peer = false, .control_pages = true },
        .restart => .{ .cpus = 1, .crasher = true, .restart_debug = true, .fallback_peer = false, .control_pages = true },
        .fallback => .{ .cpus = 1, .crasher = false, .restart_debug = true, .fallback_peer = true, .control_pages = true },
        .nomap => .{ .cpus = 1, .crasher = false, .restart_debug = true, .fallback_peer = false, .control_pages = false },
    };
}

pub const SpecError = error{ UnsupportedCpuCount, InvalidCombination };

/// The generator emits a one-core image only. SMP enters with its own profile.
pub fn validate(s: Spec) SpecError!void {
    if (s.cpus != 1) return error.UnsupportedCpuCount;
    // The peer takes over beam_server's end of the timer fault-injection
    // channel and maps Root's status page.
    if (s.fallback_peer and (!s.restart_debug or !s.control_pages)) return error.InvalidCombination;
}

pub const Args = struct {
    dtb: []const u8,
    sddf: []const u8,
    out: []const u8,
    profile: Profile,
};

pub const usage = "usage: gen-sdf <board.dtb> <sddf-path> <output-dir> --profile <production|restart|fallback|nomap>\n";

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

/// qemu_virt_aarch64 in the SDK's debug configuration. RAM is a kernel
/// build-time constant of the board, not QEMU's -m.
pub const board: cap.Board = .{
    .name = "qemu_virt_aarch64",
    .ram_base = 0x4000_0000,
    .ram_size = 0x8000_0000,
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

/// Ids held for an occupant. The pool's have none yet, the control channel
/// belongs to its two ends, and the BEAM's test block to Root.
pub fn reservations(abi: Abi) [5]cap.Reservation {
    return .{
        .{ .label = "pool children", .pd = "root", .space = .child, .first = abi.pool_child_base, .count = abi.pool_slots },
        .{ .label = "pool channels", .pd = "beam_server", .space = .channel, .first = abi.pool_beam_channel_base, .count = abi.pool_slots },
        .{ .label = "root control", .pd = "root", .space = .channel, .first = abi.pp_root_channel, .count = 1, .owner = "beam_server" },
        .{ .label = "beam control", .pd = "beam_server", .space = .channel, .first = abi.pp_beam_channel, .count = 1, .owner = "root" },
        .{ .label = "beam test block", .pd = "beam_server", .space = .channel, .first = abi.beam_test_first, .count = abi.beam_test_count, .owner = "root" },
    };
}

test "P1 parse accepts exactly one profile and three paths" {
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

test "P2 only one CPU is supported" {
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

test "P3 production is the base every other profile adds to" {
    const base = spec(.production);
    try std.testing.expect(!base.crasher and !base.restart_debug and !base.fallback_peer and base.control_pages);
    inline for (@typeInfo(Profile).@"enum".fields) |field| {
        const p: Profile = @enumFromInt(field.value);
        if (p != .production) {
            const s = spec(p);
            try std.testing.expect(s.crasher or s.restart_debug or s.fallback_peer or !s.control_pages);
        }
    }
}

test "tiers carve the pool from the worker classes" {
    const abi: Abi = .{
        .classes = &.{ .{ .count = 12, .heap = 4 << 20, .stack = 64 << 10 }, .{ .count = 4, .heap = 16 << 20, .stack = 128 << 10 } },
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
    const t = try tiers(abi, policy);
    try std.testing.expectEqual(16, t[0].usage.pds);
    try std.testing.expectEqual(16, t[0].usage.children);
    // 12 x (4 MiB + 64 KiB + 16 KiB + 128 KiB) + 4 x (16 MiB + 128 KiB + 16 KiB + 128 KiB)
    try std.testing.expectEqual(12 * ((4 << 20) + (208 << 10)) + 4 * ((16 << 20) + (272 << 10)), t[0].usage.memory_bytes);
    var total: cap.Usage = .zero;
    for (t) |tier| total = try total.add(tier.usage);
    try std.testing.expectEqual(25, total.pds);
}
