//! Bounded overlap-safe DEFLATE match copies, and zeroing that stays vectorized (`@memset` of a large buffer becomes
//! compiler_rt's byte loop).

const std = @import("std");

pub fn zero(bytes: []u8) void {
    if (@inComptime()) return @memset(bytes, 0);
    var i: usize = 0;
    while (i + 64 <= bytes.len) : (i += 64) {
        const block: *align(1) volatile @Vector(64, u8) = @ptrCast(bytes[i..][0..64].ptr);
        block.* = @splat(0);
    }
    while (i + 32 <= bytes.len) : (i += 32) {
        const block: *align(1) volatile @Vector(32, u8) = @ptrCast(bytes[i..][0..32].ptr);
        block.* = @splat(0);
    }
    while (i < bytes.len) : (i += 1) {
        const byte: *volatile u8 = &bytes[i];
        byte.* = 0;
    }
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

test "[property] - [copy]: zero clears exactly its bytes at every length and offset" {
    var buf: [160]u8 = undefined;
    for (0..8) |offset| {
        for (0..130) |len| {
            @memset(&buf, 0xa5);
            zero(buf[offset..][0..len]);
            for (buf, 0..) |byte, i| {
                const inside = i >= offset and i < offset + len;
                try std.testing.expectEqual(@as(u8, if (inside) 0 else 0xa5), byte);
            }
        }
    }
}
