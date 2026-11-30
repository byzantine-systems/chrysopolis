const std = @import("std");

/// A worker.elf built wrong on purpose, for a smoke's negative control. No
/// shipped image stages one.
pub const WorkerDefect = enum {
    none,
    /// accepts an identity naming another slot (WORKER_SKIP_SLOT_CHECK)
    slot,
    /// answers rounds during a stall (WORKER_DEFECT_STALL_ECHO)
    stall_echo,
    /// never answers while idle (WORKER_DEFECT_IDLE_SILENT)
    idle_silent,
    /// faults on demand for the fault matrix (WORKER_DEFECT_CRASH): workload
    /// 0xC0 traps when run, 0xC1 when offered
    crash,
};

pub const Options = struct {
    board_dir: []const u8,
    board: []const u8,
    sddf: []const u8,
    libmicrokitco_src: []const u8,
    lions_libc: []const u8,
    libc_dir: []const u8,
    lionsos_src: []const u8,
    erts_archive_dir: ?[]const u8,
    otp_release: ?[]const u8,
    with_erts: bool,
    with_serial: bool,
    with_timer: bool,
    with_blk: bool,
    with_fs: bool,
    with_net: bool,
    with_crasher: bool,
    tcp_debug: bool,
    diagnostic: bool,
    trace: bool,
    arena_bump: bool,
    pool_skip_generation: bool,
    pool_quiet_publish: bool,
    worker_defect: WorkerDefect,

    pub fn init(b: *std.Build) Options {
        return .{
            .board_dir = b.option([]const u8, "board-dir", "Microkit board dir ($MICROKIT_SDK/board/<board>/<config>)") orelse @panic("set -Dboard-dir"),
            .board = b.option([]const u8, "board", "Microkit board name (selects driver classes)") orelse "qemu_virt_aarch64",
            .sddf = b.option([]const u8, "sddf", "sDDF source tree") orelse @panic("set -Dsddf"),
            .libmicrokitco_src = b.option([]const u8, "libmicrokitco-src", "libmicrokitco source tree") orelse @panic("set -Dlibmicrokitco-src"),
            .lions_libc = b.option([]const u8, "lions-libc", "lions-stack output (lib/libc.a + include/)") orelse @panic("set -Dlions-libc"),
            .libc_dir = b.option([]const u8, "libc-dir", "dir holding liblionsc.a (LionsOS libc.a, aliased off the special name 'c')") orelse @panic("set -Dlibc-dir"),
            .lionsos_src = b.option([]const u8, "lionsos-src", "LionsOS source tree (headers)") orelse @panic("set -Dlionsos-src"),
            .erts_archive_dir = b.option([]const u8, "erts-archive-dir", "dir holding the merged liberts_all.a (with -Dwith-erts)"),
            .otp_release = b.option([]const u8, "otp-release", "OTP release directory name on the disk, /releases/<name> (with -Dwith-erts)"),
            .with_erts = b.option(bool, "with-erts", "also build beam_test.elf (the static ERTS link)") orelse false,
            .with_serial = b.option(bool, "with-serial", "build the serial driver + virtualisers") orelse true,
            .with_timer = b.option(bool, "with-timer", "build the timer driver") orelse true,
            .with_blk = b.option(bool, "with-blk", "build the block driver + virtualiser") orelse false,
            .with_fs = b.option(bool, "with-fs", "build the FAT fs_server (fat.elf)") orelse false,
            .with_net = b.option(bool, "with-net", "build the network driver + virtualisers") orelse false,
            .with_crasher = b.option(bool, "with-crasher", "build crasher.elf (test-only faulting child of root)") orelse false,
            .tcp_debug = b.option(bool, "tcp-debug", "trace socket state transitions in tcp.c (TCP_DEBUG)") orelse false,
            .diagnostic = b.option(bool, "diagnostic", "build first-party C with ReleaseSafe and warnings as errors") orelse false,
            .trace = b.option(bool, "trace", "build the beam_server wake-path trace and /dev/chrysotrace (CHRYSO_TRACE)") orelse false,
            .arena_bump = b.option(bool, "arena-bump", "negative control: the beam arena never reuses freed pages (CHRYSO_ARENA_BUMP)") orelse false,
            .pool_skip_generation = b.option(bool, "pool-skip-generation-check", "negative control: /dev/chrysopool publishes to a slot whatever generation the command names (CHRYSO_POOL_SKIP_GENERATION)") orelse false,
            .pool_quiet_publish = b.option(bool, "pool-quiet-publish", "fault injector: /dev/chrysopool's publish skips its notification (CHRYSO_POOL_QUIET_PUBLISH)") orelse false,
            .worker_defect = b.option(WorkerDefect, "worker-defect", "negative control: a worker.elf built wrong on purpose") orelse .none,
        };
    }
};
