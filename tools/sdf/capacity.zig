//! Capacity of one generated topology, checked before gen-sdf writes anything.
//!
//! Pure: no sdfgen, no files, no allocation. topology/extract.zig turns
//! sdfgen's SystemDescription into a Topology, system.zig passes the board, the
//! policy, the reserved tiers and the reserved id blocks, and check() returns a
//! Manifest or error.Rejected with a Diagnostic naming the rule. Every array is
//! bounded by Microkit's own limits (63 PDs, 62 ids per PD), so the check needs
//! no allocator and cannot fail half way through building its answer.
//!
//! Resource use is a Usage vector: PDs, Root children and memory bytes. zero is
//! its identity, add is associative and commutative and fails on overflow, and
//! fits is a pointwise <=. Memory inside one topology is not a sum over its
//! fragments but the size of a set of MRs: a second map of one MR costs
//! nothing, so Usage is built from a whole Topology and never added across
//! fragments that share an MR.
//!
//! The board's RAM is carved in a fixed order: the kernel and image reserve,
//! the preserved headroom, the reserved tiers, then the base. The first two
//! shrink the limit and the tiers add to the use, each computed on its own, so
//! no tier can borrow the headroom.
//!
//! What a topology costs:
//! - an MR with no paddr, or a paddr inside RAM, costs its size rounded up to
//!   its page size, once however many maps alias it
//! - an MR whose paddr lies wholly outside RAM is MMIO and costs nothing
//! - a fixed-address RAM MR must lie inside [ram_base, paddr_top) and must not
//!   overlap another one
//! - each PD costs its stack and policy.pd_kernel_bytes of kernel objects
//!   (TCB, scheduling context, CNodes, VSpace, IPC buffer, page tables)
//! Physical fragmentation from large-page alignment is not modelled. The
//! headroom covers it, and Microkit's capDL simulation at image build stays the
//! final fit check: this model must accept nothing that tool rejects.
//!
//! Microkit defaults are filled in before any rule is applied: budget 1000 us,
//! period equal to the budget, stack 8 KiB, CPU 0. Utilisation is reported as a
//! sum of ceil(budget * 1000 / period), never bounded as a whole: most PDs keep
//! the full-budget default, so the sum is far above 1000 by design and priority
//! decides who runs. A CPU group is the exception: the worker pool runs above
//! beam_server, so its summed share has a bound, or a busy pool would starve
//! the controller that has to stop it.
//!
//! Laws (capacity_test.zig), each killed by the planted defect beside it:
//! - add is associative and commutative with identity zero, and overflow
//!   is an error on every dimension (add saturates)
//! - if a.add(b) fits then a fits, and removing a PD, MR or channel from a
//!   fitting topology keeps it fitting (fits compares the wrong field)
//! - for fragments with disjoint MR names, usage(A + B) equals
//!   usage(A).add(usage(B)) (memory counted per map)
//! - a second map of an MR leaves memory unchanged and adds one alias
//!   (bytes summed per map)
//! - MMIO costs nothing and an MR costs its size rounded up to its page
//!   (MMIO counted, rounding skipped)
//! - a fixed RAM MR outside [ram_base, paddr_top), or overlapping another,
//!   is rejected (containment dropped)
//! - a topology exactly at the memory limit is accepted and one page more
//!   is memory_overflow (< for <=)
//! - a tier that fits only inside the headroom is rejected (tier taken
//!   from the headroom)
//! - a duplicate channel id, a duplicate child id, id 62 and an id in each
//!   reserved block are rejected with their rule (reserved blocks skipped)
//! - base plus reserved PDs equal to 63 is accepted and 64 is rejected
//!   (reserved PDs ignored)
//! - budget above period or zero is rejected, and an omitted period equals
//!   the budget (defaults not filled)
//! - an unmodelled feature, or a CPU at or above the core count, is
//!   rejected (unmodelled features ignored)
//! - permuting PDs, MRs, maps and channels gives the same manifest bytes
//!   (insertion-order output)
//! - a topology with no PD, no MR or no Root child is rejected (empty
//!   accepted)
//! - U8 inside an indexed block, id first + k is held only by prefix ++ "k":
//!   another PD, or slot j at id first + k with j != k, is reserved_id
//!   (ownership by prefix alone)
//! - a CPU group exactly at its bound is accepted, one permille more is
//!   cpu_group, and a missing member is cpu_group (missing member counted as
//!   free)

