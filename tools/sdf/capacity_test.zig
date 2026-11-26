//! Laws of capacity.zig. The list and each law's planted defect head that
//! file. Random cases draw from std.testing.random_seed (--seed reproduces a
//! run) and print the seed when they fail.

const std = @import("std");
const cap = @import("capacity.zig");
const testing = std.testing;

const KiB = 1024;
const MiB = 1024 * KiB;

// Usage keeps the shape the laws below are written against.
comptime {
    std.debug.assert(@TypeOf(cap.Usage.add) == fn (cap.Usage, cap.Usage) error{Overflow}!cap.Usage);
    std.debug.assert(@TypeOf(cap.Usage.fits) == fn (cap.Usage, cap.Usage) bool);
    std.debug.assert(@TypeOf(cap.Usage.zero) == cap.Usage);
}

fn child(id: u8) cap.ChildId {
    return @enumFromInt(id);
}

fn ch(id: u8) cap.ChannelId {
    return @enumFromInt(id);
}

const board: cap.Board = .{
    .name = "test",
    .ram_base = 0x4000_0000,
    .ram_size = 2048 * MiB,
    .paddr_top = 0xa000_0000,
    .cores = 1,
};

const policy: cap.Policy = .{
    .kernel_image_reserve = 128 * MiB,
    .headroom = 256 * MiB,
    .pd_kernel_bytes = 128 * KiB,
};

const reservations = [_]cap.Reservation{
    .{ .label = "pool children", .pd = "root", .space = .child, .first = 6, .count = 16 },
    .{ .label = "pool channels", .pd = "beam", .space = .channel, .first = 6, .count = 16 },
    .{ .label = "beam control", .pd = "beam", .space = .channel, .first = 53, .count = 1, .owner = .{ .peer = "root" } },
};

fn input(tiers: []const cap.Tier) cap.Input {
    return .{ .root = "root", .board = board, .policy = policy, .cpus = 1, .tiers = tiers, .reservations = &reservations };
}

const base_pds = [_]cap.Pd{
    .{ .name = "root", .budget = 1000 },
    .{ .name = "beam", .parent = "root", .child_id = child(5), .stack_size = 2 * MiB },
    .{ .name = "driver", .parent = "root", .child_id = child(0), .budget = 100, .period = 400 },
};
const base_mrs = [_]cap.Mr{
    .{ .name = "heap", .size = 64 * MiB, .page_size = 2 * MiB },
    .{ .name = "regs", .size = 0x1000, .paddr = 0x0900_0000 },
    .{ .name = "dma", .size = 0x2000, .paddr = 0x9f00_0000 },
};
const base_maps = [_]cap.Map{
    .{ .pd = "beam", .mr = "heap" },
    .{ .pd = "driver", .mr = "regs" },
    .{ .pd = "driver", .mr = "dma" },
};
const base_channels = [_]cap.Channel{
    .{ .a = .{ .pd = "beam", .id = ch(53) }, .b = .{ .pd = "root", .id = ch(11) } },
    .{ .a = .{ .pd = "beam", .id = ch(1) }, .b = .{ .pd = "driver", .id = ch(1) } },
};
const base_irqs = [_]cap.Irq{.{ .pd = "driver", .id = ch(0) }};

const base: cap.Topology = .{
    .pds = &base_pds,
    .mrs = &base_mrs,
    .maps = &base_maps,
    .channels = &base_channels,
    .irqs = &base_irqs,
};

