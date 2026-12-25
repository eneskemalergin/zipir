//! Writes raw Snappy blocks: `Elements` is the `Format` of the searches. A block of `n` bytes takes at most
//! `blockBound(n)` while it is written, which has room for the bytes that a short copy writes past its literals: a
//! match of 4 bytes or more never costs more than 3, so only long literals add to the size. Copies come from at most 64
//! KiB back. `block` writes what does not shrink as one literal, so its result is never longer than the input, the
//! declared length and that literal's header. `shrink` gives up instead, without having copied the last literals, when
//! the elements would take more than `most` bytes. A block holds less than 4 GiB: the bound of more is the largest
//! `usize`, which no output has.

const std = @import("std");
const copyWild = @import("../../kernel/copy.zig").wild;
const put = @import("../../kernel/copy.zig").put;
const search = @import("../search.zig");
const even = @import("../search/even.zig");
const dense = @import("../search/dense.zig");

const Bytes16 = @Vector(16, u8);

pub fn blockBound(n: usize) usize {
    return if (n > std.math.maxInt(u32)) std.math.maxInt(usize) else n +| n / 64 +| 32;
}

pub const Fast = Blocks(search.Fast(Elements));
pub const Even = Blocks(even.Even(Elements, 0));
pub const Dense = Blocks(dense.Dense(Elements));

fn Blocks(comptime Finder: type) type {
    return struct {
        const Self = @This();

        finder: Finder,

        pub fn block(self: *Self, input: []const u8, output: []u8) error{OutputTooSmall}!usize {
            if (output.len < blockBound(input.len)) return error.OutputTooSmall;
            return self.shrink(input, output, literalSize(input.len)) orelse {
                var elements: Elements = .{ .at = output.ptr + writeSize(output, input.len) };
                elements.last(input);
                return elements.at - output.ptr;
            };
        }

        pub fn shrink(self: *Self, input: []const u8, output: []u8, most: usize) ?usize {
            std.debug.assert(output.len >= blockBound(input.len));
            const start = writeSize(output, input.len);
            var elements: Elements = .{ .at = output.ptr + start };
            if (@hasDecl(Finder, "begin")) {
                self.finder.begin(input.len);
                self.finder.block(input, 0, &elements);
            } else self.finder.block(input, &elements);
            if (elements.at - output.ptr - start + literalSize(elements.rest.len) > most) return null;
            elements.last(elements.rest);
            return elements.at - output.ptr;
        }
    };
}

fn writeSize(output: []u8, size: usize) usize {
    var left: u32 = @intCast(size);
    var len: usize = 0;
    while (left >= 0x80) : (left >>= 7) {
        output[len] = @as(u8, @truncate(left)) | 0x80;
        len += 1;
    }
    output[len] = @intCast(left);
    return len + 1;
}

fn literalSize(count: usize) usize {
    return if (count == 0) 0 else 1 + lengthBytes(count - 1) + count;
}

inline fn lengthBytes(last: usize) usize {
    return if (last < 60) 0 else (39 - @as(usize, @clz(@as(u32, @intCast(last))))) / 8;
}