const std = @import("std");

/// Microkit's id spaces. Child ids index a parent's TCB caps and channel ids
/// its notification and endpoint caps, so the two never mix. IRQs share the
/// channel space.
pub const ChildId = enum(u8) { _ };
pub const ChannelId = enum(u8) { _ };

pub const max_pds = 63;
pub const max_mrs = 512;
pub const id_count = 62;

pub const Usage = struct {
    pds: u64 = 0,
    children: u64 = 0,
    memory_bytes: u64 = 0,

    pub const zero: Usage = .{};

    pub fn add(a: Usage, b: Usage) error{Overflow}!Usage {
        return .{
            .pds = try std.math.add(u64, a.pds, b.pds),
            .children = try std.math.add(u64, a.children, b.children),
            .memory_bytes = try std.math.add(u64, a.memory_bytes, b.memory_bytes),
        };
    }

    pub fn fits(a: Usage, limit: Usage) bool {
        return a.pds <= limit.pds and a.children <= limit.children and
            a.memory_bytes <= limit.memory_bytes;
    }
};

pub const Pd = struct {
    name: []const u8,
    parent: ?[]const u8 = null,
    child_id: ?ChildId = null,
    stack_size: ?u64 = null,
    budget: ?u64 = null,
    period: ?u64 = null,
    cpu: ?u8 = null,
};

pub const Mr = struct {
    name: []const u8,
    size: u64,
    page_size: u64 = 0x1000,
    paddr: ?u64 = null,
};

pub const Map = struct { pd: []const u8, mr: []const u8 };
pub const End = struct { pd: []const u8, id: ChannelId };
pub const Channel = struct { a: End, b: End };
pub const Irq = struct { pd: []const u8, id: ChannelId };

/// A feature the model does not count. extract records it rather than dropping
/// it, and check refuses the topology.
pub const Unmodelled = struct {
    kind: enum { virtual_machine, ioport, arm_smc },
    pd: []const u8,
};

pub const Topology = struct {
    pds: []const Pd,
    mrs: []const Mr,
    maps: []const Map,
    channels: []const Channel,
    irqs: []const Irq,
    unmodelled: []const Unmodelled = &.{},
};

pub const Board = struct {
    name: []const u8,
    ram_base: u64,
    ram_size: u64,
    paddr_top: u64,
    cores: u8,
};

pub const Policy = struct {
    kernel_image_reserve: u64,
    headroom: u64,
    pd_kernel_bytes: u64,
    default_stack: u64 = 0x2000,
    min_stack: u64 = 0x1000,
    max_stack: u64 = 0x1000000,
    default_budget: u64 = 1000,
};

/// A future occupant's share, from the system ABI rather than the SDF.
pub const Tier = struct { name: []const u8, usage: Usage };

pub const Space = enum { child, channel };

/// Who may hold an id inside a reserved block.
pub const Owner = union(enum) {
    /// Nothing may hold one yet.
    none,
    /// Only this peer (channel) or child.
    peer: []const u8,
    /// Id first + k only by the PD named prefix ++ "k" (k in decimal, no
    /// leading zero), so a slot's id and its name cannot drift apart.
    indexed: []const u8,

    /// True when `holder`, at offset k inside the block, is this owner.
    pub fn admits(owner: Owner, holder: ?[]const u8, k: u8) bool {
        const name = holder orelse return false;
        return switch (owner) {
            .none => false,
            .peer => |peer| std.mem.eql(u8, peer, name),
            .indexed => |prefix| indexedName(prefix, name) == k,
        };
    }
};

