//! The worker pool: 16 PDs from one worker.elf, each a child of Root, in two
//! classes. Only the pool profile declares them (profiles.zig).
//!
//! Slot k is the PD `worker<k>`, Root child pool_child_base + k, and its
//! classes run in order: the small slots first, then the large ones. A slot's
//! class fixes its scheduling and its heap at build time, since nothing can be
//! remapped at run time.
//!
//! Each slot has five regions, each with one writer:
//!
//! | Region     | beam_server | worker |
//! |------------|-------------|--------|
//! | identity   | rw          | r      |
//! | status     | r           | rw     |
//! | request    | rw          | r      |
//! | completion | r           | rw     |
//! | heap       | none        | rw     |
//!
//! The worker's maps carry the setvar symbols its C reads. beam_server's sit at
//! the ABI's per-slot window (base + k * stride). Only slot 0's status page
//! carries a symbol (pool_beam_status_setvar), which tells beam_server the pool
//! exists and where its windows start. The rest carry none, since one
//! symbol cannot name 16 windows: beam_server computes the address from the
//! same ABI constants. One channel per slot joins beam_server
//! (pool_beam_channel_base + k) to the worker (pool_worker_channel).

const std = @import("std");
const abi = @import("runtime_abi");
const mod = @import("sdf");
const profiles = @import("../profiles.zig");
const cap = @import("../capacity.zig");

const SystemDescription = mod.sdf.SystemDescription;
const Pd = SystemDescription.ProtectionDomain;
const Mr = SystemDescription.MemoryRegion;
const Map = SystemDescription.Map;
const Channel = SystemDescription.Channel;

/// The four shared pages in the ABI's order, with each side's rights. Slot 0's
/// map of the page marked `locates` carries beam_server's pool symbol.
const pages = [_]struct { suffix: []const u8, worker: Map.Perms, beam: Map.Perms, locates: bool = false }{
    .{ .suffix = "identity", .worker = .r, .beam = .rw },
    .{ .suffix = "status", .worker = .rw, .beam = .r, .locates = true },
    .{ .suffix = "request", .worker = .r, .beam = .rw },
    .{ .suffix = "completion", .worker = .rw, .beam = .r },
};

comptime {
    std.debug.assert(pages.len == abi.pool_worker_vaddrs.len);
    std.debug.assert(pages.len == abi.pool_beam_base_vaddrs.len);
    var total: u64 = 0;
    for (abi.pool_class_counts) |count| total += count;
    std.debug.assert(total == abi.pool_slots);
}

/// The class of slot k: the small slots come first.
pub fn classOf(slot: u8) usize {
    return if (slot < abi.pool_class_counts[0]) 0 else 1;
}

/// The name of slot k's PD, which the capacity check binds to its ids.
pub fn slotName(allocator: std.mem.Allocator, slot: u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}{d}", .{ profiles.worker_prefix, slot });
}

/// beam_server's address of one slot's page.
pub fn beamVaddr(slot: u8, page: usize) error{Overflow}!u64 {
    const offset = try std.math.mul(u64, slot, abi.pool_beam_window_stride);
    return std.math.add(u64, abi.pool_beam_base_vaddrs[page], offset);
}

/// beam_server's ABI address for a slot page MR named `worker<k>_<page>`, or
/// null for any other name, a page without a beam_server map included.
pub fn beamVaddrOf(name: []const u8) error{Overflow}!?u64 {
    for (pages, 0..) |page, i| {
        if (name.len <= page.suffix.len + 1 or !std.mem.endsWith(u8, name, page.suffix)) continue;
        const cut = name.len - page.suffix.len - 1;
        if (name[cut] != '_') continue;
        const slot = cap.indexedName(profiles.worker_prefix, name[0..cut]) orelse continue;
        if (slot >= abi.pool_slots) continue;
        return try beamVaddr(slot, i);
    }
    return null;
}

/// Declares every slot. allocator must outlive sdf.
pub fn workers(allocator: std.mem.Allocator, sdf: *SystemDescription, root: *Pd, beam_server: *Pd) !void {
    var slot: u8 = 0;
    while (slot < abi.pool_slots) : (slot += 1) {
        const class = classOf(slot);
        const name = try slotName(allocator, slot);
        const pd = try allocator.create(Pd);
        pd.* = Pd.create(allocator, name, abi.pool_elf, .{
            .priority = abi.pool_class_priorities[class],
            .budget = abi.pool_class_budgets[class],
            .period = abi.pool_class_periods[class],
        });
        pd.stack_size = @intCast(abi.pool_class_stacks[class]);
        _ = try root.addChild(pd, .{ .id = abi.pool_child_base + slot });

        for (pages, 0..) |page, i| {
            const mr = Mr.create(allocator, try std.fmt.allocPrint(allocator, "{s}_{s}", .{ name, page.suffix }), abi.pool_region_sizes[i], .{});
            sdf.addMemoryRegion(mr);
            pd.addMap(Map.create(mr, abi.pool_worker_vaddrs[i], page.worker, .{ .setvar_vaddr = abi.pool_worker_setvars[i] }));
            const beam_setvar: ?[]const u8 = if (slot == 0 and page.locates) abi.pool_beam_status_setvar else null;
            beam_server.addMap(Map.create(mr, try beamVaddr(slot, i), page.beam, .{ .setvar_vaddr = beam_setvar }));
        }

        // Large pages: 16 MiB of small pages would cost 4096 frame caps and
        // their page tables in kernel memory.
        const heap = Mr.create(allocator, try std.fmt.allocPrint(allocator, "{s}_heap", .{name}), abi.pool_class_heaps[class], .{ .page_size = .large });
        sdf.addMemoryRegion(heap);
        pd.addMap(Map.create(heap, abi.pool_heap_vaddr, .rw, .{ .setvar_vaddr = abi.pool_heap_setvar }));

        sdf.addChannel(try Channel.create(beam_server, pd, .{
            .pd_a_id = abi.pool_beam_channel_base + slot,
            .pd_b_id = abi.pool_worker_channel,
        }));
    }
}