const Elements = struct {
    pub const START = 4;
    pub const LAST = 0;
    pub const STEPS = .{
        .{ .price = 3, .longest = 64 },
        .{ .price = 6, .longest = 128 },
        .{ .price = 9, .longest = 192 },
        .{ .price = 12, .longest = 256 },
    };
    pub const NEAR = .{ .price = 2, .longest = 11, .distance = 2047 };
    pub const EASY = 59;

    at: [*]u8,
    rest: []const u8 = "",

    pub inline fn sequence(
        self: *Elements,
        comptime exact: bool,
        literals: [*]const u8,
        count: usize,
        distance: usize,
        len: usize,
    ) void {
        if (!exact and count <= 16) {
            self.at[0] = @truncate((count -% 1) << 2);
            self.at += @intFromBool(count != 0);
            put(Bytes16, self.at, literals[0..16].*);
            self.at += count;
        } else if (count > 0) {
            self.tag(count);
            if (exact) @memcpy(self.at[0..count], literals[0..count]) else copyWild(self.at, literals, count);
            self.at += count;
        }
        var left = len;
        while (left >= 68) : (left -= 64) self.copy(distance, 64);
        if (left > 64) {
            self.copy(distance, 60);
            left -= 60;
        }
        const near = left < 12 and distance < 2048;
        const form = if (near) (distance >> 3 & 0xe0) -% 15 else @as(usize, 0) -% 2;
        std.mem.writeInt(u32, self.at[0..4], @truncate((distance << 8) +% (left << 2) +% form), .little);
        self.at += @as(usize, 3) - @intFromBool(near);
    }

    pub inline fn end(self: *Elements, literals: [*]const u8, count: usize) void {
        self.rest = literals[0..count];
    }

    pub inline fn literal(run: usize) usize {
        return if (run == 1 or run == 61 or run == 257) 2 else 1;
    }

    fn last(self: *Elements, literals: []const u8) void {
        if (literals.len == 0) return;
        self.tag(literals.len);
        @memcpy(self.at[0..literals.len], literals);
        self.at += literals.len;
    }

    inline fn copy(self: *Elements, distance: usize, len: usize) void {
        self.at[0] = @intCast((len - 1) << 2 | 2);
        std.mem.writeInt(u16, self.at[1..3], @intCast(distance), .little);
        self.at += 3;
    }

    inline fn tag(self: *Elements, count: usize) void {
        const bytes = lengthBytes(count - 1);
        self.at[0] = @intCast((if (bytes == 0) count - 1 else 59 + bytes) << 2);
        if (bytes > 0) std.mem.writeInt(u32, self.at[1..5], @intCast(count - 1), .little);
        self.at += 1 + bytes;
    }
};

const decode = @import("decode.zig");

const Trial = struct {
    coders: struct { Fast, Even, Dense },
    pages: []align(std.heap.page_size_max) u8,
    output: [ROOM]u8,

    const ROOM = 128 << 10;

    fn init() !*Trial {
        const self = try std.testing.allocator.create(Trial);
        errdefer std.testing.allocator.destroy(self);
        self.pages = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), 5 * ROOM);
        inline for (.{ 0, 2, 4 }) |i| try std.process.protectMemory(self.fence(i), .{});
        var random = std.Random.DefaultPrng.init(92);
        random.fill(std.mem.asBytes(&self.coders));
        return self;
    }

    fn deinit(self: *Trial) void {
        inline for (.{ 0, 2, 4 }) |i| {
            std.process.protectMemory(self.fence(i), .{ .read = true, .write = true }) catch unreachable;
        }
        std.heap.page_allocator.free(self.pages);
        std.testing.allocator.destroy(self);
    }

    fn fence(self: *Trial, comptime i: usize) []align(std.heap.page_size_min) u8 {
        return @alignCast(self.pages[i * ROOM ..][0..ROOM]);
    }

    fn expect(self: *Trial, comptime preset: usize, plain: []const u8) !usize {
        var sizes: [2]usize = undefined;
        const coded = self.pages[4 * ROOM - blockBound(plain.len) ..][0..blockBound(plain.len)];
        for (&sizes, [_]usize{ ROOM, 2 * ROOM - plain.len }) |*size, at| {
            const input = self.pages[at..][0..plain.len];
            @memcpy(input, plain);
            size.* = try self.coders[preset].block(input, coded);
            try std.testing.expectEqual(plain.len, try decode.block(coded[0..size.*], &self.output));
            try std.testing.expect(std.mem.eql(u8, plain, self.output[0..plain.len]));
        }
        try std.testing.expectEqual(sizes[0], sizes[1]);
        try std.testing.expect(sizes[0] <= wholeSize(plain.len));
        return sizes[0];
    }

    fn wholeSize(n: usize) usize {
        var header: [5]u8 = undefined;
        return writeSize(&header, n) + literalSize(n);
    }
};