/// k when name is prefix ++ the decimal of k with no leading zero, else null.
pub fn indexedName(prefix: []const u8, name: []const u8) ?u8 {
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const digits = name[prefix.len..];
    if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u8, digits, 10) catch null;
}

/// Ids in [first, first + count) of one PD's space, held only by `owner`.
pub const Reservation = struct {
    label: []const u8,
    pd: []const u8,
    space: Space,
    first: u8,
    count: u8,
    owner: Owner = .none,
};

/// A set of PDs whose summed budget over period must stay at or below
/// max_permille of one core: the PDs named prefix ++ "k" for k < count. Every
/// member must exist, so a missing slot cannot pass for a cheaper pool.
pub const CpuGroup = struct {
    label: []const u8,
    prefix: []const u8,
    count: u8,
    max_permille: u64,
};

pub const Input = struct {
    root: []const u8,
    board: Board,
    policy: Policy,
    cpus: u8,
    tiers: []const Tier,
    reservations: []const Reservation,
    cpu_groups: []const CpuGroup = &.{},
};

pub const Rule = enum {
    empty_topology,
    unmodelled,
    duplicate_name,
    dangling_reference,
    unsupported_cpu,
    invalid_budget,
    invalid_stack,
    invalid_region,
    region_outside_ram,
    region_overlap,
    missing_child_id,
    id_range,
    duplicate_id,
    reserved_id,
    cpu_group,
    pd_limit,
    child_limit,
    memory_overflow,
    arithmetic_overflow,
};

pub const Diagnostic = struct {
    rule: Rule = .empty_topology,
    path: []const u8 = "",
    used: u64 = 0,
    limit: u64 = 0,
};

pub const Manifest = struct {
    base: Usage,
    reserved: Usage,
    limit: Usage,
    mr_bytes: u64,
    mmio_bytes: u64,
    stack_bytes: u64,
    kernel_bytes: u64,
    aliases: u64,
    utilisation_permille: u64,
    /// Bit i of pd_ids[p] is set when id i is in use in topology.pds[p]'s
    /// channel space. root_children is the same for Root's child space.
    pd_ids: [max_pds]u64,
    root_children: u64,
};

fn reject(d: *Diagnostic, rule: Rule, path: []const u8, used: u64, limit: u64) error{Rejected} {
    d.* = .{ .rule = rule, .path = path, .used = used, .limit = limit };
    return error.Rejected;
}

fn indexOf(comptime T: type, items: []const T, name: []const u8) ?usize {
    for (items, 0..) |item, i| {
        if (std.mem.eql(u8, item.name, name)) return i;
    }
    return null;
}

fn pdIndex(t: Topology, name: []const u8, d: *Diagnostic) error{Rejected}!usize {
    return indexOf(Pd, t.pds, name) orelse reject(d, .dangling_reference, name, 0, 0);
}

fn overlaps(a_start: u64, a_size: u64, b_start: u64, b_size: u64) bool {
    // Sizes are checked nonzero and ends checked not to wrap before this runs.
    return a_start < b_start + b_size and b_start < a_start + a_size;
}

fn sum(d: *Diagnostic, path: []const u8, a: u64, b: u64) error{Rejected}!u64 {
    return std.math.add(u64, a, b) catch reject(d, .arithmetic_overflow, path, a, b);
}

/// The memory limit is RAM less the kernel and image reserve and the headroom.
pub fn limitOf(in: Input, d: *Diagnostic) error{Rejected}!Usage {
    const carved = try sum(d, "policy", in.policy.kernel_image_reserve, in.policy.headroom);
    if (carved > in.board.ram_size) return reject(d, .memory_overflow, "policy", carved, in.board.ram_size);
    return .{ .pds = max_pds, .children = id_count, .memory_bytes = in.board.ram_size - carved };
}

