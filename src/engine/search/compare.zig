//! Counts equal bytes for the searches. `same` reads nothing at or after `limit`. `sameRoomy` always reads 16 bytes,
//! and may count up to 15 of them past a smaller `limit`. `before` counts what stands before two places of one window,
//! `from` being the smaller one, and reads nothing before the window. `marks` turns a comparison of vectors into bits
//! and `words` reads bytes as numbers, both the same on every byte order.

const std = @import("std");
const builtin = @import("builtin");

const Bytes16 = @Vector(16, u8);
const Bytes32 = @Vector(32, u8);
const big = builtin.cpu.arch.endian() == .big;

pub inline fn read32(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}

pub inline fn read64(p: [*]const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}

pub inline fn marks(comptime Bits: type, equal: @Vector(@bitSizeOf(Bits), bool)) Bits {
    if (!big) return @bitCast(equal);
    var bits: Bits = 0;
    for (@as([@bitSizeOf(Bits)]bool, equal), 0..) |lane, i| bits |= @as(Bits, @intFromBool(lane)) << @intCast(i);
    return bits;
}

pub inline fn words(bytes: Bytes32) @Vector(8, u32) {
    const read: @Vector(8, u32) = @bitCast(bytes);
    return if (big) @byteSwap(read) else read;
}

pub inline fn same(a: [*]const u8, b: [*]const u8, limit: usize) usize {
    if (limit >= 16) {
        @branchHint(.likely);
        return sameRoomy(a, b, limit);
    }
    return sameFrom(0, a, b, limit);
}

pub inline fn sameRoomy(a: [*]const u8, b: [*]const u8, limit: usize) usize {
    const equal = marks(u16, @as(Bytes16, a[0..16].*) == @as(Bytes16, b[0..16].*));
    if (equal != 0xFFFF) return @ctz(~equal);
    var n: usize = 16;
    while (n + 32 <= limit) : (n += 32) {
        const more = marks(u32, @as(Bytes32, a[n..][0..32].*) == @as(Bytes32, b[n..][0..32].*));
        if (more != 0xFFFF_FFFF) return n + @ctz(~more);
    }
    return sameFrom(n, a, b, limit);
}

inline fn sameFrom(known: usize, a: [*]const u8, b: [*]const u8, limit: usize) usize {
    var n = known;
    while (n + 8 <= limit) : (n += 8) {
        const differ = read64(a + n) ^ read64(b + n);
        if (differ != 0) return n + @ctz(differ) / 8;
    }
    while (n < limit and a[n] == b[n]) n += 1;
    return n;
}

pub inline fn before(window: [*]const u8, at: usize, from: usize, limit: usize) usize {
    if (from >= 8) {
        @branchHint(.likely);
        const n = @min(@clz(read64(window + at - 8) ^ read64(window + from - 8)) / 8, limit);
        if (n < 8) {
            @branchHint(.likely);
            return n;
        }
        return beforeFrom(8, window, at, from, limit);
    }
    return beforeFrom(0, window, at, from, limit);
}

noinline fn beforeFrom(known: usize, window: [*]const u8, at: usize, from: usize, limit: usize) usize {
    var n = known;
    while (n < @min(limit, from) and window[at - n - 1] == window[from - n - 1]) n += 1;
    return n;
}

test "[property] - [search]: equal bytes are counted up to every limit both ways, and none outside is read" {
    const page = std.heap.page_size_max;
    const pages = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(page), 3 * page);
    defer std.heap.page_allocator.free(pages);
    const ends = [_][]align(std.heap.page_size_min) u8{ pages[0..page], @alignCast(pages[2 * page ..]) };
    for (ends) |end| try std.process.protectMemory(end, .{});
    defer for (ends) |end| std.process.protectMemory(end, .{ .read = true, .write = true }) catch unreachable;
    for ([_]usize{ 0, 1, 7, 8, 9, 15, 16, 17, 31, 47, 48, 49, 63, 64, 90 }) |limit| {
        for (0..limit + 1) |equal| {
            const room = pages[2 * page - limit - 100 .. 2 * page];
            @memset(room, 1);
            const a = room[100..];
            const b = room[60..][0..limit];
            if (equal < limit) a[equal] = 2;
            const n = same(a.ptr, b.ptr, limit);
            var plain: usize = 0;
            while (plain < limit and a[plain] == b[plain]) plain += 1;
            try std.testing.expectEqual(plain, n);

            const front = pages[page..][0 .. 2 * limit + 40];
            @memset(front, 1);
            const from = limit;
            const at = limit + 20;
            if (equal < limit) front[from - equal - 1] = 2;
            plain = 0;
            while (plain < limit and front[at - plain - 1] == front[from - plain - 1]) plain += 1;
            try std.testing.expectEqual(plain, before(front.ptr, at, from, limit));
        }
    }
}
