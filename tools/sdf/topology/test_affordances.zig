//! The test-only parts of a topology. Each is added only by the profiles that
//! name it (profiles.zig), so production never carries one, which
//! production-sdf-gate and restart-topology check on the generated output.

const std = @import("std");
const abi = @import("runtime_abi");
const mod = @import("sdf");

const SystemDescription = mod.sdf.SystemDescription;
const Pd = SystemDescription.ProtectionDomain;
const Mr = SystemDescription.MemoryRegion;
const Map = SystemDescription.Map;
const Channel = SystemDescription.Channel;

/// The deliberately faulting child of Root: it faults on every init, so the
/// restart smoke sees Root catch it, restart it to the budget and give up
/// without touching a real driver. Its id is pinned, so attaching it never
/// renumbers the real drivers.
pub fn crasher(allocator: std.mem.Allocator, root: *Pd) !void {
    const pd = try allocator.create(Pd);
    pd.* = Pd.create(allocator, "crasher", "crasher.elf", .{ .priority = 50 });
    _ = try root.addChild(pd, .{ .id = abi.child_crasher });
}

/// Restart and fault-injection channels, two per restartable driver class, so
/// the notification carries both target and operation: a Microkit notify has
/// no payload, and one channel would need a shared command word.
///
/// Both ends come from system_abi.zig. Root's ids map onto the healthy
/// ROOT_DEBUG_CH_* and fault ROOT_FAULT_CH_* groups in src/pd/root/main.c.
/// beam_server's ids sit high, away from the ids sdfgen allocates from 0
/// upwards: beam_server learns every other channel id from a serialised config
/// blob, but these have none, so src/pd/beam/restart/runtime_pd_restart.c reads
/// them from the .pd_restart_config section that modules/images.nix objcopies
/// in (0xff = channel absent, which production keeps). Declared last so they
/// never perturb the ids the subsystem helpers allocated.
pub fn debugChannels(sdf: *SystemDescription, root: *Pd, beam_server: *Pd, with_fallback_peer: bool) !void {
    for (abi.root_debug_channels, abi.beam_debug_channels) |root_id, beam_id| {
        sdf.addChannel(try Channel.create(root, beam_server, .{
            .pd_a_id = root_id,
            .pd_b_id = beam_id,
            // Only beam_server -> root is ever signalled (the test asks root
            // to restart a driver). Root never notifies back on these.
            //
            // Recovery must never depend on a root -> beam_server signal,
            // because these channels exist only in the restart images
            // (production-sdf-gate enforces that no root <-> beam_server
            // notification survives into production). Clients recover from
            // what they observe on channels they already have: the timer
            // driver notifies clients whose timeouts it discarded, the blk
            // virtualiser reconciles on the generation change, and lwIP rides
            // its own timers.
            //
            // The root -> blk_virt give-up channel is the one edge from root
            // that production wires, and it is not an exception: it reports
            // something no other component can observe, rather than
            // substituting for something a client could have seen itself.
            .pd_a_notify = false,
        }));
    }
    for (abi.root_fault_channels, abi.beam_fault_channels, 0..) |root_id, beam_id, class| {
        // The fallback peer holds the timer's fault-injection channel.
        if (with_fallback_peer and class == abi.timer_class) continue;
        sdf.addChannel(try Channel.create(root, beam_server, .{
            .pd_a_id = root_id,
            .pd_b_id = beam_id,
            .pd_a_notify = false,
        }));
    }
}

/// The fallback peer: priority 0, so it runs only when every other PD is idle,
/// and not a child of Root. It maps root_status read-only, like beam_server,
/// to report what Root decided. Root signals it on the BEAM give-up channel
/// (one way), and it signals Root on the timer fault-injection channel (one
/// way). Root's ids are the production ones, so Root's code paths are too.
pub fn fallbackPeer(allocator: std.mem.Allocator, sdf: *SystemDescription, root: *Pd, root_status: Mr) !void {
    const peer = try allocator.create(Pd);
    peer.* = Pd.create(allocator, "fallback_peer", "fallback_peer.elf", .{ .priority = 0 });
    sdf.addProtectionDomain(peer);
    peer.addMap(Map.create(root_status, abi.status_beam_vaddr, .r, .{ .setvar_vaddr = abi.status_beam_setvar }));
    sdf.addChannel(try Channel.create(root, peer, .{
        .pd_a_id = abi.root_beam_gone_channel,
        .pd_b_id = abi.peer_beam_gone_channel,
        .pd_b_notify = false,
    }));
    sdf.addChannel(try Channel.create(root, peer, .{
        .pd_a_id = abi.root_fault_channels[abi.timer_class],
        .pd_b_id = abi.peer_timer_fault_channel,
        .pd_a_notify = false,
    }));
}

/// Pin every sDDF net queue at a fixed physical address (W30), allocated
/// below `paddr_top` exactly as sdfgen's own `MemoryRegion.physical` does.
/// The capDL loader places an unpinned MR at boot, and the addresses the
/// Microkit tool prints for such frames in report.txt are not where they
/// land on QEMU, so only a pinned queue can be read from outside the guest.
/// The queues are shared memory between PDs and never handed to a device, so
/// no config blob carries their physical address. Returns how many it pinned;
/// a topology with none is an error, since the affordance would then be a
/// silent no-op.
pub fn fixNetQueues(sdf: *SystemDescription) !usize {
    var pinned: usize = 0;
    for (sdf.mrs.items) |*mr| {
        if (mr.paddr != null or std.mem.indexOf(u8, mr.name, "/net/queue/") == null) continue;
        const paddr = sdf.paddr_top - mr.size;
        if (paddr % 0x1000 != 0) return error.UnalignedNetQueue;
        mr.paddr = paddr;
        sdf.paddr_top = paddr;
        pinned += 1;
    }
    if (pinned == 0) return error.NoNetQueues;
    return pinned;
}