const Ids = struct {
    mask: u64 = 0,

    fn claim(self: *Ids, d: *Diagnostic, path: []const u8, id: u8) error{Rejected}!void {
        if (id >= id_count) return reject(d, .id_range, path, id, id_count);
        const bit = @as(u64, 1) << @intCast(id);
        if (self.mask & bit != 0) return reject(d, .duplicate_id, path, id, id_count);
        self.mask |= bit;
    }
};

fn checkReserved(in: Input, d: *Diagnostic, pd: []const u8, space: Space, id: u8, peer: ?[]const u8) error{Rejected}!void {
    for (in.reservations) |r| {
        if (r.space != space or !std.mem.eql(u8, r.pd, pd)) continue;
        if (id < r.first or id - r.first >= r.count) continue;
        if (!r.owner.admits(peer, id - r.first)) return reject(d, .reserved_id, r.label, id, r.first);
    }
}

/// One PD's claim on a core in permille, ceil(budget * 1000 / period), with
/// Microkit's defaults filled in.
fn permilleOf(pd: Pd, policy: Policy, d: *Diagnostic) error{Rejected}!u64 {
    const budget = pd.budget orelse policy.default_budget;
    const period = pd.period orelse budget;
    if (budget == 0 or budget > period) return reject(d, .invalid_budget, pd.name, budget, period);
    const scaled = std.math.mul(u64, budget, 1000) catch
        return reject(d, .arithmetic_overflow, pd.name, budget, 1000);
    // divCeil fails only on a zero divisor, and period >= budget > 0 here.
    return std.math.divCeil(u64, scaled, period) catch unreachable;
}

/// Sums each group's members and holds the sum to its bound. A member that is
/// missing is rejected rather than counted as free.
fn checkCpuGroups(t: Topology, in: Input, d: *Diagnostic) error{Rejected}!void {
    for (in.cpu_groups) |group| {
        // Members are PDs, so a group never exceeds the PD limit, and the
        // membership bits below fit one u64.
        if (group.count == 0 or group.count > max_pds) return reject(d, .cpu_group, group.label, group.count, max_pds);
        var seen: u64 = 0;
        var total: u64 = 0;
        for (t.pds) |pd| {
            const k = indexedName(group.prefix, pd.name) orelse continue;
            if (k >= group.count) return reject(d, .cpu_group, pd.name, k, group.count);
            seen |= @as(u64, 1) << @intCast(k);
            total = try sum(d, group.label, total, try permilleOf(pd, in.policy, d));
        }
        if (@popCount(seen) != group.count) return reject(d, .cpu_group, group.label, @popCount(seen), group.count);
        if (total > group.max_permille) return reject(d, .cpu_group, group.label, total, group.max_permille);
    }
}

