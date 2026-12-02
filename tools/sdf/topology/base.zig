//! The topology every profile shares: Root, beam_server, its regions, and the
//! serial, timer, block and network subsystems. Test affordances are added at
//! the points where they always were (test_affordances.zig), so the ids sdfgen
//! allocates, and the rendered SDF, do not depend on the split.
//!
//! The sDDF and LionsOS helpers render the SDF AND serialise the per-PD config
//! blobs the reference stack needs (driver device resources, virtualiser
//! configs, per-client configs) into out_dir as they connect. The build step
//! objcopies those .data blobs into the matching ELF sections.
//!
//! The boot heap is a dedicated memory region mapped into beam_server with
//! setvar_vaddr="beam_heap_start": the C runtime hands that region to its arena
//! rather than baking a BSS array into the ELF. A second region,
//! beam_snapshot, holds the pristine copy of beam_server's own writable
//! segment that makes the PD restartable.
//!
//! Every restartable PD (the four driver classes and beam_server) is a CHILD
//! of the root fault handler, so its faults reach root rather than the
//! monitor. The virtualisers, the copier and fatfs stay top-level: they hold
//! the client-facing state a restart must not lose.

const std = @import("std");
const abi = @import("runtime_abi");
const mod = @import("sdf");
const profiles = @import("../profiles.zig");
const affordances = @import("test_affordances.zig");
const pool = @import("pool.zig");

const SystemDescription = mod.sdf.SystemDescription;
const Pd = SystemDescription.ProtectionDomain;
const Mr = SystemDescription.MemoryRegion;
const Map = SystemDescription.Map;
const Channel = SystemDescription.Channel;
const sddf = mod.sddf;
const lionsos = mod.lionsos;

/// beam_server's stack. The reserved SMP tier gives each scheduler the same.
pub const beam_stack = 0x200000;

pub const System = struct {
    root: *Pd,
    beam_server: *Pd,
};

fn newPd(allocator: std.mem.Allocator, name: []const u8, elf: []const u8, options: Pd.Options) !*Pd {
    const pd = try allocator.create(Pd);
    pd.* = Pd.create(allocator, name, elf, options);
    return pd;
}