/// A topology built from the base plus extra pieces, in fixed-size storage.
const Built = struct {
    pds: [cap.max_pds]cap.Pd = undefined,
    mrs: [64]cap.Mr = undefined,
    maps: [64]cap.Map = undefined,
    channels: [64]cap.Channel = undefined,
    irqs: [8]cap.Irq = undefined,
    n_pds: usize = 0,
    n_mrs: usize = 0,
    n_maps: usize = 0,
    n_channels: usize = 0,
    n_irqs: usize = 0,
    unmodelled: []const cap.Unmodelled = &.{},

    fn from(t: cap.Topology) Built {
        var b: Built = .{};
        for (t.pds) |x| b.pd(x);
        for (t.mrs) |x| b.mr(x);
        for (t.maps) |x| b.map(x);
        for (t.channels) |x| b.channel(x);
        for (t.irqs) |x| b.irq(x);
        return b;
    }
    fn pd(b: *Built, x: cap.Pd) void {
        b.pds[b.n_pds] = x;
        b.n_pds += 1;
    }
    fn mr(b: *Built, x: cap.Mr) void {
        b.mrs[b.n_mrs] = x;
        b.n_mrs += 1;
    }
    fn map(b: *Built, x: cap.Map) void {
        b.maps[b.n_maps] = x;
        b.n_maps += 1;
    }
    fn channel(b: *Built, x: cap.Channel) void {
        b.channels[b.n_channels] = x;
        b.n_channels += 1;
    }
    fn irq(b: *Built, x: cap.Irq) void {
        b.irqs[b.n_irqs] = x;
        b.n_irqs += 1;
    }
    fn topology(b: *const Built) cap.Topology {
        return .{
            .pds = b.pds[0..b.n_pds],
            .mrs = b.mrs[0..b.n_mrs],
            .maps = b.maps[0..b.n_maps],
            .channels = b.channels[0..b.n_channels],
            .irqs = b.irqs[0..b.n_irqs],
            .unmodelled = b.unmodelled,
        };
    }
};

fn accept(t: cap.Topology, in: cap.Input) !cap.Manifest {
    var d: cap.Diagnostic = .{};
    return cap.check(t, in, &d) catch |err| {
        std.debug.print("rejected: {s} at {s} ({d} > {d})\n", .{ @tagName(d.rule), d.path, d.used, d.limit });
        return err;
    };
}

fn expectRule(rule: cap.Rule, t: cap.Topology, in: cap.Input) !void {
    var d: cap.Diagnostic = .{};
    if (cap.check(t, in, &d)) |_| {
        std.debug.print("accepted, expected {s}\n", .{@tagName(rule)});
        return error.TestUnexpectedAcceptance;
    } else |err| {
        try testing.expectEqual(error.Rejected, err);
        try testing.expectEqual(rule, d.rule);
    }
}

fn manifestBytes(t: cap.Topology, in: cap.Input, buf: []u8) ![]const u8 {
    const m = try accept(t, in);
    var w: std.Io.Writer = .fixed(buf);
    try cap.write(&m, t, in, .{ .profile = "test", .microkit = "2.3.0", .sdfgen = "0.35.0", .affordances = &.{}, .control_pages = true, .pool_slots = 0 }, &w);
    return w.buffered();
}

fn prng() std.Random.DefaultPrng {
    return .init(testing.random_seed);
}

fn seedOnFailure() void {
    std.debug.print("seed={d}\n", .{testing.random_seed});
}

fn randomUsage(r: std.Random) cap.Usage {
    return .{
        .pds = r.uintLessThan(u64, 64),
        .children = r.uintLessThan(u64, 64),
        .memory_bytes = r.uintLessThan(u64, 1 << 40),
    };
}

test "the base fixture is accepted and counted" {
    const m = try accept(base, input(&.{}));
    // heap 64 MiB, dma 8 KiB, regs is MMIO. Stacks 8 KiB + 2 MiB + 8 KiB.
    try testing.expectEqual(64 * MiB + 0x2000, m.mr_bytes);
    try testing.expectEqual(0x1000, m.mmio_bytes);
    try testing.expectEqual(2 * MiB + 16 * KiB, m.stack_bytes);
    try testing.expectEqual(3 * 128 * KiB, m.kernel_bytes);
    try testing.expectEqual(3, m.base.pds);
    try testing.expectEqual(2, m.base.children);
    // root and beam keep the full-budget default, driver runs 100 of 400.
    try testing.expectEqual(2250, m.utilisation_permille);
}

