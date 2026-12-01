const std = @import("std");

// Host test harness for the pure BEAM units in src/pd/beam and Root policy in
// src/pd/root/policy.
//
// A separate package rather than a step in the root build.zig: the root build
// requires every cross -D path (board dir, sDDF, LionsOS, ...) before it can
// configure anything, and these suites need none of them. tools/sdf is split
// out for the same reason.
//
// Each suite is one C executable that links only pure units, which include no
// Microkit, seL4, sDDF, LionsOS or libmicrokitco header. Nothing here adds
// those include paths, so a pure unit that grows such an include stops
// compiling in this harness.
//
// The exception is a pure header on the LionsOS fork, such as the FAT server's
// rename_intent.h. Its suite gets that one directory, from -Dlionsos-src, and
// is left out when the option is absent.
//
// Every suite runs twice: Debug with UBSan in trap mode, and ReleaseFast so
// optimizer-sensitive undefined behaviour gets a second chance to show up.
//
// Suites on Hegel's engine (libhegel, from -Dhegel) are the other exception.
// libhegel is a Rust staticlib built for glibc, which a musl executable cannot
// link, so those suites are glibc executables linked dynamically and run
// through the loader of the glibc given by -Dglibc. They are left out unless
// both options are given.

// The root build.zig's first-party C flags plus its diagnostic warnings, minus
// -ffreestanding (the suites are hosted programs). Keep the two in sync.
const cflags = [_][]const u8{
    "-std=c23",
    "-Wall",
    "-Wextra",
    "-Wpedantic",
    "-Werror",
    "-Wmissing-prototypes",
    "-Wmissing-variable-declarations",
    "-D_POSIX_C_SOURCE=200809L",
};

const Suite = struct {
    name: []const u8,
    source: []const u8,
    unit_dir: []const u8,
    extra_include_dirs: []const []const u8 = &.{},
    // Adds the generated <chrysopolis/...> orchestration headers.
    generated_abi: bool = false,
    extra_flags: []const []const u8 = &.{},
    // Flags for the pure unit sources too, such as a build-variant define.
    unit_flags: []const []const u8 = &.{},
    // Harness sources beside the suite, built with the suite's flags.
    sources: []const []const u8 = &.{},
    // Passes the golden vector directory from tools/abi as argv[1].
    vectors: bool = false,
    // The ReleaseFast build also emits differential traces (`--traces DIR`)
    // for the `traces` step, installed under this name in the prefix.
    traces: ?[]const u8 = null,
    // Pure unit sources from the owning directory. Header-only units need no entry.
    units: []const []const u8,
    // unit_dir is relative to -Dlionsos-src instead of this package.
    lionsos: bool = false,
    // Links libhegel and runs as a glibc executable (see the header).
    hegel: bool = false,
};

