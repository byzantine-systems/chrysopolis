//! Programmatic generator for the Chrysopolis Microkit system description.
//!
//! Topology: the BEAM server runs as a Microkit PD linked against the LionsOS
//! POSIX libc, talking to real sDDF driver PDs. topology/base.zig builds it
//! with sdfgen's helpers, and profiles.zig names the variants: production,
//! and the test profiles that add affordances to it.
//!
//! Every run checks the topology's capacity (capacity.zig) before it writes
//! system.sdf: PDs, ids, reserved blocks, budgets and physical memory against
//! the board, with the reserved tiers and headroom counted. The sDDF helpers
//! write their config blobs as they connect, so a rejected run may leave
//! blobs behind, never a system.sdf or a capacity.json.
//!
//! Invoked at build time:
//!   gen-sdf <board.dtb> <sddf-source-path> <output-dir> --profile <name>
//! Writes <output-dir>/system.sdf, capacity.json and the subsystem *.data
//! config blobs. Exit status 0 on success, 1 when the capacity check rejects
//! the topology, 2 on a usage error.

const std = @import("std");
const abi = @import("runtime_abi");
const options = @import("options");

const mod = @import("sdf");
const SystemDescription = mod.sdf.SystemDescription;
const Mr = SystemDescription.MemoryRegion;
const Channel = SystemDescription.Channel;
const sddf = mod.sddf;
const dtb = mod.dtb;

const cap = @import("capacity.zig");
const profiles = @import("profiles.zig");
const base = @import("topology/base.zig");
const pool = @import("topology/pool.zig");
const extract = @import("topology/extract.zig");

fn rangesOverlap(a_start: u64, a_size: u64, b_start: u64, b_size: u64) !bool {
    const a_end = try std.math.add(u64, a_start, a_size);
    const b_end = try std.math.add(u64, b_start, b_size);
    return a_start < b_end and b_start < a_end;
}

const classes = [_]profiles.WorkerClass{
    .{ .count = abi.pool_class_counts[0], .heap = abi.pool_class_heaps[0], .stack = abi.pool_class_stacks[0] },
    .{ .count = abi.pool_class_counts[1], .heap = abi.pool_class_heaps[1], .stack = abi.pool_class_stacks[1] },
};