test "add is a commutative monoid that fails on overflow" {
    errdefer seedOnFailure();
    var p = prng();
    const r = p.random();
    for (0..1000) |_| {
        const a = randomUsage(r);
        const b = randomUsage(r);
        const c = randomUsage(r);
        try testing.expectEqual(try (try a.add(b)).add(c), try a.add(try b.add(c)));
        try testing.expectEqual(try a.add(b), try b.add(a));
        try testing.expectEqual(a, try a.add(.zero));
        try testing.expectEqual(a, try cap.Usage.zero.add(a));
    }
    const max = std.math.maxInt(u64);
    try testing.expectError(error.Overflow, (cap.Usage{ .pds = max }).add(.{ .pds = 1 }));
    try testing.expectError(error.Overflow, (cap.Usage{ .children = max }).add(.{ .children = 1 }));
    try testing.expectError(error.Overflow, (cap.Usage{ .memory_bytes = max }).add(.{ .memory_bytes = 1 }));
}

test "fitting is downward closed" {
    errdefer seedOnFailure();
    var p = prng();
    const r = p.random();
    for (0..1000) |_| {
        const a = randomUsage(r);
        const b = randomUsage(r);
        const limit = randomUsage(r);
        if ((try a.add(b)).fits(limit)) {
            try testing.expect(a.fits(limit));
            try testing.expect(b.fits(limit));
        }
        // Each dimension alone decides.
        try testing.expect(!(cap.Usage{ .pds = limit.pds + 1 }).fits(limit));
        try testing.expect(!(cap.Usage{ .children = limit.children + 1 }).fits(limit));
        try testing.expect(!(cap.Usage{ .memory_bytes = limit.memory_bytes + 1 }).fits(limit));
    }
    // Removing an MR and its map, or a channel, from a fitting topology keeps it fitting.
    var less = Built.from(base);
    less.n_mrs -= 1;
    less.n_maps -= 1;
    less.n_channels -= 1;
    const before = try accept(base, input(&.{}));
    const after = try accept(less.topology(), input(&.{}));
    try testing.expect(after.base.memory_bytes <= before.base.memory_bytes);
}

fn delta(t: cap.Topology) !cap.Usage {
    const m = try accept(t, input(&.{}));
    const b = try accept(base, input(&.{}));
    return .{
        .pds = m.base.pds - b.base.pds,
        .children = m.base.children - b.base.children,
        .memory_bytes = m.base.memory_bytes - b.base.memory_bytes,
    };
}

fn addFragment(b: *Built, r: std.Random, tag: u8, names: *[8][16]u8) !void {
    const pd_name = try std.fmt.bufPrint(&names[0], "pd{c}", .{tag});
    const mr_name = try std.fmt.bufPrint(&names[1], "mr{c}", .{tag});
    const alias_name = try std.fmt.bufPrint(&names[2], "mmio{c}", .{tag});
    b.pd(.{
        .name = pd_name,
        .parent = "root",
        .child_id = child(if (tag == 'a') 1 else 2),
        .stack_size = 0x1000 * (1 + r.uintLessThan(u64, 64)),
    });
    b.mr(.{ .name = mr_name, .size = 1 + r.uintLessThan(u64, 8 * MiB), .page_size = if (r.boolean()) 0x1000 else 2 * MiB });
    b.mr(.{ .name = alias_name, .size = 0x1000, .paddr = 0x0a00_0000 + @as(u64, tag) * 0x1000 });
    b.map(.{ .pd = pd_name, .mr = mr_name });
    b.map(.{ .pd = "beam", .mr = mr_name });
}

test "usage is additive over fragments with disjoint names" {
    errdefer seedOnFailure();
    var p = prng();
    const r = p.random();
    for (0..200) |_| {
        var names_a: [8][16]u8 = undefined;
        var names_b: [8][16]u8 = undefined;
        const seed = r.int(u64);
        var ra = std.Random.DefaultPrng.init(seed);
        var rb = std.Random.DefaultPrng.init(seed +% 1);

        var with_a = Built.from(base);
        try addFragment(&with_a, ra.random(), 'a', &names_a);
        var with_b = Built.from(base);
        try addFragment(&with_b, rb.random(), 'b', &names_b);
        ra = .init(seed);
        rb = .init(seed +% 1);
        var with_both = Built.from(base);
        try addFragment(&with_both, ra.random(), 'a', &names_a);
        try addFragment(&with_both, rb.random(), 'b', &names_b);

        const da = try delta(with_a.topology());
        const db = try delta(with_b.topology());
        try testing.expectEqual(try da.add(db), try delta(with_both.topology()));
    }
}