const suites = [_]Suite{
    .{ .name = "deadline", .source = "beam/compat/time/suite_deadline.c", .unit_dir = "../../src/pd/beam/compat/time", .units = &.{} },
    .{ .name = "stack", .source = "beam/compat/pthread/suite_stack.c", .unit_dir = "../../src/pd/beam/compat/pthread", .units = &.{"runtime_stack.c"} },
    .{ .name = "timer_slot", .source = "beam/io/timer/suite_timer_slot.c", .unit_dir = "../../src/pd/beam/io/timer", .units = &.{} },
    .{ .name = "fd_pair", .source = "beam/compat/fd/suite_fd_pair.c", .unit_dir = "../../src/pd/beam/compat/fd", .units = &.{"runtime_fd_pair.c"} },
    .{ .name = "wake_pipe", .source = "beam/compat/fd/suite_wake_pipe.c", .unit_dir = "../../src/pd/beam/compat/fd", .sources = &.{"prop.c"}, .units = &.{"runtime_wake_pipe.c"} },
    .{ .name = "epoll", .source = "beam/compat/poll/suite_epoll.c", .unit_dir = "../../src/pd/beam/compat/poll", .units = &.{"runtime_epoll_table.c"} },
    .{ .name = "status", .source = "beam/config/suite_status.c", .unit_dir = "../../src/pd/beam/config", .extra_include_dirs = &.{ "../../src/pd/beam/compat/syscall", "../../src/pd/beam/compat/time" }, .units = &.{"runtime_status.c"} },
    .{ .name = "boot_select", .source = "beam/payload/suite_boot_select.c", .unit_dir = "../../src/pd/beam/payload", .extra_flags = &abi_flags, .sources = &.{"prop.c"}, .units = &.{"runtime_boot_select.c"} },
    .{ .name = "erts_args", .source = "beam/payload/suite_erts_args.c", .unit_dir = "../../src/pd/beam/payload", .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{"prop.c"}, .units = &.{"runtime_erts_args.c"} },
    .{ .name = "pd_restart", .source = "beam/restart/suite_pd_restart.c", .unit_dir = "../../src/pd/beam/restart", .units = &.{"runtime_pd_restart_parse.c"} },
    .{ .name = "mem_stats", .source = "beam/memory/suite_mem_stats.c", .unit_dir = "../../src/pd/beam/memory", .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{"prop.c"}, .units = &.{"runtime_mem_stats.c"} },
    .{ .name = "arena", .source = "beam/memory/suite_arena.c", .unit_dir = "../../src/pd/beam/memory", .extra_flags = &abi_flags, .sources = &.{"prop.c"}, .units = &.{"runtime_arena.c"} },
    // The negative-control build of the same unit and suite: freed pages are never reused.
    .{ .name = "arena_bump", .source = "beam/memory/suite_arena.c", .unit_dir = "../../src/pd/beam/memory", .extra_flags = &arena_bump_flags, .unit_flags = &bump_define, .sources = &.{"prop.c"}, .units = &.{"runtime_arena.c"} },
    .{ .name = "trace_ring", .source = "beam/config/suite_trace_ring.c", .unit_dir = "../../src/pd/beam/config", .units = &.{"runtime_trace_ring.c"} },
    .{ .name = "pthread", .source = "beam/compat/pthread/suite_pthread.c", .unit_dir = "../../src/pd/beam/compat/pthread", .units = &.{"runtime_tls_row.c"} },
    .{ .name = "root_policy", .source = "root/suite_root_policy.c", .unit_dir = "../../src/pd/root/policy", .units = &.{} },
    // root_control builds the shared BEAM reader with the suite's stricter flags.
    .{ .name = "root_control", .source = "root/suite_root_control.c", .unit_dir = "../../src/pd/root", .extra_include_dirs = &.{ "../../src/pd/root/policy", "../../src/lib/abi" }, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{"../../src/lib/abi/root_status_reader.c"}, .units = &.{"status.c"} },
    // spec.c and spec_writer.c build as sources so they also meet the conversion warnings.
    .{ .name = "root_spec", .source = "root/suite_root_spec.c", .unit_dir = "../../src/pd/root", .extra_include_dirs = &.{ "../../src/pd/root/policy", "../../src/lib/abi" }, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "../../src/pd/root/spec.c", "../../src/lib/abi/spec_writer.c" }, .units = &.{} },
    // The composition main.c performs, built from every pure Root unit it uses.
    .{ .name = "root_fallback", .traces = "root-traces", .source = "root/suite_root_fallback.c", .unit_dir = "../../src/pd/root", .extra_include_dirs = &.{ "../../src/pd/root/policy", "../../src/lib/abi" }, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/pd/root/restart_plan.c", "../../src/pd/root/spec.c", "../../src/pd/root/command.c", "../../src/pd/root/status.c", "../../src/lib/abi/spec_writer.c" }, .units = &.{} },
    .{ .name = "root_command", .source = "root/suite_root_command.c", .unit_dir = "../../src/pd/root", .extra_include_dirs = &.{"../../src/pd/root/policy"}, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{"../../src/pd/root/command.c"}, .units = &.{} },
    .{ .name = "identity_gate", .source = "worker/suite_identity_gate.c", .unit_dir = "../../src/pd/worker/native", .extra_include_dirs = &.{"../../src/lib/abi"}, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/pd/worker/native/identity_gate.c", "../../src/lib/abi/identity_writer.c" }, .units = &.{} },
    // The timing fixtures' sample summaries (B6.11), against qsort and a 128-bit reference.
    .{ .name = "measure", .source = "lib/measure/suite_measure.c", .unit_dir = "../../src/lib/measure", .sources = &.{ "prop.c", "../../src/lib/measure/measure.c" }, .units = &.{} },
    // The journal and its split checkers against a list model.
    .{ .name = "journal", .traces = "journal-traces", .source = "lib/journal/suite_journal.c", .unit_dir = "../../src/lib/journal", .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/lib/journal/journal.c" }, .units = &.{} },
    // The vector directory is argv[1], so the golden-vector law holds the writer to tools/abi's bytes.
    .{ .name = "identity_writer", .source = "lib/abi/suite_identity_writer.c", .unit_dir = "../../src/lib/abi", .extra_include_dirs = &.{"../../src/pd/worker/native"}, .generated_abi = true, .extra_flags = &abi_flags, .vectors = true, .sources = &.{ "prop.c", "../../src/lib/abi/identity_writer.c", "../../src/pd/worker/native/identity_gate.c" }, .units = &.{} },
    .{ .name = "worker_status_reader", .source = "lib/abi/suite_worker_status_reader.c", .unit_dir = "../../src/lib/abi", .extra_include_dirs = &.{"../../src/pd/worker/native"}, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/lib/abi/worker_status_reader.c", "../../src/pd/worker/native/boot_machine.c" }, .units = &.{} },
    // The bracketed-read law sees the writer's page at its trusted instants through the observe hook.
    .{ .name = "liveness", .traces = "liveness-traces", .source = "worker/suite_liveness.c", .unit_dir = "../../src/pd/worker/native", .extra_include_dirs = &.{ "../../src/pd/beam/control", "../../src/lib/abi", "../../src/lib/journal" }, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/pd/worker/native/liveness.c", "../../src/pd/beam/control/runtime_pool_device.c", "../../src/pd/beam/control/runtime_owner.c", "../../src/lib/abi/identity_writer.c", "../../src/lib/journal/journal.c" }, .units = &.{} },
    .{ .name = "boot_machine", .source = "worker/suite_boot_machine.c", .unit_dir = "../../src/pd/worker/native", .generated_abi = true, .extra_flags = &boot_observe_flags, .sources = &.{ "prop.c", "../../src/pd/worker/native/boot_machine.c" }, .units = &.{} },
    // The worker's execution machine against the real journal pages.
    .{ .name = "exec", .source = "worker/suite_exec.c", .unit_dir = "../../src/pd/worker/native", .extra_include_dirs = &.{"../../src/lib/journal"}, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/pd/worker/native/exec.c", "../../src/lib/journal/journal.c" }, .units = &.{} },
    // Built as a source so the owner machine also meets the conversion warnings.
    .{ .name = "ctl_device", .source = "beam/control/suite_ctl_device.c", .unit_dir = "../../src/pd/beam/control", .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/pd/beam/control/runtime_ctl_device.c", "../../src/pd/beam/control/runtime_owner.c" }, .units = &.{} },
    .{ .name = "pool_device", .source = "beam/control/suite_pool_device.c", .unit_dir = "../../src/pd/beam/control", .extra_include_dirs = &.{ "../../src/lib/abi", "../../src/lib/journal" }, .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{ "prop.c", "../../src/pd/beam/control/runtime_pool_device.c", "../../src/pd/beam/control/runtime_owner.c", "../../src/lib/abi/identity_writer.c", "../../src/lib/journal/journal.c" }, .units = &.{} },
    // The owner machine's property on Hegel's state machine, against the prop.c arms above.
    .{ .name = "ctl_device_hegel", .source = "beam/control/suite_ctl_device.c", .unit_dir = "../../src/pd/beam/control", .generated_abi = true, .hegel = true, .extra_flags = &ctl_hegel_flags, .sources = &.{ "prop.c", "hegel_prop.c", "../../src/pd/beam/control/runtime_ctl_device.c", "../../src/pd/beam/control/runtime_owner.c" }, .units = &.{} },
    .{ .name = "snapshot", .source = "beam/restart/suite_snapshot.c", .unit_dir = "../../src/pd/beam/restart", .units = &.{"beam_snapshot_codec.c"} },
    .{ .name = "restart_layout", .source = "beam/restart/suite_restart_layout.c", .unit_dir = "../../src/pd/beam/restart", .units = &.{} },
    .{ .name = "rng_select", .source = "beam/security/suite_rng_select.c", .unit_dir = "../../src/pd/beam/security", .units = &.{"rng_select.c"} },
    .{ .name = "tcp_logic", .source = "beam/io/network/suite_tcp_logic.c", .unit_dir = "../../src/pd/beam/io/network", .units = &.{} },
    .{ .name = "tcp_state", .source = "beam/io/network/suite_tcp_state.c", .unit_dir = "../../src/pd/beam/io/network", .units = &.{} },
    .{ .name = "exit_cause", .source = "lib/abi/suite_exit_cause.c", .unit_dir = "../../src/lib/abi", .extra_flags = &abi_flags, .units = &.{} },
    .{ .name = "abi_layout", .source = "lib/abi/suite_abi_layout.c", .unit_dir = "lib/abi", .generated_abi = true, .extra_flags = &abi_flags, .units = &.{} },
    .{ .name = "abi_vectors", .source = "lib/abi/suite_abi_vectors.c", .unit_dir = "lib/abi", .generated_abi = true, .extra_flags = &abi_flags, .sources = &.{"lib/abi/abi_shim.c"}, .vectors = true, .units = &.{} },
    .{ .name = "rename_intent", .source = "fs/suite_rename_intent.c", .unit_dir = "components/fs/fat", .lionsos = true, .extra_flags = &abi_flags, .sources = &.{"prop.c"}, .units = &.{} },
    .{ .name = "hegel_prop", .source = "suite_hegel_prop.c", .unit_dir = ".", .hegel = true, .sources = &.{"hegel_prop.c"}, .units = &.{} },
    // The arena's model law on Hegel's engine, against the prop.c build above.
    .{ .name = "arena_hegel", .source = "beam/memory/suite_arena.c", .unit_dir = "../../src/pd/beam/memory", .hegel = true, .extra_flags = &arena_hegel_flags, .sources = &.{ "prop.c", "hegel_prop.c" }, .units = &.{"runtime_arena.c"} },
};

// Generated code must also be clean under the conversion warnings.
const abi_flags = [_][]const u8{ "-Wconversion", "-Wsign-conversion", "-Wshadow" };
const bump_define = [_][]const u8{"-DCHRYSO_ARENA_BUMP=1"};
const arena_bump_flags = abi_flags ++ bump_define;
const arena_hegel_flags = abi_flags ++ [_][]const u8{"-DCHRYSO_HEGEL=1"};
const ctl_hegel_flags = abi_flags ++ [_][]const u8{"-DCHRYSO_HEGEL=1"};
const boot_observe_flags = abi_flags ++ [_][]const u8{"-DWORKER_STATUS_OBSERVE=bracket_observe"};

const Variant = struct {
    suffix: []const u8,
    optimize: std.builtin.OptimizeMode,
    sanitize_c: std.zig.SanitizeC,
};

const variants = [_]Variant{
    .{ .suffix = "debug", .optimize = .Debug, .sanitize_c = .trap },
    .{ .suffix = "release", .optimize = .ReleaseFast, .sanitize_c = .off },
};

pub fn build(b: *std.Build) void {
    // On Linux the suites link statically against Zig's bundled musl. The Nix
    // sandbox has no system dynamic linker for Zig to detect, and a static
    // executable needs none.
    const linux = @import("builtin").os.tag == .linux;
    const target = b.standardTargetOptions(.{
        .default_target = if (linux) .{ .abi = .musl } else .{},
    });
    const test_step = b.step("test", "Run every runtime host suite in every variant");
    const traces_step = b.step("traces", "Install every suite's differential traces under <prefix>");
    // tools/abi as a path dependency: generated headers plus the Zig reference checks.
    const abi = b.dependency("abi", .{ .target = target });
    const generated_abi = abi.namedLazyPath("orchestrator-abi");
    const golden_vectors = abi.namedLazyPath("orchestrator-abi-vectors");
    const lionsos_src = b.option([]const u8, "lionsos-src", "LionsOS tree, for suites over its pure headers");
    const hegel = b.option([]const u8, "hegel", "libhegel prefix (include/hegel.h, lib/libhegel_c.a), for the Hegel suites");
    const glibc = b.option([]const u8, "glibc", "glibc prefix whose loader runs the Hegel suites");
    const gnu = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    for (variants) |variant| {
        for (suites) |suite| {
            const owner_dir: std.Build.LazyPath = if (!suite.lionsos)
                b.path(suite.unit_dir)
            else if (lionsos_src) |root|
                .{ .cwd_relative = b.pathJoin(&.{ root, suite.unit_dir }) }
            else
                continue;
            if (suite.hegel and (hegel == null or glibc == null or !linux)) continue;
            const exe = b.addExecutable(.{
                .name = b.fmt("suite_{s}_{s}", .{ suite.name, variant.suffix }),
                .linkage = if (suite.hegel) .dynamic else if (linux) .static else null,
                .root_module = b.createModule(.{
                    .target = if (suite.hegel) gnu else target,
                    .optimize = variant.optimize,
                    .link_libc = true,
                    .sanitize_c = variant.sanitize_c,
                }),
            });
            const suite_flags = std.mem.concat(b.allocator, []const u8, &.{ &cflags, suite.extra_flags }) catch @panic("OOM");
            exe.root_module.addCSourceFile(.{
                .file = b.path(suite.source),
                .flags = suite_flags,
            });
            for (suite.sources) |source| {
                exe.root_module.addCSourceFile(.{ .file = b.path(source), .flags = suite_flags });
            }
            const unit_flags = std.mem.concat(b.allocator, []const u8, &.{ &cflags, suite.unit_flags }) catch @panic("OOM");
            for (suite.units) |unit| {
                exe.root_module.addCSourceFile(.{
                    .file = owner_dir.path(b, unit),
                    .flags = unit_flags,
                });
            }
            exe.root_module.addIncludePath(b.path(".")); // check.h for suites under owner subdirectories
            exe.root_module.addIncludePath(owner_dir);
            for (suite.extra_include_dirs) |dir| exe.root_module.addIncludePath(b.path(dir));
            if (suite.generated_abi) exe.root_module.addIncludePath(generated_abi);
            if (suite.hegel) {
                // A system path: hegel.h is generated, and need not be clean under our warnings.
                exe.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ hegel.?, "include" }) });
                exe.root_module.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ hegel.?, "lib", "libhegel_c.a" }) });
                for ([_][]const u8{ "pthread", "dl", "m", "unwind" }) |lib| exe.root_module.linkSystemLibrary(lib, .{});
            }

            const run = if (suite.hegel) blk: {
                const lib = b.pathJoin(&.{ glibc.?, "lib" });
                const loader = b.addSystemCommand(&.{ b.pathJoin(&.{ lib, "ld-linux-x86-64.so.2" }), "--library-path", lib });
                loader.addArtifactArg(exe);
                break :blk loader;
            } else b.addRunArtifact(exe);
            if (suite.vectors) run.addDirectoryArg(golden_vectors);
            run.expectExitCode(0);
            test_step.dependOn(&run.step);

            if (suite.traces) |name| if (variant.optimize == .ReleaseFast) {
                const emit = b.addRunArtifact(exe);
                emit.addArg("--traces");
                const dir = emit.addOutputDirectoryArg(name);
                emit.expectExitCode(0);
                const install = b.addInstallDirectory(.{
                    .source_dir = dir,
                    .install_dir = .prefix,
                    .install_subdir = name,
                });
                traces_step.dependOn(&install.step);
            };
        }

        // Generated C checkers against the Zig reference verdicts.
        const differential = b.addTest(.{
            .name = b.fmt("abi_differential_{s}", .{variant.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("lib/abi/abi_differential.zig"),
                .target = target,
                .optimize = variant.optimize,
                .link_libc = true,
                .sanitize_c = variant.sanitize_c,
                .imports = &.{
                    .{ .name = "orchestrator_abi", .module = abi.module("orchestrator_abi") },
                    .{ .name = "checks", .module = abi.module("checks") },
                },
            }),
        });
        if (linux) differential.linkage = .static;
        const shim_flags = std.mem.concat(b.allocator, []const u8, &.{ &cflags, &abi_flags }) catch @panic("OOM");
        differential.root_module.addCSourceFile(.{ .file = b.path("lib/abi/abi_shim.c"), .flags = shim_flags });
        differential.root_module.addIncludePath(generated_abi);
        test_step.dependOn(&b.addRunArtifact(differential).step);
    }
}