fn sample(kind: enum { words, records, zeros, noise }, bytes: []u8) void {
    var prng = std.Random.DefaultPrng.init(93);
    const random = prng.random();
    for (bytes, 0..) |*byte, i| byte.* = switch (kind) {
        .words => "a few words that come again and again, "[(i + i / 100 * 7) % 39],
        .records => if (i % 12 < 3) random.int(u8) & 31 else @truncate(i % 12),
        .zeros => 0,
        .noise => random.int(u8),
    };
}

test "[property] - [snappy encode]: every literal count, copy length and distance reads back, exactly copied or not" {
    var plain: [70_000]u8 = undefined;
    sample(.noise, &plain);
    const Room = struct { coded: [150_000]u8, expected: [150_000]u8, output: [150_000]u8 };
    const room = try std.testing.allocator.create(Room);
    defer std.testing.allocator.destroy(room);
    const lens = [_]usize{ 4, 11, 12, 13, 60, 63, 64, 65, 67, 68, 69, 127, 128, 129, 132, 133, 200 };
    const far = [_]usize{ 1, 7, 2047, 2048, 2050 };
    const counts = [_]usize{ 255, 256, 257, 300, 65_535, 65_536, 65_537 };
    for (0..80 + counts.len) |round| {
        const count = if (round < 80) round else counts[round - 80];
        const before: usize = if (round >= 84) 65_535 else 2050;
        for (0..6) |i| {
            const len = lens[(round * 5 + i) % lens.len];
            const distance = if (round >= 84 and i % 2 == 0) 65_535 else far[(round + i) % far.len];
            inline for (.{ false, true }) |exact| {
                const whole = before + count + len + 5;
                const start = writeSize(&room.coded, whole);
                var elements: Elements = .{ .at = room.coded[start..].ptr };
                elements.last(plain[0..before]);
                const at = elements.at;
                @memset(room.coded[at - &room.coded ..][0 .. count + 300], 0xA5);
                elements.sequence(exact, plain[2000..].ptr, count, distance, len);
                const size = elements.at - at;
                const copied: usize = if (len < 12 and distance < 2048) 2 else 3;
                if (len <= 64) try std.testing.expectEqual(literalSize(count) + copied, size);
                for (elements.at[16..32]) |byte| try std.testing.expectEqual(0xA5, byte);
                elements.last("after");
                @memcpy(room.expected[0..before], plain[0..before]);
                @memcpy(room.expected[before..][0..count], plain[2000..][0..count]);
                for (before + count..before + count + len) |k| room.expected[k] = room.expected[k - distance];
                @memcpy(room.expected[before + count + len ..][0..5], "after");
                const n = try decode.block(room.coded[0 .. elements.at - &room.coded], &room.output);
                try std.testing.expect(std.mem.eql(u8, room.expected[0..whole], room.output[0..n]));
            }
        }
    }
}

test "[unit] - [snappy encode]: a literal's length takes no more bytes than it needs" {
    var plain: [65_537]u8 = undefined;
    var coded: [70_000]u8 = undefined;
    const counts = [_][2]usize{
        .{ 0, 0 },     .{ 1, 2 },     .{ 60, 61 },         .{ 61, 63 },
        .{ 256, 258 }, .{ 257, 260 }, .{ 65_536, 65_539 }, .{ 65_537, 65_541 },
    };
    for (counts) |count| {
        var elements: Elements = .{ .at = &coded };
        elements.last(plain[0..count[0]]);
        try std.testing.expectEqual(count[1], elements.at - &coded);
        try std.testing.expectEqual(count[1], literalSize(count[0]));
    }
}

test "[property] - [snappy encode]: no run of elements passes the bound, with the bytes a short copy spills" {
    var plain: [70_000]u8 = undefined;
    var coded: [80_000]u8 = undefined;
    sample(.noise, &plain);
    for ([_]usize{ 0, 1, 60, 61, 62, 256, 257, 300, 65_537 }) |count| {
        var elements: Elements = .{ .at = coded[writeSize(&coded, plain.len)..].ptr };
        var done: usize = 0;
        while (done + count + 4 <= plain.len) {
            elements.sequence(false, plain[done..].ptr, count, 3000, 4);
            done += count + 4;
            try std.testing.expect(elements.at - &coded + 16 + 5 <= blockBound(done));
        }
    }
}