test "a second map of an MR costs nothing" {
    var b = Built.from(base);
    b.map(.{ .pd = "driver", .mr = "heap" });
    const before = try accept(base, input(&.{}));
    const after = try accept(b.topology(), input(&.{}));
    try testing.expectEqual(before.base, after.base);
    try testing.expectEqual(before.aliases + 1, after.aliases);
}

test "MMIO is free and an MR costs whole pages" {
    const before = try accept(base, input(&.{}));
    const cases = [_]struct { mr: cap.Mr, cost: u64, mmio: u64 }{
        .{ .mr = .{ .name = "x", .size = 0x1001 }, .cost = 0x2000, .mmio = 0 },
        .{ .mr = .{ .name = "x", .size = 1, .page_size = 2 * MiB }, .cost = 2 * MiB, .mmio = 0 },
        .{ .mr = .{ .name = "x", .size = 0x1000, .paddr = 0x0800_0000 }, .cost = 0, .mmio = 0x1000 },
        .{ .mr = .{ .name = "x", .size = 0x1000, .paddr = 0xc000_0000 }, .cost = 0, .mmio = 0x1000 },
        .{ .mr = .{ .name = "x", .size = 0x1000, .paddr = 0x5000_0000 }, .cost = 0x1000, .mmio = 0 },
    };
    for (cases) |case| {
        var b = Built.from(base);
        b.mr(case.mr);
        const after = try accept(b.topology(), input(&.{}));
        try testing.expectEqual(before.base.memory_bytes + case.cost, after.base.memory_bytes);
        try testing.expectEqual(before.mmio_bytes + case.mmio, after.mmio_bytes);
    }
}

test "fixed RAM regions are contained and disjoint" {
    const cases = [_]struct { mr: cap.Mr, rule: cap.Rule }{
        // Straddles the bottom of RAM.
        .{ .mr = .{ .name = "x", .size = 0x2000, .paddr = 0x4000_0000 - 0x1000 }, .rule = .region_outside_ram },
        // Ends past paddr_top.
        .{ .mr = .{ .name = "x", .size = 0x2000, .paddr = 0xa000_0000 - 0x1000 }, .rule = .region_outside_ram },
        // Inside RAM but above paddr_top.
        .{ .mr = .{ .name = "x", .size = 0x1000, .paddr = 0xa000_0000 }, .rule = .region_outside_ram },
        // Overlaps dma.
        .{ .mr = .{ .name = "x", .size = 0x1000, .paddr = 0x9f00_1000 }, .rule = .region_overlap },
    };
    for (cases) |case| {
        var b = Built.from(base);
        b.mr(case.mr);
        try expectRule(case.rule, b.topology(), input(&.{}));
    }
    // Touching dma's end is not an overlap.
    var b = Built.from(base);
    b.mr(.{ .name = "x", .size = 0x1000, .paddr = 0x9f00_2000 });
    _ = try accept(b.topology(), input(&.{}));
}

test "the memory limit is inclusive" {
    const m = try accept(base, input(&.{}));
    const free = m.limit.memory_bytes - m.base.memory_bytes;
    var exact = Built.from(base);
    exact.mr(.{ .name = "fill", .size = free });
    _ = try accept(exact.topology(), input(&.{}));
    var over = Built.from(base);
    over.mr(.{ .name = "fill", .size = free + 0x1000 });
    try expectRule(.memory_overflow, over.topology(), input(&.{}));
}

test "a tier never borrows the headroom" {
    const m = try accept(base, input(&.{}));
    const free = m.limit.memory_bytes - m.base.memory_bytes;
    try testing.expectEqual(board.ram_size - policy.kernel_image_reserve - policy.headroom, m.limit.memory_bytes);
    const fits: [1]cap.Tier = .{.{ .name = "pool", .usage = .{ .memory_bytes = free } }};
    _ = try accept(base, input(&fits));
    // Within the headroom, but past what is left after it.
    const borrows: [1]cap.Tier = .{.{ .name = "pool", .usage = .{ .memory_bytes = free + policy.headroom / 2 } }};
    try expectRule(.memory_overflow, base, input(&borrows));
}

