//! Copies whose two ranges may overlap, as those of a match do, and loops that stay vectorized: the compiler turns
//! `@memset` of a large buffer into a byte loop. Nothing here checks a range, except that `requireApart` stops the
//! program in every build when two slices share a byte. `wild` reads and writes up to 16 bytes past `count`. `moveBack`
//! follows a window that moves down by `distance` and leaves 0 for every position that falls out of it.

const std = @import("std");
const wrongCall = @import("wrong_call.zig").wrongCall;

pub fn zero(bytes: []u8) void {
    fill(bytes, 0);
}

pub inline fn fill(bytes: []u8, value: u8) void {
    if (@inComptime()) return @memset(bytes, value);
    var i: usize = 0;
    while (i + 64 <= bytes.len) : (i += 64) {
        const block: *align(1) volatile @Vector(64, u8) = @ptrCast(bytes[i..][0..64].ptr);
        block.* = @splat(value);
    }
    while (i + 32 <= bytes.len) : (i += 32) {
        const block: *align(1) volatile @Vector(32, u8) = @ptrCast(bytes[i..][0..32].ptr);
        block.* = @splat(value);
    }
    while (i < bytes.len) : (i += 1) {
        const byte: *volatile u8 = &bytes[i];
        byte.* = value;
    }
}

pub inline fn wild(to: [*]u8, from: [*]const u8, count: usize) void {
    var i: usize = 0;
    while (i + 32 <= count) : (i += 32) put(@Vector(32, u8), to + i, from[i..][0..32].*);
    put(@Vector(16, u8), to + i, from[i..][0..16].*);
    if (i + 16 < count) put(@Vector(16, u8), to + i + 16, from[i + 16 ..][0..16].*);
}

pub inline fn put(comptime T: type, to: [*]u8, bytes: T) void {
    @as(*align(1) volatile T, @ptrCast(to)).* = bytes;
}

pub inline fn requireApart(input: []const u8, output: []const u8) void {
    if (!apart(input, output)) wrongCall("input and output overlap");
}

pub fn apart(a: []const u8, b: []const u8) bool {
    const at = @intFromPtr(a.ptr);
    const other = @intFromPtr(b.ptr);
    return a.len == 0 or b.len == 0 or at + a.len <= other or other + b.len <= at;
}

pub fn moveBack(positions: []u16, distance: u16) void {
    const V = @Vector(16, u16);
    var i: usize = 0;
    while (i + 16 <= positions.len) : (i += 16) {
        const values: V = positions[i..][0..16].*;
        positions[i..][0..16].* = values -| @as(V, @splat(distance));
    }
    for (positions[i..]) |*value| value.* -|= distance;
}

pub fn dist1Broadcast32(dst: []u8, v: u8) void {
    const V = @Vector(16, u8);
    const splat: V = @splat(v);
    if (dst.len < 16) {
        for (dst) |*b| @as(*volatile u8, b).* = v;
        return;
    }
    var i: usize = 0;
    while (i + 32 <= dst.len) : (i += 32) {
        const to: *align(1) volatile [2]V = @ptrCast(dst[i..][0..32]);
        to[0] = splat;
        to[1] = splat;
    }
    if (i + 16 <= dst.len) @as(*align(1) volatile V, @ptrCast(dst[i..][0..16])).* = splat;
    @as(*align(1) volatile V, @ptrCast(dst[dst.len - 16 ..][0..16])).* = splat;
}

fn matchByte(buf: []u8, start: usize, dist: usize, len: usize) void {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        buf[start + i] = buf[start + i - dist];
    }
}

pub fn matchVec16(buf: []u8, start: usize, dist: usize, len: usize) void {
    if (dist < 16) {
        matchByte(buf, start, dist, len);
        return;
    }
    const V = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= len) : (i += 16) {
        const chunk: V = buf[start + i - dist ..][0..16].*;
        buf[start + i ..][0..16].* = chunk;
    }
    while (i < len) : (i += 1) {
        buf[start + i] = buf[start + i - dist];
    }
}

test "[property] - [match]: all overlap distances and match lengths preserve bytes" {
    var expected: [1024]u8 = undefined;
    var actual: [1024]u8 = undefined;
    var random = std.Random.DefaultPrng.init(7);
    for (1..65) |distance| {
        for (3..259) |length| {
            random.fill(expected[0..distance]);
            @memcpy(actual[0..distance], expected[0..distance]);
            matchByte(&expected, distance, distance, length);
            if (distance == 1) dist1Broadcast32(actual[distance..][0..length], actual[0]) else matchVec16(&actual, distance, distance, length);
            try std.testing.expectEqualSlices(u8, expected[0 .. distance + length], actual[0 .. distance + length]);
        }
    }
}

test "[property] - [copy]: zero and fill set exactly their bytes at every length and offset" {
    var buf: [160]u8 = undefined;
    for (0..8) |offset| {
        for (0..130) |len| {
            for ([_]u8{ 0, 0x3c }) |value| {
                @memset(&buf, 0xa5);
                if (value == 0) zero(buf[offset..][0..len]) else fill(buf[offset..][0..len], value);
                for (buf, 0..) |byte, i| {
                    const inside = i >= offset and i < offset + len;
                    try std.testing.expectEqual(if (inside) value else 0xa5, byte);
                }
            }
        }
    }
}

test "[edge] - [copy]: positions move back by any distance, stop at 0, and none past the end is touched" {
    const values = [_]u16{ 0, 1, 32767, 32768, 32769, 65534, 65535 };
    var positions: [65]u16 = undefined;
    for ([_]u16{ 0, 1, 32768, 65535 }) |distance| {
        for (0..positions.len + 1) |n| {
            for (&positions, 0..) |*p, i| p.* = values[i % values.len];
            moveBack(positions[0..n], distance);
            for (positions, 0..) |p, i| {
                const original = values[i % values.len];
                try std.testing.expectEqual(if (i < n) original -| distance else original, p);
            }
        }
    }
}

test "[edge] - [copy]: slices are apart when they share no byte, and an empty one always is" {
    const bytes: [8]u8 = @splat(0);
    for (0..9) |a| for (a..9) |a_end| for (0..9) |b| for (b..9) |b_end| {
        const shared = @max(a, b) < @min(a_end, b_end);
        try std.testing.expectEqual(!shared, apart(bytes[a..a_end], bytes[b..b_end]));
    };
}
