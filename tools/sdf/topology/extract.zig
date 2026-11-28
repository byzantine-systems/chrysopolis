//! sdfgen's SystemDescription as capacity.zig's Topology.
//!
//! Copies names and numbers only, so the result borrows the strings of sdf and
//! lives in allocator. Microkit's defaults are left for capacity.check to fill
//! in. A feature the model does not count is recorded in unmodelled, never
//! dropped, so check refuses it.

const std = @import("std");
const mod = @import("sdf");
const cap = @import("../capacity.zig");

const SystemDescription = mod.sdf.SystemDescription;
const Pd = SystemDescription.ProtectionDomain;

const Lists = struct {
    pds: std.ArrayList(cap.Pd) = .empty,
    maps: std.ArrayList(cap.Map) = .empty,
    irqs: std.ArrayList(cap.Irq) = .empty,
    unmodelled: std.ArrayList(cap.Unmodelled) = .empty,
};

fn wide(x: ?u32) ?u64 {
    return if (x) |v| v else null;
}

fn visit(allocator: std.mem.Allocator, lists: *Lists, pd: *const Pd, parent: ?*const Pd) !void {
    try lists.pds.append(allocator, .{
        .name = pd.name,
        .parent = if (parent) |p| p.name else null,
        .child_id = if (pd.child_id) |id| @enumFromInt(id) else null,
        .stack_size = wide(pd.stack_size),
        .budget = wide(pd.budget),
        .period = wide(pd.period),
        .cpu = pd.cpu,
    });
    for (pd.maps.items) |map| try lists.maps.append(allocator, .{ .pd = pd.name, .mr = map.mr.name });
    for (pd.irqs.items) |irq| {
        const id = irq.id orelse return error.IrqWithoutId;
        try lists.irqs.append(allocator, .{ .pd = pd.name, .id = @enumFromInt(id) });
    }
    if (pd.vm != null) try lists.unmodelled.append(allocator, .{ .kind = .virtual_machine, .pd = pd.name });
    if (pd.ioports.items.len != 0) try lists.unmodelled.append(allocator, .{ .kind = .ioport, .pd = pd.name });
    if (pd.arm_smc orelse false) try lists.unmodelled.append(allocator, .{ .kind = .arm_smc, .pd = pd.name });
    for (pd.child_pds.items) |c| try visit(allocator, lists, c, pd);
}

pub fn extract(allocator: std.mem.Allocator, sdf: *const SystemDescription) !cap.Topology {
    var lists: Lists = .{};
    for (sdf.pds.items) |pd| try visit(allocator, &lists, pd, null);

    const mrs = try allocator.alloc(cap.Mr, sdf.mrs.items.len);
    for (sdf.mrs.items, mrs) |mr, *out| {
        out.* = .{
            .name = mr.name,
            .size = mr.size,
            .page_size = if (mr.page_size) |p| p.toInt(sdf.arch) else 0x1000,
            .paddr = mr.paddr,
        };
    }
    const channels = try allocator.alloc(cap.Channel, sdf.channels.items.len);
    for (sdf.channels.items, channels) |c, *out| {
        out.* = .{
            .a = .{ .pd = c.pd_a.name, .id = @enumFromInt(c.pd_a_id) },
            .b = .{ .pd = c.pd_b.name, .id = @enumFromInt(c.pd_b_id) },
        };
    }
    return .{
        .pds = lists.pds.items,
        .mrs = mrs,
        .maps = lists.maps.items,
        .channels = channels,
        .irqs = lists.irqs.items,
        .unmodelled = lists.unmodelled.items,
    };
}