test "id collisions, range and reserved blocks are rejected" {
    const Case = struct { rule: cap.Rule, edit: *const fn (*Built) void };
    const cases = [_]Case{
        .{ .rule = .duplicate_id, .edit = struct {
            fn f(b: *Built) void {
                b.channel(.{ .a = .{ .pd = "beam", .id = ch(1) }, .b = .{ .pd = "root", .id = ch(2) } });
            }
        }.f },
        .{ .rule = .duplicate_id, .edit = struct {
            fn f(b: *Built) void {
                b.irq(.{ .pd = "driver", .id = ch(1) });
            }
        }.f },
        .{ .rule = .duplicate_id, .edit = struct {
            fn f(b: *Built) void {
                b.pd(.{ .name = "twin", .parent = "root", .child_id = child(5) });
            }
        }.f },
        .{ .rule = .id_range, .edit = struct {
            fn f(b: *Built) void {
                b.channel(.{ .a = .{ .pd = "driver", .id = ch(62) }, .b = .{ .pd = "root", .id = ch(3) } });
            }
        }.f },
        .{ .rule = .id_range, .edit = struct {
            fn f(b: *Built) void {
                b.pd(.{ .name = "far", .parent = "root", .child_id = child(62) });
            }
        }.f },
        .{ .rule = .reserved_id, .edit = struct {
            fn f(b: *Built) void {
                b.pd(.{ .name = "slot", .parent = "root", .child_id = child(6) });
            }
        }.f },
        .{ .rule = .reserved_id, .edit = struct {
            fn f(b: *Built) void {
                b.pd(.{ .name = "slot", .parent = "root", .child_id = child(21) });
            }
        }.f },
        .{ .rule = .reserved_id, .edit = struct {
            fn f(b: *Built) void {
                b.channel(.{ .a = .{ .pd = "beam", .id = ch(6) }, .b = .{ .pd = "driver", .id = ch(2) } });
            }
        }.f },
        .{ .rule = .reserved_id, .edit = struct {
            fn f(b: *Built) void {
                b.irq(.{ .pd = "beam", .id = ch(21) });
            }
        }.f },
        // The control id belongs to Root alone.
        .{ .rule = .reserved_id, .edit = struct {
            fn f(b: *Built) void {
                b.channels[0].b.pd = "driver";
            }
        }.f },
        .{ .rule = .missing_child_id, .edit = struct {
            fn f(b: *Built) void {
                b.pd(.{ .name = "orphan", .parent = "root" });
            }
        }.f },
    };
    for (cases) |case| {
        var b = Built.from(base);
        case.edit(&b);
        try expectRule(case.rule, b.topology(), input(&.{}));
    }
    // Just outside the reserved blocks is free.
    var b = Built.from(base);
    b.pd(.{ .name = "slot", .parent = "root", .child_id = child(22) });
    b.channel(.{ .a = .{ .pd = "beam", .id = ch(22) }, .b = .{ .pd = "driver", .id = ch(2) } });
    _ = try accept(b.topology(), input(&.{}));
}

test "base plus reserved PDs may reach 63 and no further" {
    const at: [1]cap.Tier = .{.{ .name = "pool", .usage = .{ .pds = cap.max_pds - base_pds.len } }};
    _ = try accept(base, input(&at));
    const past: [1]cap.Tier = .{.{ .name = "pool", .usage = .{ .pds = cap.max_pds - base_pds.len + 1 } }};
    try expectRule(.pd_limit, base, input(&past));
    const children: [1]cap.Tier = .{.{ .name = "pool", .usage = .{ .children = cap.id_count - 1 } }};
    try expectRule(.child_limit, base, input(&children));
}