pub fn check(t: Topology, in: Input, d: *Diagnostic) error{Rejected}!Manifest {
    d.* = .{};
    if (t.pds.len == 0) return reject(d, .empty_topology, "pds", 0, 1);
    if (t.mrs.len == 0) return reject(d, .empty_topology, "mrs", 0, 1);
    if (t.unmodelled.len != 0) return reject(d, .unmodelled, t.unmodelled[0].pd, t.unmodelled.len, 0);
    if (t.pds.len > max_pds) return reject(d, .pd_limit, "pds", t.pds.len, max_pds);
    if (t.mrs.len > max_mrs) return reject(d, .invalid_region, "mrs", t.mrs.len, max_mrs);
    if (in.cpus == 0 or in.cpus > in.board.cores) return reject(d, .unsupported_cpu, "cpus", in.cpus, in.board.cores);

    for (t.pds, 0..) |pd, i| {
        if (indexOf(Pd, t.pds[0..i], pd.name) != null) return reject(d, .duplicate_name, pd.name, 0, 0);
    }
    for (t.mrs, 0..) |mr, i| {
        if (indexOf(Mr, t.mrs[0..i], mr.name) != null) return reject(d, .duplicate_name, mr.name, 0, 0);
    }
    const root = indexOf(Pd, t.pds, in.root) orelse return reject(d, .dangling_reference, in.root, 0, 0);

    var m: Manifest = .{
        .base = .zero,
        .reserved = .zero,
        .limit = try limitOf(in, d),
        .mr_bytes = 0,
        .mmio_bytes = 0,
        .stack_bytes = 0,
        .kernel_bytes = 0,
        .aliases = 0,
        .utilisation_permille = 0,
        .pd_ids = @splat(0),
        .root_children = 0,
    };

    // Scheduling, stacks and the child tree, with Microkit's defaults.
    var children: [max_pds]Ids = @splat(.{});
    for (t.pds) |pd| {
        const cpu = pd.cpu orelse 0;
        if (cpu >= in.cpus) return reject(d, .unsupported_cpu, pd.name, cpu, in.cpus);
        m.utilisation_permille = try sum(d, pd.name, m.utilisation_permille, try permilleOf(pd, in.policy, d));

        const stack = pd.stack_size orelse in.policy.default_stack;
        if (stack < in.policy.min_stack or stack > in.policy.max_stack or stack % 0x1000 != 0)
            return reject(d, .invalid_stack, pd.name, stack, in.policy.max_stack);
        m.stack_bytes = try sum(d, pd.name, m.stack_bytes, stack);
        m.kernel_bytes = try sum(d, pd.name, m.kernel_bytes, in.policy.pd_kernel_bytes);

        if (pd.parent) |parent_name| {
            const parent = try pdIndex(t, parent_name, d);
            const id = pd.child_id orelse return reject(d, .missing_child_id, pd.name, 0, 0);
            try children[parent].claim(d, pd.name, @intFromEnum(id));
            try checkReserved(in, d, parent_name, .child, @intFromEnum(id), pd.name);
        }
    }
    m.root_children = children[root].mask;
    if (m.root_children == 0) return reject(d, .empty_topology, in.root, 0, 1);
    try checkCpuGroups(t, in, d);

    // Channel and IRQ ids share each PD's channel space.
    var ids: [max_pds]Ids = @splat(.{});
    for (t.channels) |ch| {
        const a = try pdIndex(t, ch.a.pd, d);
        const b = try pdIndex(t, ch.b.pd, d);
        try ids[a].claim(d, ch.a.pd, @intFromEnum(ch.a.id));
        try ids[b].claim(d, ch.b.pd, @intFromEnum(ch.b.id));
        try checkReserved(in, d, ch.a.pd, .channel, @intFromEnum(ch.a.id), ch.b.pd);
        try checkReserved(in, d, ch.b.pd, .channel, @intFromEnum(ch.b.id), ch.a.pd);
    }
    for (t.irqs) |irq| {
        const p = try pdIndex(t, irq.pd, d);
        try ids[p].claim(d, irq.pd, @intFromEnum(irq.id));
        try checkReserved(in, d, irq.pd, .channel, @intFromEnum(irq.id), null);
    }
    for (ids, 0..) |pd_ids, i| m.pd_ids[i] = pd_ids.mask;

    // Memory: each MR once, MMIO free, fixed RAM contained and disjoint.
    const ram_end = try sum(d, "board", in.board.ram_base, in.board.ram_size);
    if (in.board.paddr_top < in.board.ram_base or in.board.paddr_top > ram_end)
        return reject(d, .region_outside_ram, "board.paddr_top", in.board.paddr_top, ram_end);
    for (t.mrs, 0..) |mr, i| {
        if (mr.size == 0 or !std.math.isPowerOfTwo(mr.page_size) or mr.page_size < 0x1000)
            return reject(d, .invalid_region, mr.name, mr.size, mr.page_size);
        const bytes = std.mem.alignForward(u64, mr.size, mr.page_size);
        if (bytes < mr.size) return reject(d, .arithmetic_overflow, mr.name, mr.size, mr.page_size);
        if (mr.paddr) |paddr| {
            const end = try sum(d, mr.name, paddr, bytes);
            if (end <= in.board.ram_base or paddr >= ram_end) {
                m.mmio_bytes = try sum(d, mr.name, m.mmio_bytes, bytes);
                continue;
            }
            if (paddr < in.board.ram_base or end > in.board.paddr_top)
                return reject(d, .region_outside_ram, mr.name, paddr, in.board.paddr_top);
            for (t.mrs[0..i]) |earlier| {
                const other = earlier.paddr orelse continue;
                const other_bytes = std.mem.alignForward(u64, earlier.size, earlier.page_size);
                if (overlaps(paddr, bytes, other, other_bytes))
                    return reject(d, .region_overlap, mr.name, paddr, other);
            }
        }
        m.mr_bytes = try sum(d, mr.name, m.mr_bytes, bytes);
    }
    for (t.maps) |map| {
        _ = try pdIndex(t, map.pd, d);
        _ = indexOf(Mr, t.mrs, map.mr) orelse return reject(d, .dangling_reference, map.mr, 0, 0);
    }
    for (t.mrs) |mr| {
        var count: u64 = 0;
        for (t.maps) |map| {
            if (std.mem.eql(u8, map.mr, mr.name)) count += 1;
        }
        if (count > 1) m.aliases += count - 1;
    }

    var memory = try sum(d, "memory", m.mr_bytes, m.stack_bytes);
    memory = try sum(d, "memory", memory, m.kernel_bytes);
    m.base = .{ .pds = t.pds.len, .children = @popCount(m.root_children), .memory_bytes = memory };
    for (in.tiers) |tier| {
        m.reserved = m.reserved.add(tier.usage) catch return reject(d, .arithmetic_overflow, tier.name, 0, 0);
    }
    const total = m.base.add(m.reserved) catch return reject(d, .arithmetic_overflow, "reserved", 0, 0);
    if (total.pds > m.limit.pds) return reject(d, .pd_limit, "pds", total.pds, m.limit.pds);
    if (total.children > m.limit.children) return reject(d, .child_limit, in.root, total.children, m.limit.children);
    if (total.memory_bytes > m.limit.memory_bytes)
        return reject(d, .memory_overflow, "memory", total.memory_bytes, m.limit.memory_bytes);
    std.debug.assert(total.fits(m.limit));
    return m;
}

