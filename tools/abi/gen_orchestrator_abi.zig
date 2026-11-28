//! `gen-orchestrator-abi c|erlang|vectors <out_dir>`: validate both ABIs, then write one projection.
//! `gen-orchestrator-abi erts-args <out_file> [flag=value...]`: write one canonical ErtsArgs
//! record for a test image, refusing anything beam_server would refuse.
const std = @import("std");
const system = @import("system_abi");
const orchestration = @import("orchestrator_abi");
const model = @import("model");
const validation = @import("validation");
const generate_c = @import("generate_c");
const generate_erlang = @import("generate_erlang");
const generate_vectors = @import("generate_vectors");
const erts_args = @import("erts_args");

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const args = try std.process.argsAlloc(allocator);
    if (args.len >= 3 and std.mem.eql(u8, args[1], "erts-args")) {
        const record = erts_args.build(args[3..]) catch |err| {
            std.debug.print("refused ErtsArgs: {s}\n", .{@errorName(err)});
            return err;
        };
        const file = try std.fs.cwd().createFile(args[2], .{ .truncate = true });
        defer file.close();
        try file.writeAll(std.mem.asBytes(&record));
        return;
    }
    const Projection = enum { c, erlang, vectors };
    const projection = if (args.len == 3) std.meta.stringToEnum(Projection, args[1]) else null;
    if (projection == null) {
        std.debug.print("usage: gen-orchestrator-abi c|erlang|vectors <out_dir>\n" ++
            "       gen-orchestrator-abi erts-args <out_file> [flag=value...]\n", .{});
        return error.Usage;
    }
    var diagnostic: orchestration.Diagnostic = .{};
    validation.validateAll(system.values, model.description, &diagnostic) catch |err| {
        std.debug.print("invalid ABI {s}: {s}: {s}\n", .{ @errorName(err), diagnostic.path, diagnostic.invariant });
        return err;
    };
    var out = try std.fs.cwd().makeOpenPath(args[2], .{});
    defer out.close();
    switch (projection.?) {
        .c => try generate_c.writeAll(allocator, out),
        .erlang => try generate_erlang.writeAll(allocator, out),
        .vectors => generate_vectors.writeAll(allocator, out, &diagnostic) catch |err| {
            std.debug.print("invalid vector {s}: {s}: {s}\n", .{ @errorName(err), diagnostic.path, diagnostic.invariant });
            return err;
        },
    }
}