test "[property] - [snappy encode]: every length reads back, never outgrows one literal, and touches nothing outside" {
    const trial = try Trial.init();
    defer trial.deinit();
    var plain: [70_000]u8 = undefined;
    inline for (.{ .words, .records, .zeros, .noise }) |kind| {
        sample(kind, &plain);
        inline for (0..3) |preset| {
            for (0..200) |len| _ = try trial.expect(preset, plain[0..len]);
            for ([_]usize{ 1024, 1025, 4096, 65_535, 65_536, 65_537, plain.len }) |len| {
                if (preset == 2 and len > 4096 and (kind != .words or len != plain.len)) continue;
                const size = try trial.expect(preset, plain[0..len]);
                try std.testing.expect(if (kind == .noise) size == Trial.wholeSize(len) else size < len / 2 + 50);
            }
        }
    }
}

test "[edge] - [snappy encode]: a block over 16 KiB that starts and ends in a repeat is read to its last byte, not past it" {
    const trial = try Trial.init();
    defer trial.deinit();
    var plain: [16_400]u8 = undefined;
    sample(.noise, &plain);
    for (plain[1..120], 0..) |*byte, i| byte.* = "ab"[i % 2];
    @memset(plain[1100..16_200], 0);
    for ([_]usize{ 8, 9, 15, 16, 17, 40 }) |len| {
        @memcpy(plain[plain.len - len ..], plain[1000..][0..len]);
        inline for (0..3) |preset| _ = try trial.expect(preset, &plain);
    }
}

fn smallest(plain: []const u8) usize {
    var after_copy: [201]usize = undefined;
    var any: [201]usize = undefined;
    @memset(after_copy[0 .. plain.len + 1], std.math.maxInt(usize) / 2);
    after_copy[0] = 0;
    for (0..plain.len + 1) |i| {
        any[i] = after_copy[i];
        for (0..i) |k| any[i] = @min(any[i], after_copy[k] + literalSize(i - k));
        if (i + 8 > plain.len) continue;
        var longest: usize = 0;
        for (0..i) |from| {
            var len: usize = 0;
            while (i + len < plain.len and plain[from + len] == plain[i + len]) len += 1;
            longest = @max(longest, len);
        }
        for (1..@min(longest, 64) + 1) |len| {
            const price: usize = if (len >= 4 and len <= 11) 2 else 3;
            after_copy[i + len] = @min(after_copy[i + len], any[i] + price);
        }
    }
    var header: [5]u8 = undefined;
    return writeSize(&header, plain.len) + any[plain.len];
}

test "[property] - [snappy encode]: short dense blocks are within 1.6% of the least, with no copy in the last 8 bytes" {
    const trial = try Trial.init();
    defer trial.deinit();
    var prng = std.Random.DefaultPrng.init(97);
    const random = prng.random();
    var plain: [200]u8 = undefined;
    var size: usize = 0;
    var least: usize = 0;
    for (0..240) |round| {
        const input = plain[0 .. 20 + random.uintLessThan(u32, 181)];
        for (input, 0..) |*byte, i| byte.* = switch (round % 4) {
            0 => "words come again, words come and words go; "[(i * 7 / 6 + random.uintLessThan(u32, 2)) % 43],
            1 => 'a' + random.uintLessThan(u8, 3),
            2 => if (i >= 9 and random.uintLessThan(u8, 9) != 0) input[i - 9] else random.int(u8),
            else => if (i % 8 < 2) random.int(u8) & 7 else 0,
        };
        size += try trial.expect(2, input);
        least += smallest(input);
    }
    try std.testing.expect(size >= least and size - least <= least / 62);
}