/// What the manifest names besides the numbers.
pub const Meta = struct {
    profile: []const u8,
    microkit: []const u8,
    sdfgen: []const u8,
    /// The test affordances the profile adds, by name.
    affordances: []const []const u8,
    control_pages: bool,
    /// The worker slots the topology declares as PDs, 0 while they are a
    /// reserved tier.
    pool_slots: u8,
};

fn lessByName(comptime T: type) fn ([]const T, u16, u16) bool {
    return struct {
        fn less(items: []const T, a: u16, b: u16) bool {
            return std.mem.order(u8, items[a].name, items[b].name) == .lt;
        }
    }.less;
}

const WriteError = std.Io.Writer.Error;

fn writeUsage(s: *std.json.Stringify, u: Usage) WriteError!void {
    try s.beginObject();
    try s.objectField("pds");
    try s.write(u.pds);
    try s.objectField("children");
    try s.write(u.children);
    try s.objectField("memory_bytes");
    try s.write(u.memory_bytes);
    try s.endObject();
}

fn writeIds(s: *std.json.Stringify, mask: u64) WriteError!void {
    try s.beginArray();
    for (0..id_count) |i| {
        if (mask & (@as(u64, 1) << @intCast(i)) != 0) try s.write(i);
    }
    try s.endArray();
}