test "budgets are checked after Microkit's defaults" {
    var over = Built.from(base);
    over.pds[2].budget = 500;
    over.pds[2].period = 400;
    try expectRule(.invalid_budget, over.topology(), input(&.{}));
    var zero = Built.from(base);
    zero.pds[2].budget = 0;
    try expectRule(.invalid_budget, zero.topology(), input(&.{}));
    // An omitted period equals the budget, a full share.
    var omitted = Built.from(base);
    omitted.pds[2].period = null;
    const m = try accept(omitted.topology(), input(&.{}));
    try testing.expectEqual(3000, m.utilisation_permille);
    var stack = Built.from(base);
    stack.pds[1].stack_size = 0x1800;
    try expectRule(.invalid_stack, stack.topology(), input(&.{}));
    stack.pds[1].stack_size = 32 * MiB;
    try expectRule(.invalid_stack, stack.topology(), input(&.{}));
}

test "what the model does not count is refused" {
    var vm = Built.from(base);
    vm.unmodelled = &.{.{ .kind = .virtual_machine, .pd = "beam" }};
    try expectRule(.unmodelled, vm.topology(), input(&.{}));
    var cpu = Built.from(base);
    cpu.pds[1].cpu = 1;
    try expectRule(.unsupported_cpu, cpu.topology(), input(&.{}));
    var two = input(&.{});
    two.cpus = 2;
    try expectRule(.unsupported_cpu, base, two);
}

test "the manifest does not depend on declaration order" {
    errdefer seedOnFailure();
    var p = prng();
    const r = p.random();
    var expected_buf: [16 * KiB]u8 = undefined;
    const expected = try manifestBytes(base, input(&.{}), &expected_buf);
    for (0..100) |_| {
        var b = Built.from(base);
        r.shuffle(cap.Pd, b.pds[0..b.n_pds]);
        r.shuffle(cap.Mr, b.mrs[0..b.n_mrs]);
        r.shuffle(cap.Map, b.maps[0..b.n_maps]);
        r.shuffle(cap.Channel, b.channels[0..b.n_channels]);
        var buf: [16 * KiB]u8 = undefined;
        try testing.expectEqualStrings(expected, try manifestBytes(b.topology(), input(&.{}), &buf));
    }
}

test "an empty topology is not a pass" {
    try expectRule(.empty_topology, .{ .pds = &.{}, .mrs = &base_mrs, .maps = &.{}, .channels = &.{}, .irqs = &.{} }, input(&.{}));
    try expectRule(.empty_topology, .{ .pds = &base_pds, .mrs = &.{}, .maps = &.{}, .channels = &.{}, .irqs = &.{} }, input(&.{}));
    const lone = [_]cap.Pd{.{ .name = "root" }};
    try expectRule(.empty_topology, .{ .pds = &lone, .mrs = &base_mrs, .maps = &.{}, .channels = &.{}, .irqs = &.{} }, input(&.{}));
}

test "names are unique and references resolve" {
    var dup = Built.from(base);
    dup.pd(.{ .name = "beam", .parent = "root", .child_id = child(3) });
    try expectRule(.duplicate_name, dup.topology(), input(&.{}));
    var dangling = Built.from(base);
    dangling.map(.{ .pd = "beam", .mr = "missing" });
    try expectRule(.dangling_reference, dangling.topology(), input(&.{}));
    var parent = Built.from(base);
    parent.pd(.{ .name = "lost", .parent = "nobody", .child_id = child(3) });
    try expectRule(.dangling_reference, parent.topology(), input(&.{}));
}

/// worker0 .. worker3, each a Root child at 6 + k with a beam channel at 6 + k.
const slot_names = blk: {
    var names: [4][]const u8 = undefined;
    for (&names, 0..) |*name, k| name.* = std.fmt.comptimePrint("worker{d}", .{k});
    break :blk names;
};

const pool_reservations = [_]cap.Reservation{
    .{ .label = "pool children", .pd = "root", .space = .child, .first = 6, .count = 4, .owner = .{ .indexed = "worker" } },
    .{ .label = "pool channels", .pd = "beam", .space = .channel, .first = 6, .count = 4, .owner = .{ .indexed = "worker" } },
    .{ .label = "beam control", .pd = "beam", .space = .channel, .first = 53, .count = 1, .owner = .{ .peer = "root" } },
};

