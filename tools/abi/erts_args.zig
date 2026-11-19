//! Builds the canonical `ErtsArgs` record a test image patches into beam_server.
//! The record denotes a finite map from flag to value, so the bytes are
//! canonical: present flags in increasing enum order, then `none` entries. The
//! producer refuses what beam_server would refuse, so a patched image never
//! boots with its flags silently dropped.
const std = @import("std");
const abi = @import("orchestrator_abi");
const checks = @import("checks");

pub const Error = error{ BadPair, UnknownFlag, DuplicateFlag, TooManyFlags, BadValue, Rejected };

const capacity = @typeInfo(@FieldType(abi.ErtsArgs, "entries")).array.len;

/// `pairs` are `name=value`, with `name` an `ErtsFlag` tag other than `none`.
pub fn build(pairs: []const []const u8) Error!abi.ErtsArgs {
    if (pairs.len > capacity) return error.TooManyFlags;
    var present = [_]?u64{null} ** (std.enums.values(abi.ErtsFlag).len);
    for (pairs) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.BadPair;
        const flag = std.meta.stringToEnum(abi.ErtsFlag, pair[0..eq]) orelse return error.UnknownFlag;
        if (flag == .none) return error.UnknownFlag;
        const value = std.fmt.parseUnsigned(u64, pair[eq + 1 ..], 10) catch return error.BadPair;
        if (!abi.ertsValueOk(flag, value)) return error.BadValue;
        const slot = &present[@intFromEnum(flag)];
        if (slot.* != null) return error.DuplicateFlag;
        slot.* = value;
    }
    const unused: abi.ErtsArg = .{ .flag = @intFromEnum(abi.ErtsFlag.none), .value = 0 };
    var record: abi.ErtsArgs = .{ .magic = abi.magic.erts_args, .version = abi.abi_version, .entries = @splat(unused) };
    var next: usize = 0;
    for (present, 0..) |value, flag| {
        if (value) |v| {
            record.entries[next] = .{ .flag = @intCast(flag), .value = v };
            next += 1;
        }
    }
    const checker = checks.findChecker(&checks.checkers, "erts_args").?;
    if (checks.verdict(checker, std.mem.asBytes(&record), 0) != .ok) return error.Rejected;
    return record;
}

test "the empty map is all none entries and passes the checker" {
    const record = try build(&.{});
    for (record.entries) |entry| {
        try std.testing.expectEqual(@as(u32, 0), entry.flag);
        try std.testing.expectEqual(@as(u64, 0), entry.value);
    }
}

test "input order does not matter: the encoding is canonical" {
    const a = try build(&.{ "mm_sco=1", "mm_mcs=0" });
    const b = try build(&.{ "mm_mcs=0", "mm_sco=1" });
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    try std.testing.expectEqual(@intFromEnum(abi.ErtsFlag.mm_mcs), a.entries[0].flag);
    try std.testing.expectEqual(@intFromEnum(abi.ErtsFlag.mm_sco), a.entries[1].flag);
}

test "refusals" {
    try std.testing.expectError(error.DuplicateFlag, build(&.{ "mm_mcs=0", "mm_mcs=1" }));
    try std.testing.expectError(error.UnknownFlag, build(&.{"mm_bogus=1"}));
    try std.testing.expectError(error.UnknownFlag, build(&.{"none=0"}));
    try std.testing.expectError(error.BadValue, build(&.{"mm_sco=2"}));
    try std.testing.expectError(error.BadValue, build(&.{"mm_mcs=4294967296"}));
    try std.testing.expectError(error.BadPair, build(&.{"mm_mcs"}));
    try std.testing.expectError(error.BadPair, build(&.{"mm_mcs=-1"}));
    try std.testing.expectError(error.TooManyFlags, build(&.{ "mm_mcs=0", "mb_mmsbc=0", "mm_scs=0", "mm_sco=0", "mm_scrpm=0" }));
}

test "every single-flag map at its value bounds builds" {
    for (std.enums.values(abi.ErtsFlag)) |flag| {
        if (flag == .none) continue;
        var buf: [64]u8 = undefined;
        const max: u64 = if (flag == .mm_sco or flag == .mm_scrpm) 1 else std.math.maxInt(u32);
        for ([_]u64{ 0, max }) |v| {
            const pair = try std.fmt.bufPrint(&buf, "{s}={d}", .{ @tagName(flag), v });
            const record = try build(&.{pair});
            try std.testing.expectEqual(@as(u32, @intFromEnum(flag)), record.entries[0].flag);
            try std.testing.expectEqual(v, record.entries[0].value);
        }
    }
}