/// Writes the manifest as JSON: fixed key order, PDs and MRs sorted by name,
/// integers only, nothing from the environment. m must come from check(t, in).
/// Every string is borrowed from t, in and meta for the call only. The caller
/// flushes w.
pub fn write(m: *const Manifest, t: Topology, in: Input, meta: Meta, w: *std.Io.Writer) WriteError!void {
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try s.beginObject();
    try s.objectField("profile");
    try s.write(meta.profile);
    try s.objectField("microkit");
    try s.write(meta.microkit);
    try s.objectField("sdfgen");
    try s.write(meta.sdfgen);
    try s.objectField("cpus");
    try s.write(in.cpus);
    try s.objectField("affordances");
    try s.beginArray();
    for (meta.affordances) |name| try s.write(name);
    try s.endArray();
    try s.objectField("control_pages");
    try s.write(meta.control_pages);
    try s.objectField("pool_slots");
    try s.write(meta.pool_slots);

    try s.objectField("board");
    try s.beginObject();
    try s.objectField("name");
    try s.write(in.board.name);
    try s.objectField("ram_base");
    try s.write(in.board.ram_base);
    try s.objectField("ram_size");
    try s.write(in.board.ram_size);
    try s.objectField("paddr_top");
    try s.write(in.board.paddr_top);
    try s.objectField("cores");
    try s.write(in.board.cores);
    try s.endObject();

    try s.objectField("base");
    try writeUsage(&s, m.base);
    try s.objectField("reserved");
    try writeUsage(&s, m.reserved);
    try s.objectField("limit");
    try writeUsage(&s, m.limit);
    // check() already formed this sum and returned m only when it fit.
    const total = m.base.add(m.reserved) catch unreachable;
    try s.objectField("free");
    try writeUsage(&s, .{
        .pds = m.limit.pds - total.pds,
        .children = m.limit.children - total.children,
        .memory_bytes = m.limit.memory_bytes - total.memory_bytes,
    });

    try s.objectField("memory");
    try s.beginObject();
    inline for (.{ "mr_bytes", "mmio_bytes", "stack_bytes", "kernel_bytes", "aliases" }) |field| {
        try s.objectField(field);
        try s.write(@field(m, field));
    }
    try s.objectField("kernel_image_reserve");
    try s.write(in.policy.kernel_image_reserve);
    try s.objectField("headroom");
    try s.write(in.policy.headroom);
    try s.objectField("pd_kernel_bytes");
    try s.write(in.policy.pd_kernel_bytes);
    try s.endObject();

    try s.objectField("utilisation_permille");
    try s.write(m.utilisation_permille);

    try s.objectField("tiers");
    try s.beginArray();
    for (in.tiers) |tier| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(tier.name);
        try s.objectField("usage");
        try writeUsage(&s, tier.usage);
        try s.endObject();
    }
    try s.endArray();

    try s.objectField("root_children");
    try writeIds(&s, m.root_children);

    var order: [max_mrs]u16 = undefined;
    for (0..t.pds.len) |i| order[i] = @intCast(i);
    std.mem.sort(u16, order[0..t.pds.len], t.pds, lessByName(Pd));
    try s.objectField("ids");
    try s.beginObject();
    for (order[0..t.pds.len]) |i| {
        try s.objectField(t.pds[i].name);
        try writeIds(&s, m.pd_ids[i]);
    }
    try s.endObject();

    for (0..t.mrs.len) |i| order[i] = @intCast(i);
    std.mem.sort(u16, order[0..t.mrs.len], t.mrs, lessByName(Mr));
    try s.objectField("mrs");
    try s.beginObject();
    for (order[0..t.mrs.len]) |i| {
        const mr = t.mrs[i];
        try s.objectField(mr.name);
        try s.write(std.mem.alignForward(u64, mr.size, mr.page_size));
    }
    try s.endObject();
    try s.endObject();
    try w.writeAll("\n");
}