/// The base plus four slots, slot k at Root child child_ids[k] and beam
/// channel channel_ids[k], each running budgets[k] of 4000 us.
fn pooled(child_ids: [4]u8, channel_ids: [4]u8, budgets: [4]u64) Built {
    var b = Built.from(base);
    for (slot_names, child_ids, channel_ids, budgets) |name, c, id, budget| {
        b.pd(.{ .name = name, .parent = "root", .child_id = child(c), .budget = budget, .period = 4000 });
        b.channel(.{ .a = .{ .pd = "beam", .id = ch(id) }, .b = .{ .pd = name, .id = ch(0) } });
    }
    return b;
}

fn poolInput(groups: []const cap.CpuGroup) cap.Input {
    var in = input(&.{});
    in.reservations = &pool_reservations;
    in.cpu_groups = groups;
    return in;
}

const in_order = [4]u8{ 6, 7, 8, 9 };
const cheap = [4]u64{ 100, 100, 100, 100 };

test "an indexed block binds each id to its slot's name" {
    _ = try accept(pooled(in_order, in_order, cheap).topology(), poolInput(&.{}));

    // Two slots swapped in Root's child space: each name holds the other's id.
    try expectRule(.reserved_id, pooled(.{ 7, 6, 8, 9 }, in_order, cheap).topology(), poolInput(&.{}));
    // The same swap in beam_server's channel space.
    try expectRule(.reserved_id, pooled(in_order, .{ 6, 7, 9, 8 }, cheap).topology(), poolInput(&.{}));

    // A PD that is not a slot inside the child block.
    var stranger = pooled(in_order, in_order, cheap);
    stranger.pds[stranger.n_pds - 1].name = "crasher";
    stranger.channels[stranger.n_channels - 1].b.pd = "crasher";
    try expectRule(.reserved_id, stranger.topology(), poolInput(&.{}));

    // Names are matched exactly: a leading zero or a suffix is not slot k.
    try testing.expectEqual(@as(?u8, 3), cap.indexedName("worker", "worker3"));
    try testing.expectEqual(@as(?u8, 12), cap.indexedName("worker", "worker12"));
    for ([_][]const u8{ "worker", "worker03", "worker3a", "workers3", "worker256", "Worker3", "worker-1" }) |name| {
        try testing.expectEqual(@as(?u8, null), cap.indexedName("worker", name));
    }
    try testing.expect(cap.Owner.admits(.{ .indexed = "worker" }, "worker0", 0));
    try testing.expect(!cap.Owner.admits(.{ .indexed = "worker" }, null, 0));
    try testing.expect(!cap.Owner.admits(.none, "worker0", 0));
}

test "a CPU group is bounded, inclusive, and counts every member" {
    // 4 x 100/4000 = 4 x 25 permille.
    const exact = [_]cap.CpuGroup{.{ .label = "pool", .prefix = "worker", .count = 4, .max_permille = 100 }};
    _ = try accept(pooled(in_order, in_order, cheap).topology(), poolInput(&exact));

    // One microsecond more on one slot rounds that slot up to 26 permille.
    try expectRule(.cpu_group, pooled(in_order, in_order, .{ 101, 100, 100, 100 }).topology(), poolInput(&exact));

    // A missing slot is not a cheaper pool.
    var missing = pooled(in_order, in_order, cheap);
    missing.n_pds -= 1;
    missing.n_channels -= 1;
    try expectRule(.cpu_group, missing.topology(), poolInput(&exact));

    // A slot past the group's count, and a group no PD limit could hold.
    const short = [_]cap.CpuGroup{.{ .label = "pool", .prefix = "worker", .count = 3, .max_permille = 1000 }};
    try expectRule(.cpu_group, pooled(in_order, in_order, cheap).topology(), poolInput(&short));
    const huge = [_]cap.CpuGroup{.{ .label = "pool", .prefix = "worker", .count = 64, .max_permille = 1000 }};
    try expectRule(.cpu_group, pooled(in_order, in_order, cheap).topology(), poolInput(&huge));

    // The whole-image utilisation stays a report: the group bounds only its members.
    const m = try accept(pooled(in_order, in_order, cheap).topology(), poolInput(&exact));
    try testing.expectEqual(2250 + 100, m.utilisation_permille);
}