const abi_shape: profiles.Abi = .{
    .classes = &classes,
    .pool_utilisation_max_percent = abi.pool_utilisation_max_percent,
    .slot_pages_bytes = abi.pool_region_sizes[0] + abi.pool_region_sizes[1] + abi.pool_region_sizes[2] + abi.pool_region_sizes[3],
    .pool_child_base = abi.pool_child_base,
    .pool_slots = abi.pool_slots,
    .pool_beam_channel_base = abi.pool_beam_channel_base,
    .beam_stack = base.beam_stack,
    .pp_root_channel = abi.pp_root_channel,
    .pp_beam_channel = abi.pp_beam_channel,
    .beam_test_first = std.mem.min(u8, &abi.beam_fault_channels),
    .beam_test_count = abi.beam_fault_channels.len + abi.beam_debug_channels.len,
};

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const argv = try std.process.argsAlloc(allocator);
    const args = profiles.parse(argv[1..]) catch {
        std.debug.print("{s}", .{profiles.usage});
        std.process.exit(2);
    };
    const spec = profiles.spec(args.profile);
    profiles.validate(spec) catch |err| {
        std.debug.print("gen-sdf: profile {s}: {s}\n", .{ @tagName(args.profile), @errorName(err) });
        std.process.exit(2);
    };

    // Parse the board device tree (compiled from sDDF's own dts) so the
    // helpers can resolve the UART and timer device nodes, IRQs and MMIO.
    const dtb_file = try std.fs.cwd().openFile(args.dtb, .{});
    defer dtb_file.close();
    const dtb_bytes = try dtb_file.readToEndAlloc(allocator, 1024 * 1024);
    var blob = try dtb.parse(allocator, dtb_bytes);
    defer blob.deinit(allocator);

    // sdfgen scans the sDDF source tree for driver metadata (config.json).
    try sddf.probe(allocator, args.sddf);

    // paddr_top: the top of RAM sdfgen allocates fixed physical pages
    // downward from, matching the LionsOS sdfgen examples. The capacity check
    // holds every fixed RAM region below it.
    var sdf = SystemDescription.create(allocator, .aarch64, profiles.board.paddr_top);
    const system = try base.build(allocator, &sdf, blob, spec, args.out);
    const root = system.root;
    const beam_server = system.beam_server;

    // Test-only builds that must fail the capacity check (check-capacity-manifest).
    switch (options.capacity_test) {
        .none => {},
        .overflow => sdf.addMemoryRegion(Mr.create(allocator, "capacity_test_overflow", profiles.board.ram_size, .{})),
        .collision => sdf.addChannel(try Channel.create(beam_server, root, .{ .pd_a_id = abi.pool_beam_channel_base, .pd_b_id = 40 })),
    }

    // beam_server asks root to restart it by faulting deliberately at
    // BEAM_EXIT_FAULT_BASE + the exit code, so root's fault() reports the code
    // in mr1 (src/pd/beam/restart/restart.c: beam_request_restart). That only
    // works while the address is UNMAPPED in beam_server's VSpace, and nothing
    // else would notice if a future memory region quietly landed on top of
    // it: the store would simply succeed and ERTS would carry on with the
    // emulator half torn down.
    //
    // So assert it here, where the maps and their sizes are in hand. Checked
    // against the generated SDF rather than the Microkit tool's report.txt,
    // because the manual states the report "may change between versions. It
    // is not intended to be machine readable", whereas this is our own data.
    //
    // The one page from the base covers every encodable exit code (the code
    // is masked to a byte).
    const pd_count = sdf.pds.items.len + root.child_pds.items.len;
    const expected_pd_count = abi.non_crasher_pd_count + @as(usize, @intFromBool(spec.crasher)) +
        @as(usize, @intFromBool(spec.fallback_peer)) + @as(usize, if (spec.pool) abi.pool_slots else 0);
    if (pd_count != expected_pd_count) {
        std.debug.print("SDF has {d} PDs, expected {d}\n", .{ pd_count, expected_pd_count });
        return error.UnexpectedProtectionDomainCount;
    }

    const is_control_map = struct {
        fn is(name: []const u8) bool {
            return std.mem.eql(u8, name, "root_status") or
                std.mem.eql(u8, name, "orchestrator_spec");
        }
    }.is;

    for (beam_server.maps.items) |map| {
        const lo = map.vaddr;
        const hi = map.vaddr + map.mr.size;
        if (lo < abi.exit_fault_base + abi.exit_fault_size and abi.exit_fault_base < hi) {
            std.debug.print(
                "beam_server map '{s}' at 0x{x}..0x{x} covers the restart-request " ++
                    "fault address 0x{x}; move the mapping or change " ++
                    "BEAM_EXIT_FAULT_BASE in src/pd/beam/restart/restart.c (and here)\n",
                .{ map.mr.name, lo, hi, abi.exit_fault_base },
            );
            std.process.exit(1);
        }
        // The two control maps are the intended occupants of the reserved
        // windows: assert they sit at exactly the ABI address rather than
        // letting any map named like a control region through.
        if (is_control_map(map.mr.name)) {
            const expected: u64 = if (std.mem.eql(u8, map.mr.name, "root_status"))
                abi.status_beam_vaddr
            else
                abi.spec_beam_vaddr;
            if (lo != expected) {
                std.debug.print("control map '{s}' sits at 0x{x}, expected 0x{x}\n", .{ map.mr.name, lo, expected });
                return error.ControlWindowMismatch;
            }
            continue;
        }
        for (abi.control_beam_vaddrs, abi.control_sizes) |window, size| {
            if (try rangesOverlap(lo, map.mr.size, window, size)) {
                std.debug.print("beam_server map '{s}' overlaps reserved control window 0x{x}\n", .{ map.mr.name, window });
                return error.ReservedBeamWindowMapped;
            }
        }
        // A slot's page is the intended occupant of its window, at exactly the
        // ABI address and nowhere else.
        if (try pool.beamVaddrOf(map.mr.name)) |expected| {
            if (lo != expected) {
                std.debug.print("slot map '{s}' sits at 0x{x}, expected 0x{x}\n", .{ map.mr.name, lo, expected });
                return error.SlotWindowMismatch;
            }
            continue;
        }
        for (0..abi.pool_slots) |slot| {
            const offset = try std.math.mul(u64, @intCast(slot), abi.pool_beam_window_stride);
            for (abi.pool_beam_base_vaddrs, abi.pool_region_sizes) |window_base, size| {
                const window = try std.math.add(u64, window_base, offset);
                if (try rangesOverlap(lo, map.mr.size, window, size)) {
                    std.debug.print("beam_server map '{s}' overlaps reserved slot {d} window 0x{x}\n", .{ map.mr.name, slot, window });
                    return error.ReservedBeamWindowMapped;
                }
            }
        }
    }

    // Root's side of the control window is small but equally reserved: the
    // ABI validator checks the two root vaddrs against each other, and this
    // keeps any future sdfgen-allocated Root map off them. Root holds no
    // other maps today.
    for (root.maps.items) |map| {
        if (is_control_map(map.mr.name)) continue;
        for ([_]u64{ abi.status_root_vaddr, abi.spec_root_vaddr }, abi.control_sizes) |window, size| {
            if (try rangesOverlap(map.vaddr, map.mr.size, window, size)) {
                std.debug.print("root map '{s}' overlaps reserved control window 0x{x}\n", .{ map.mr.name, window });
                return error.ReservedRootWindowMapped;
            }
        }
    }

    const topology = try extract.extract(allocator, &sdf);
    const tiers = try profiles.tiersFor(spec, abi_shape, profiles.policy);
    const reservations = profiles.reservations(abi_shape, spec);
    const group = profiles.cpuGroup(spec, abi_shape);
    const input: cap.Input = .{
        .root = root.name,
        .board = profiles.board,
        .policy = profiles.policy,
        .cpus = spec.cpus,
        .tiers = tiers.slice(),
        .reservations = &reservations,
        .cpu_groups = if (group) |*g| g[0..1] else &.{},
    };
    var diagnostic: cap.Diagnostic = .{};
    const manifest = cap.check(topology, input, &diagnostic) catch {
        std.debug.print("gen-sdf: profile {s}: capacity rule {s} at {s} ({d} against {d})\n", .{
            @tagName(args.profile), @tagName(diagnostic.rule), diagnostic.path, diagnostic.used, diagnostic.limit,
        });
        std.process.exit(1);
    };

    var json: std.Io.Writer.Allocating = .init(allocator);
    try cap.write(&manifest, topology, input, .{
        .profile = @tagName(args.profile),
        .microkit = profiles.microkit_version,
        .sdfgen = profiles.sdfgen_version,
        .affordances = profiles.affordancesOf(args.profile),
        .control_pages = spec.control_pages,
        .pool_slots = if (spec.pool) abi.pool_slots else 0,
    }, &json.writer);

    var out = try std.fs.cwd().openDir(args.out, .{});
    defer out.close();
    try out.writeFile(.{ .sub_path = "system.sdf", .data = try sdf.render() });
    try out.writeFile(.{ .sub_path = "capacity.json", .data = json.written() });
}