test "[regression] - [snappy encode]: a dense match found late after noise asks for no place ahead of its own" {
    const trial = try Trial.init();
    defer trial.deinit();
    var plain: [9000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(1_592_659);
    const random = prng.random();
    random.bytes(&plain);
    const period = 2 + random.uintLessThan(u32, 90);
    const start = plain.len - 400 + random.uintLessThan(u32, 100);
    const len = period + 66 + random.uintLessThan(u32, 100);
    for (plain[start + period ..][0 .. len - period], start + period..) |*byte, i| byte.* = plain[i - period];
    try std.testing.expect(try trial.expect(2, &plain) < plain.len);
}

test "[property] - [snappy encode]: prices as numbers of 8 bytes, with matches from far and near, shrink to 53.4%" {
    const coder = try std.testing.allocator.create(Dense);
    defer std.testing.allocator.destroy(coder);
    var prng = std.Random.DefaultPrng.init(1);
    var plain: [20_000]u8 = undefined;
    var coded: [blockBound(20_000)]u8 = undefined;
    for (0..plain.len / 8) |i| {
        const cents: f64 = @floatFromInt(prng.random().uintLessThan(u32, 20_000));
        std.mem.writeInt(u64, plain[8 * i ..][0..8], @bitCast(cents / 100), .little);
    }
    try std.testing.expect(try coder.block(&plain, &coded) * 1000 <= plain.len * 534);
}

test "[edge] - [snappy encode]: matches around 64 KiB of a longer block read back, and nothing before it is read" {
    const trial = try Trial.init();
    defer trial.deinit();
    const page = 1 << 16;
    const texts = [_][2][]const u8{
        .{ "12345678ab!--cdabc??", "12345678abcdabcdabcd" },
        .{ "pqrstuvw?!qrstuv??12345678op!", "12345678opqrstuvw!" },
    };
    var plain: [page + 100]u8 = undefined;
    for (page - 40..page + 8) |border| {
        @memset(&plain, 0);
        for (plain[border - 60 ..], 128..) |*byte, i| byte.* = @truncate(i);
        const text = texts[border % 2];
        @memcpy(plain[border - 60 ..][0..text[0].len], text[0]);
        @memcpy(plain[border - 10 ..][0..text[1].len], text[1]);
        _ = try trial.expect(1, &plain);
        if (border % 8 == 0) _ = try trial.expect(2, &plain);
    }
}

test "[edge] - [snappy encode]: a block whose only match makes it longer becomes one literal, and `shrink` gives up" {
    const trial = try Trial.init();
    defer trial.deinit();
    var noise: [700]u8 = undefined;
    var coded: [blockBound(noise.len)]u8 = undefined;
    sample(.noise, &noise);
    const most = literalSize(noise.len);
    var plain = noise;
    for (0..std.math.maxInt(u16)) |i| {
        plain = noise;
        plain[300 + i % 16 ..][0..4].* = plain[4..8].*;
        std.mem.writeInt(u16, plain[304 + i % 16 ..][0..2], @intCast(i), .little);
        if (trial.coders[0].shrink(&plain, &coded, most) == null) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(Trial.wholeSize(plain.len), try trial.expect(0, &plain));
    try std.testing.expect(trial.coders[0].shrink(&plain, &coded, most + 10).? > Trial.wholeSize(plain.len));
}

test "[edge] - [snappy encode]: an output below the bound is refused before anything is written" {
    const trial = try Trial.init();
    defer trial.deinit();
    var output: [blockBound(100)]u8 = undefined;
    const plain: [100]u8 = @splat('x');
    inline for (0..3) |preset| {
        @memset(&output, 0xA5);
        const less = output[0 .. output.len - 1];
        try std.testing.expectError(error.OutputTooSmall, trial.coders[preset].block(&plain, less));
        for (output) |byte| try std.testing.expectEqual(0xA5, byte);
        try std.testing.expect(try trial.coders[preset].block(&plain, &output) < 20);
    }
    try std.testing.expectEqual(std.math.maxInt(usize), blockBound(std.math.maxInt(usize)));
}
