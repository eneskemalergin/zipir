//! Writes LZ4 blocks: `Sequences` is the `Format` of `search.zig`. A block of `n` bytes takes at most `blockBound(n)`,
//! which has room for the bytes that a short copy writes past its literals, because a match starts at least 12 bytes
//! before the end.

const std = @import("std");

const Bytes16 = @Vector(16, u8);
const Bytes32 = @Vector(32, u8);

pub fn blockBound(n: usize) usize {
    return n +| n / 255 +| 16;
}

pub const Sequences = struct {
    pub const START = 12;
    pub const LAST = 5;
    pub const STEPS = .{ .{ .price = 3, .longest = 18 }, .{ .price = 4, .longest = 273 } };
    pub const EASY = 13;

    at: [*]u8,

    pub inline fn sequence(self: *Sequences, comptime exact: bool, literals: [*]const u8, count: usize, distance: usize, len: usize) void {
        const token = self.at;
        self.at += 1;
        const rest = len - 4;
        token[0] = @intCast(@as(usize, @min(count, 15)) << 4 | @as(usize, @min(rest, 15)));
        if (count >= 15) self.length(count - 15);
        if (exact) @memcpy(self.at[0..count], literals[0..count]) else copyWild(self.at, literals, count);
        self.at += count;
        std.mem.writeInt(u16, self.at[0..2], @intCast(distance), .little);
        self.at += 2;
        if (rest >= 15) self.length(rest - 15);
    }

    pub inline fn end(self: *Sequences, literals: [*]const u8, count: usize) void {
        self.at[0] = @intCast(@as(usize, @min(count, 15)) << 4);
        self.at += 1;
        if (count >= 15) self.length(count - 15);
        @memcpy(self.at[0..count], literals[0..count]);
        self.at += count;
    }

    pub inline fn literal(run: usize) usize {
        return if (run >= 15 and (run - 15) % 255 == 0) 2 else 1;
    }

    inline fn length(self: *Sequences, value: usize) void {
        var left = value;
        while (left >= 255) : (left -= 255) {
            self.at[0] = 255;
            self.at += 1;
        }
        self.at[0] = @intCast(left);
        self.at += 1;
    }
};

inline fn copyWild(to: [*]u8, from: [*]const u8, count: usize) void {
    var i: usize = 0;
    while (i + 32 <= count) : (i += 32) put(Bytes32, to + i, from[i..][0..32].*);
    put(Bytes16, to + i, from[i..][0..16].*);
    if (i + 16 < count) put(Bytes16, to + i + 16, from[i + 16 ..][0..16].*);
}

inline fn put(comptime T: type, to: [*]u8, bytes: T) void {
    @as(*align(1) volatile T, @ptrCast(to)).* = bytes;
}

test "[unit] - [lz4 block]: the bound is the one the format's reference documents and stops at the largest usize" {
    try std.testing.expectEqual(16, blockBound(0));
    try std.testing.expectEqual(272, blockBound(255));
    try std.testing.expectEqual(65_809, blockBound(1 << 16));
    try std.testing.expectEqual(std.math.maxInt(usize), blockBound(std.math.maxInt(usize)));
}

test "[property] - [lz4 block]: every literal count and match length reads back, copied exactly or not" {
    const decode = @import("decode.zig");
    var plain: [640]u8 = undefined;
    var output: [2048]u8 = undefined;
    var coded: [2048]u8 = undefined;
    var random = std.Random.DefaultPrng.init(86);
    random.fill(&plain);

    for (0..320) |count| {
        for ([_]usize{ 4, 5, 18, 19, 20, 273, 274, 275, 528, 529 }) |len| {
            inline for ([_]bool{ false, true }) |exact| {
                var sink: Sequences = .{ .at = &coded };
                sink.sequence(exact, &plain, 9, 5, 4);
                sink.sequence(exact, plain[9..], count, 9 + 4 + count, len);
                sink.end(plain[400..], count % 40);
                const n = try decode.block(coded[0 .. sink.at - &coded], &output);
                try std.testing.expectEqual(9 + 4 + count + len + count % 40, n);
                try std.testing.expectEqualSlices(u8, plain[0..9], output[0..9]);
                try std.testing.expectEqualSlices(u8, plain[4..8], output[9..13]);
                try std.testing.expectEqualSlices(u8, plain[9..][0..count], output[13..][0..count]);
                for (0..len) |i| try std.testing.expectEqual(output[i], output[13 + count + i]);
                try std.testing.expectEqualSlices(u8, plain[400..][0 .. count % 40], output[13 + count + len .. n]);
            }
        }
    }
}