/// Builds the profile's topology into sdf and serialises its config blobs into
/// out_dir. Every PD is allocated from allocator, which must outlive sdf.
pub fn build(allocator: std.mem.Allocator, sdf: *SystemDescription, blob: *mod.dtb.Node, spec: profiles.Spec, out_dir: []const u8) !System {
    // Root fault-handler / process-manager PD. It is the PARENT of every
    // restartable PD: Microkit routes a child PD's fault to its parent's
    // fault() callback (src/pd/root/main.c), which restarts the child to a
    // clean entry (microkit_pd_restart). Priority is above every child so root
    // can preempt and handle a fault. Children are attached via root.addChild()
    // (NOT sdf.addProtectionDomain, which would render them top-level and
    // route their faults to the monitor instead).
    const root = try newPd(allocator, "root", "root.elf", .{ .priority = 254 });
    sdf.addProtectionDomain(root);

    // Child ids come from system_abi.zig rather than sdfgen's allocator. The
    // id is what root's fault()/notified() receive to identify which child to
    // restart, so changing it is an ABI change shared with src/pd/root/main.c.
    // Child ids and channel ids are SEPARATE Microkit id spaces (microkit_child
    // indexes BASE_TCB_CAP, microkit_channel indexes
    // BASE_OUTPUT_NOTIFICATION_CAP), so these never collide with channel ids.
    //
    // beam_server is a CHILD of root, so an ERTS crash (or a deliberate
    // init:stop(), which src/pd/beam/compat/syscall/runtime_sys_identity.c
    // turns into a fault carrying the exit code) reaches root's fault() and is
    // restarted rather than wedging the PD forever.
    const beam_server = try newPd(allocator, "beam_server", "beam_server.elf", .{ .priority = 1 });
    // The default Microkit PD stack is a single page, printf's formatting
    // frames overflow it, and ERTS's main scheduler runs on this stack
    // (pthread_create is unavailable, so it cannot move to its own). Give
    // beam_server generous room.
    beam_server.stack_size = beam_stack;
    const beam_heap = Mr.create(allocator, "beam_heap", abi.heap_size, .{ .page_size = .large });
    sdf.addMemoryRegion(beam_heap);
    beam_server.addMap(Map.create(beam_heap, abi.heap_vaddr, .rw, .{ .setvar_vaddr = abi.heap_setvar }));

    // Restart snapshot region. beam_server takes a pristine copy of its own
    // writable segment here at first boot and restores from it when root
    // restarts the PD, because a Microkit restart re-zeroes nothing (see
    // src/pd/beam/restart/restart.c for the whole mechanism and why the copy
    // has to be taken at runtime rather than embedded in the ELF).
    //
    // It is a SEPARATE memory region precisely so that it is not part of what
    // gets restored, the role rust-sel4's sel4-reset gives its .persistent
    // section.
    //
    // The size and internal offsets come from system_abi.zig for both this
    // generator and restart.c. modules/images.nix also checks that the region
    // is large enough for the ELF that was actually linked.
    //
    // Placed BELOW beam_heap and mapped immediately after it. sdfgen's
    // auto-allocator (getMapVaddr) hands out addresses above the highest map
    // already present, so with beam_heap ending at 0x60000000 every later
    // subsystem mapping lands above that and none can collide with this one.
    const beam_snapshot = Mr.create(allocator, "beam_snapshot", abi.snapshot_size, .{});
    sdf.addMemoryRegion(beam_snapshot);
    beam_server.addMap(Map.create(beam_snapshot, abi.snapshot_vaddr, .rw, .{ .setvar_vaddr = abi.snapshot_setvar }));

    // Root control-plane regions: root_status is written only by Root and read
    // by BEAM, orchestrator_spec is written only by BEAM and read by Root. Map
    // rights enforce the one-writer rule: the status region is rw in Root and r
    // in beam_server, the spec region rw in beam_server and r in Root. Both
    // maps carry the setvar_vaddr symbol the Microkit tool patches into each
    // ELF, so src/pd/root/main.c and src/pd/beam/config/runtime_config.c hold
    // the two patched globals, and a missing symbol is a hard image-build
    // error, not a silent zero.
    //
    // Addresses come from system_abi.zig (not sdfgen's auto-allocator) because
    // both PDs must agree on a fixed window and the ABI validator checks the
    // windows against the heap, snapshot and exit-fault ranges. Neither map
    // sets cached: the Microkit default is cacheable on both aliases, and the
    // ABI rejects an uncached control region, so an alias-attribute mismatch
    // cannot be expressed here without failing validation elsewhere.
    const root_status = Mr.create(allocator, "root_status", abi.status_size, .{});
    if (spec.control_pages) {
        sdf.addMemoryRegion(root_status);
        root.addMap(Map.create(root_status, abi.status_root_vaddr, .rw, .{ .setvar_vaddr = abi.status_root_setvar }));
        beam_server.addMap(Map.create(root_status, abi.status_beam_vaddr, .r, .{ .setvar_vaddr = abi.status_beam_setvar }));

        const orchestrator_spec = Mr.create(allocator, "orchestrator_spec", abi.spec_size, .{});
        sdf.addMemoryRegion(orchestrator_spec);
        beam_server.addMap(Map.create(orchestrator_spec, abi.spec_beam_vaddr, .rw, .{ .setvar_vaddr = abi.spec_beam_setvar }));
        root.addMap(Map.create(orchestrator_spec, abi.spec_root_vaddr, .r, .{ .setvar_vaddr = abi.spec_root_setvar }));
    }

    _ = try root.addChild(beam_server, .{ .id = abi.child_beam });

    // Serial subsystem: PL011 driver + TX/RX virtualisers. beam_server is the
    // sole client, its console writes flow through the TX virtualiser to the
    // driver. Image names match the ELFs nix/refstack.mk builds. The driver is
    // a child of root (restartable), the virtualisers stay top-level (pure SW,
    // restarting them is out of scope here).
    const serial_driver = try newPd(allocator, "serial_driver", "serial_driver.elf", .{ .priority = 100 });
    _ = try root.addChild(serial_driver, .{ .id = abi.child_serial });
    const serial_virt_tx = try newPd(allocator, "serial_virt_tx", "serial_virt_tx.elf", .{ .priority = 99 });
    sdf.addProtectionDomain(serial_virt_tx);
    const serial_virt_rx = try newPd(allocator, "serial_virt_rx", "serial_virt_rx.elf", .{ .priority = 98 });
    sdf.addProtectionDomain(serial_virt_rx);

    const uart_node = blob.child("pl011@9000000") orelse return error.UartNodeNotFound;
    var serial_system = try sddf.Serial.init(allocator, sdf, uart_node, serial_driver, serial_virt_tx, .{ .virt_rx = serial_virt_rx });
    try serial_system.addClient(beam_server);

    // Timer subsystem: the ARM generic timer driver, providing the monotonic
    // clock and timeouts the LionsOS libc routes clock_gettime/nanosleep to.
    // Child of root (restartable): the monotonic clock is HW (CNTPCT), so a
    // restart re-arms the generic timer and clients re-register timeouts.
    //
    // The sDDF Timer helper forces passive=true (its connect() asserts it), but
    // a PASSIVE PD CANNOT BE RESTARTED: seL4 revokes a passive PD's scheduling
    // context after init and binds it to the PD's notification object, and per
    // the seL4 manual (S6.1.9) "the unbound thread will not be schedulable
    // again until it receives a scheduling context". microkit_pd_restart only
    // rewrites PC and resumes, leaving the child at _start with no SC. Worse,
    // SC donation over seL4_Call requires RENDEZVOUS (S6.1.11), and a PD
    // sitting at _start is not rendezvoused on its PP endpoint, so a client's
    // SDDF_TIMER_* PPC would block forever AND donate its SC into that block.
    // So passive goes back to false after timer_system.connect() (below), and
    // the driver gets its own scheduling context here. PPC still works:
    // seL4_Call to an ACTIVE higher-priority PD is the ordinary case.
    //
    // Budget and period stay at the Microkit defaults, matching serial_driver.
    // Per the SDF format reference those are budget = 1,000 us and period
    // defaulting to the budget, so the PD is never throttled within a period:
    // https://docs.sel4.systems/projects/microkit/manual/latest/#sysdesc
    // The explicit budgets on the net PDs below exist because those are
    // data-plane components that sDDF rate-limits to avoid starvation collapse
    // under load. The timer is an idle IRQ handler whose notified() does a
    // bounded scan of MAX_TIMEOUTS. Throttling it would risk delaying or
    // stalling the monotonic clock every client depends on, for no benefit.
    const timer_driver = try newPd(allocator, "timer_driver", "timer_driver.elf", .{ .priority = 101 });
    _ = try root.addChild(timer_driver, .{ .id = abi.child_timer });

    if (spec.crasher) try affordances.crasher(allocator, root);

    const timer_node = blob.child("timer") orelse return error.TimerNodeNotFound;
    var timer_system = sddf.Timer.init(allocator, sdf, timer_node, timer_driver);
    try timer_system.addClient(beam_server);

    // Block subsystem: virtio-mmio block driver + block virtualiser. The FAT
    // fs_server (fatfs, below) is the sole blk client, on partition 0.
    //
    // The DTB node is virtio_mmio@a000200 (IRQ 17), matching the LionsOS board
    // config (sddf tools/meta/board.py: blk="virtio_mmio@a000200") and the
    // QEMU attach `bus=virtio-mmio-bus.1`. QEMU maps virtio-mmio-bus.N to
    // address 0xa000000 + N*0x200, so bus.1 == a000200. (a000000/bus.0 is
    // reserved for ethernet in that config.) Pinning the bus keeps the disk on
    // a fixed slot rather than relying on QEMU's highest-slot-first placement.
    // Child of root (restartable). The virtualiser stays top-level: it is pure
    // software holding the client-facing state a restart must NOT lose (the
    // reqsbk/ialloc bookkeeping that lets it error-complete requests orphaned
    // by a driver crash), so restarting it would defeat the recovery.
    const blk_driver = try newPd(allocator, "blk_driver", "blk_driver.elf", .{ .priority = 200 });
    _ = try root.addChild(blk_driver, .{ .id = abi.child_blk });
    const blk_virt = try newPd(allocator, "blk_virt", "blk_virt.elf", .{ .priority = 199 });
    sdf.addProtectionDomain(blk_virt);

    const blk_node = blob.child("virtio_mmio@a000200") orelse return error.BlkNodeNotFound;
    var blk_system = try sddf.Blk.init(allocator, sdf, blk_node, blk_driver, blk_virt, .{});

    // FAT fs_server: mounts partition 0 of the disk via the blk virtualiser
    // and serves the LionsOS fs protocol to beam_server. The FileSystem.Fat
    // helper registers fatfs as the blk client AND maps the FatFs
    // worker-thread stacks (worker_thread_stack_one..four), so no blk client
    // is added by hand.
    //
    // Fat.init also emits a fat_config.data blob, which is zero bytes and has
    // no matching ELF section, so modules/images.nix objcopies 20 of the 21
    // blobs written here. That is expected rather than a dropped config: the
    // fatfs PD takes its runtime configuration from .blk_client_config and
    // .fs_server_config, and its build-time settings from fat_config.h.
    const fatfs = try newPd(allocator, "fatfs", "fat.elf", .{ .priority = 96 });
    sdf.addProtectionDomain(fatfs);
    var fs = try lionsos.FileSystem.Fat.init(allocator, sdf, fatfs, beam_server, &blk_system, .{ .partition = 0 });

    // Network subsystem: virtio-net driver + RX/TX virtualisers + the RX
    // copier for beam_server. The DTB node is virtio_mmio@a000000, i.e. QEMU
    // virtio-mmio-bus.0, the slot reserved for ethernet (blk is pinned to
    // bus.1/a000200 above). The driver's budget/period bound its CPU time,
    // sDDF rate-limits high-priority net components to avoid starvation
    // collapse, values follow the upstream sdfgen webserver/echo examples.
    // Child of root (restartable), the net virtualisers stay top-level, same
    // reasoning as blk_virt above.
    const eth_driver = try newPd(allocator, "eth_driver", "eth_driver.elf", .{ .priority = 110, .budget = 100, .period = 400 });
    _ = try root.addChild(eth_driver, .{ .id = abi.child_eth });
    const net_virt_tx = try newPd(allocator, "net_virt_tx", "net_virt_tx.elf", .{ .priority = 109, .budget = 100, .period = 500 });
    sdf.addProtectionDomain(net_virt_tx);
    const net_virt_rx = try newPd(allocator, "net_virt_rx", "net_virt_rx.elf", .{ .priority = 108, .budget = 100, .period = 500 });
    sdf.addProtectionDomain(net_virt_rx);
    const net_copy = try newPd(allocator, "net_copy", "net_copy.elf", .{ .priority = 97, .budget = 20000 });
    sdf.addProtectionDomain(net_copy);

    const net_node = blob.child("virtio_mmio@a000000") orelse return error.NetNodeNotFound;
    // The null is sdfgen 0.35.0's optional vswitch PD. A vswitch bridges
    // several net clients to each other as well as to the NIC. There is
    // exactly one client (beam_server), so there is nothing to switch between
    // and the virtualisers talk to it directly. Every vswitch path in sdfgen
    // is gated on this being non-null or on ClientOptions.vswitch, which stays
    // false.
    var net_system = sddf.Net.init(allocator, sdf, net_node, eth_driver, net_virt_tx, net_virt_rx, null, .{});
    // beam_server is the sole net client. The fixed MAC matches the NIC MAC
    // the virtio driver hardcodes, QEMU filters unicast RX by it, and it keeps
    // the generated config deterministic (sdfgen otherwise randomises client
    // MACs).
    try net_system.addClientWithCopier(beam_server, net_copy, .{ .mac_addr = "52:54:01:00:00:07" });

    // lwIP is linked into beam_server (not a separate PD): the sdfgen Lwip
    // helper maps a pbuf pool into beam_server and serialises the
    // .lib_sddf_lwip_config the linked lib_sddf_lwip reads at sddf_lwip_init.
    // Mirrors LionsOS posix_test's `Sddf.Lwip(sdf, net_system, client)`, must
    // follow addClientWithCopier (it depends on the net client connection) and
    // its connect() must follow net_system.connect().
    var lwip = sddf.Lwip.init(allocator, sdf, &net_system, beam_server);

    // Wire channels/queues/shared regions, then serialise every subsystem's
    // per-PD config blobs into out_dir (objcopied into the ELFs by the build).
    // fs.connect() registers fatfs as a blk client, so it must precede
    // blk_system.connect() (which iterates the registered clients).
    try serial_system.connect();
    try serial_system.serialiseConfig(out_dir);
    try timer_system.connect();
    // Undo the sDDF Timer helper's passive=true so the driver keeps its own
    // scheduling context and can therefore be restarted (see the timer_driver
    // declaration above for the seL4 rationale). This MUST run after
    // connect(), whose `assert(system.driver.passive.?)` would otherwise trip.
    timer_driver.passive = false;
    try timer_system.serialiseConfig(out_dir);
    try fs.connect();
    try blk_system.connect();
    try blk_system.serialiseConfig(out_dir);
    try fs.serialiseConfig(out_dir);
    try net_system.connect();
    try net_system.serialiseConfig(out_dir);
    // After the blobs, so pinning the queues cannot change a byte of them.
    if (spec.fixed_net_queues) _ = try affordances.fixNetQueues(sdf);
    try lwip.connect();
    try lwip.serialiseConfig(out_dir);

    // Give-up notification: root -> blk_virt, in EVERY image including
    // production. When root spends blk_driver's whole restart budget it stops
    // the driver for good, and this is how the virtualiser finds out.
    //
    // Nothing else can tell it. The driver cannot, being the thing that
    // stopped running, and the virtualiser cannot infer it: a driver that is
    // slow to come back and one that is never coming back look identical from
    // the other side of a generation counter. Left uninformed it waits
    // forever, holding every client request it had outstanding, and
    // beam_server's fs_blocking_wait() polls without yielding, so one held
    // request wedges the whole image rather than failing an fs read.
    //
    // Declared AFTER every subsystem connect()/serialiseConfig() above so it
    // cannot perturb the ids those helpers allocate, and before the debug
    // channels below purely to keep the pinned-id blocks adjacent.
    //
    // Both ends are pinned: root's id 10 is ROOT_GONE_CH_BLK in
    // src/pd/root/main.c, blk_virt's is BLK_VIRT_DRIVER_GONE_CH in
    // blk/components/virt.c on the byzantine-systems/sddf chryso branch.
    // blk_virt gets a HIGH id for the same reason beam_server's debug ids are
    // high: sdfgen hands the blk helper ids from 0 upwards (blk_virt already
    // holds 0 and 1), and blk_virt learns those from a serialised config blob
    // while this channel has none, so it has to be a constant that the
    // allocator will never collide with.
    //
    // pd_b_notify = false: the signal is strictly root -> blk_virt. Denying
    // the reverse keeps root's notified() unreachable in production, which is
    // what lets the error kernel stay a pure sink for faults rather than
    // something a component below it can poke.
    sdf.addChannel(try Channel.create(root, blk_virt, .{
        .pd_a_id = abi.root_blk_gone_channel,
        .pd_b_id = abi.blk_virt_gone_channel,
        .pd_b_notify = false,
    }));

    // All channels involving beam_server so far were allocated by the sDDF
    // helpers, and every one of those ids must stay below the dynamic floor:
    // the ids at and above it are the fixed orchestration block reserved in
    // system_abi.zig. The first fixed occupant arrives right after this loop.
    for (sdf.channels.items) |channel| {
        const beam_id: ?u8 = if (channel.pd_a == beam_server)
            channel.pd_a_id
        else if (channel.pd_b == beam_server)
            channel.pd_b_id
        else
            null;
        if (beam_id) |id| {
            if (id >= abi.beam_dynamic_channel_floor) {
                std.debug.print("beam_server dynamic channel {d} reaches reserved floor {d}\n", .{ id, abi.beam_dynamic_channel_floor });
                return error.BeamDynamicChannelRange;
            }
        }
    }

    // The control channel: beam_server -> root, a protected procedure call.
    // pp=true on the beam end mints an ENDPOINT cap (not a notification cap)
    // into cnode_beam_server at BASE_ENDPOINT_CAP + the beam channel id,
    // badged with the PPC bit plus root's channel id. Both ends carry
    // notify=false: the root end denies the reverse signal, so Root's
    // notified() stays unreachable and cnode_root gains nothing, and the beam
    // end suppresses the notification object the tool would otherwise mint
    // there (an ntfn_root cap in cnode_beam_server). The sDDF timer client PPC
    // is the precedent: notify=false plus pp=true on the calling end.
    //
    // Declared after the dynamic-floor loop above because both ids are pinned
    // in system_abi.zig rather than allocated: the loop guards the
    // helper-allocated ids, and this channel is the intended exception that
    // ends the reserved block's emptiness. Every profile carries it: Root's
    // control plane is not a test affordance.
    //
    // PPC requires the callee to outrank the caller (root 254 > beam_server
    // 1), and the Microkit tool enforces that at image build. Microkit
    // validates the caller's PPC id against its patched microkit_pps bitmask
    // at runtime, and an undeclared id is a silent no-op in release builds, so
    // nix/check-restart-topology.sh proves the cap, slot and badge from
    // report.txt rather than trusting the SDF alone.
    sdf.addChannel(try Channel.create(beam_server, root, .{
        .pd_a_id = abi.pp_beam_channel,
        .pd_b_id = abi.pp_root_channel,
        .pp = .a,
        .pd_a_notify = false,
        .pd_b_notify = false,
    }));

    if (spec.restart_debug) try affordances.debugChannels(sdf, root, beam_server, spec.fallback_peer);
    if (spec.fallback_peer) try affordances.fallbackPeer(allocator, sdf, root, root_status);
    // Last, so no profile's existing ids or rendering order move. Every id the
    // slots use is pinned by the ABI rather than allocated.
    if (spec.pool) try pool.workers(allocator, sdf, root, beam_server);

    return .{ .root = root, .beam_server = beam_server };
}
