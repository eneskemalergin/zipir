//! The search for matches behind `fast` of formats whose matches reach back less than 64 KiB. It hands out literal runs
//! and matches in order, and a `Format` writes them: a small struct that holds the place to write at. It declares
//! `START` and `LAST` (a match starts at least `START` bytes before the end and leaves the `LAST` bytes to literals),
//! `sequence(exact, literals, count, distance, len)` for a match of at least 4 bytes and the literals before it, and
//! `end(literals, count)` for what is left. Unless `exact`, `sequence` may read 16 bytes past its literals. A block
//! refers to nothing before it, so one input always gives the same bytes, and nothing outside the input is read. The
//! table holds places counted from a base, which moves on through a longer block: a place left behind becomes the base
//! itself, and nothing trusts an entry before its bytes are compared. Without a match the step from place to place
//! grows. From `NOISE` on it grows by a quarter and the base keeps less behind it, and with every move it starts there
//! again, so that data after noise is found. The last places of the input go on with the step reached, up to `START`.
//! The output needs room for the format's worst case.

const std = @import("std");
const compare = @import("search/compare.zig");
const copy = @import("../kernel/copy.zig");
const read32 = compare.read32;
const read64 = compare.read64;
const same = compare.same;

const PAGE = 1 << 16;
const KEPT = 48 << 10;
const KEPT_NOISE = 16 << 10;
const NOISE = 16;
const UNROLL = 8;
const NEAR = 20;
const HASH_BYTES = 6;
const HASH_PRIME: u64 = 227718039650203;

pub fn Fast(comptime Format: type) type {
    return struct {
        const Self = @This();
        const LOG = 12;
        const SHORT_LOG = 9;
        const SHORT_INPUT = 1 << 10;

        table: [1 << LOG]u16 align(64),

        comptime {
            std.debug.assert(UNROLL * NOISE * (NOISE + 1) / 2 >= SHORT_INPUT);
            std.debug.assert(NEAR - 11 >= Format.LAST);
        }

        const Place = struct { base: usize = 0, here: usize = 1, anchor: usize = 0, step: usize = 1 };
        const Match = struct { len: usize, next: u64 };

        pub fn block(self: *Self, input: []const u8, out: *Format) void {
            if (input.len <= SHORT_INPUT) self.code(SHORT_LOG, input, out) else self.code(LOG, input, out);
        }

        fn code(self: *Self, comptime log: u32, input: []const u8, out: *Format) void {
            const table = self.table[0 .. 1 << log];
            copy.zero(std.mem.sliceAsBytes(table));
            var place: Place = .{};
            const last = input.len -| NEAR;
            while (place.here <= last) {
                self.search(log, input, @min(last - place.base, PAGE - 1), &place, out);
                const reached = place.here - place.base;
                if (log == SHORT_LOG or reached < PAGE) break;
                const past = reached - @as(usize, if (place.step < NOISE) KEPT else KEPT_NOISE);
                copy.moveBack(table, @intCast(@min(past, PAGE - 1)));
                place.base += past;
            }
            self.finish(log, input, &place, out);
            out.end(input.ptr + place.anchor, input.len - place.anchor);
        }

        fn search(self: *Self, comptime log: u32, input: []const u8, last: usize, place: *Place, out: *Format) void {
            const base = input.ptr + place.base;
            const size = input.len - place.base - Format.LAST;
            var sink = out.*;
            var here = place.here - place.base;
            var anchor = input.ptr + place.anchor;
            var step = place.step;
            var word = read64(base + here);
            const short = log == SHORT_LOG;
            while (true) {
                var from = found: {
                    while (here + UNROLL * step <= last) : (step += if (short or step < NOISE) 1 else step / 4) {
                        inline for (0..UNROLL) |_| {
                            if (self.probe(log, base, here, word)) |from| break :found from;
                            here += step;
                            word = read64(base + here);
                        }
                    }
                    while (here <= last) : (here += step) {
                        if (self.probe(log, base, here, read64(base + here))) |from| break :found from;
                    }
                    break;
                };
                var match = measure(base, here, from, size, last);
                const next = here + match.len;
                if (from >= 8) {
                    const before = @clz(read64(base + here - 8) ^ read64(base + from - 8)) / 8;
                    const back = @min(before, base + here - anchor);
                    here -= back;
                    from -= back;
                }
                sink.sequence(false, anchor, base + here - anchor, here - from, next - here);
                here = next;
                anchor = base + here;
                word = match.next;
                while (here <= last) {
                    from = self.probe(log, base, here, word) orelse {
                        here += 1;
                        word >>= 8;
                        break;
                    };
                    match = measure(base, here, from, size, last);
                    sink.sequence(false, anchor, 0, here - from, match.len);
                    here += match.len;
                    anchor = base + here;
                    word = match.next;
                }
                step = 1;
            }
            out.* = sink;
            place.here = place.base + here;
            place.anchor = anchor - input.ptr;
            place.step = if (short) step else @min(step, NOISE);
        }

        inline fn measure(base: [*]const u8, here: usize, from: usize, size: usize, last: usize) Match {
            const first = read64(base + here + 4);
            const second = read64(base + here + 12);
            const low = first ^ read64(base + from + 4);
            if (low != 0) {
                const bits: u6 = @intCast(@ctz(low) & 56);
                return .{ .len = 4 + @as(usize, bits) / 8, .next = first >> bits | second << 1 << ~bits };
            }
            const high = second ^ read64(base + from + 12);
            const far = here + NEAR;
            const equal = if (high != 0)
                12 + @as(usize, @ctz(high)) / 8
            else
                NEAR + same(base + far, base + from + NEAR, size -| far);
            const len = @min(equal, size - here);
            return .{ .len = len, .next = if (here + len <= last) read64(base + here + len) else 0 };
        }

        inline fn probe(self: *Self, comptime log: u32, base: [*]const u8, here: usize, word: u64) ?usize {
            const slot = &self.table[hash(log, word)];
            const from: usize = slot.*;
            slot.* = @intCast(here);
            return if (read32(base + from) == @as(u32, @truncate(word))) from else null;
        }

        fn finish(self: *Self, comptime log: u32, input: []const u8, place: *Place, out: *Format) void {
            const base = input.ptr + place.base;
            const size = input.len - place.base;
            var here = place.here - place.base;
            var step = place.step;
            while (here + @max(Format.START, 8) <= size and here < PAGE) {
                const from = self.probe(log, base, here, read64(base + here)) orelse {
                    here += step;
                    continue;
                };
                const len = 4 + same(base + here + 4, base + from + 4, size - Format.LAST - here - 4);
                const anchor = input.ptr + place.anchor;
                out.sequence(true, anchor, base + here - anchor, here - from, len);
                here += len;
                step = 1;
                place.anchor = place.base + here;
            }
        }
    };
}

inline fn hash(comptime log: u32, word: u64) usize {
    return @intCast(((word << (64 - 8 * HASH_BYTES)) *% HASH_PRIME) >> (64 - log));
}

const Sequences = @import("lz4/encode.zig").Sequences;
const blockBound = @import("lz4/encode.zig").blockBound;

const Sample = enum { text, numbers, zeros, pattern, noise };

fn sample(kind: Sample, bytes: []u8) void {
    var random = std.Random.DefaultPrng.init(83);
    const r = random.random();
    const words = "the search finds matches where bytes repeat and hands out literals where they do not ";
    var at: usize = 0;
    switch (kind) {
        .noise => r.bytes(bytes),
        .zeros => @memset(bytes, 0),
        .pattern => for (bytes, 0..) |*byte, i| {
            byte.* = "abc"[i % 3];
        },
        .numbers => for (bytes, 0..) |*byte, i| {
            byte.* = if (i % 8 < 2) r.int(u8) & 15 else 0;
        },
        .text => while (at < bytes.len) {
            const from = r.uintLessThan(usize, words.len - 12);
            const n = @min(4 + r.uintLessThan(usize, 9), bytes.len - at);
            @memcpy(bytes[at..][0..n], words[from..][0..n]);
            at += n;
        },
    }
}

fn decoded(coded: []const u8, output: []u8) !usize {
    var in: usize = 0;
    var out: usize = 0;
    var matched: ?usize = null;
    while (true) {
        const token = coded[in];
        in += 1;
        const count = extended(token >> 4, coded, &in);
        @memcpy(output[out..][0..count], coded[in..][0..count]);
        in += count;
        out += count;
        if (in == coded.len) {
            if (matched) |at| try std.testing.expect(count >= Sequences.LAST and out - at >= Sequences.START);
            return out;
        }
        matched = out;
        const distance = std.mem.readInt(u16, coded[in..][0..2], .little);
        in += 2;
        try std.testing.expect(distance != 0 and distance <= out);
        for (0..4 + extended(token & 15, coded, &in)) |_| {
            output[out] = output[out - distance];
            out += 1;
        }
    }
}

fn extended(held: usize, coded: []const u8, in: *usize) usize {
    var sum = held;
    if (held == 15) while (true) {
        const more = coded[in.*];
        in.* += 1;
        sum += more;
        if (more != 255) break;
    };
    return sum;
}

const Room = struct {
    pages: []align(std.heap.page_size_max) u8,
    len: usize,

    fn init(len: usize) !Room {
        const inner = std.mem.alignForward(usize, len, std.heap.page_size_max);
        const pages = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), inner + 2 * std.heap.page_size_max);
        const room: Room = .{ .pages = pages, .len = inner };
        for (room.barriers()) |barrier| try std.process.protectMemory(barrier, .{});
        return room;
    }

    fn deinit(self: Room) void {
        for (self.barriers()) |barrier| std.process.protectMemory(barrier, .{ .read = true, .write = true }) catch unreachable;
        std.heap.page_allocator.free(self.pages);
    }

    fn barriers(self: Room) [2][]align(std.heap.page_size_min) u8 {
        return .{ @alignCast(self.pages[0..std.heap.page_size_max]), @alignCast(self.pages[std.heap.page_size_max + self.len ..]) };
    }

    fn first(self: Room, bytes: []const u8) []const u8 {
        const place = self.pages[std.heap.page_size_max..][0..bytes.len];
        @memcpy(place, bytes);
        return place;
    }

    fn last(self: Room, bytes: []const u8) []const u8 {
        const place = self.pages[std.heap.page_size_max + self.len - bytes.len ..][0..bytes.len];
        @memcpy(place, bytes);
        return place;
    }
};

const Trial = struct {
    search: Fast(Sequences),
    coded: [2][blockBound(6 * PAGE) + 32]u8,
    output: [6 * PAGE]u8,

    fn expect(self: *Trial, room: Room, plain: []const u8) !usize {
        var random = std.Random.DefaultPrng.init(84);
        var sizes: [2]usize = undefined;
        for (0..2) |i| {
            const input = if (i == 0) room.first(plain) else room.last(plain);
            const coded = self.coded[i][0 .. blockBound(plain.len) + 32];
            random.fill(std.mem.asBytes(&self.search.table));
            @memset(coded[blockBound(plain.len)..], 0xA5);
            var sink: Sequences = .{ .at = coded.ptr };
            self.search.block(input, &sink);
            sizes[i] = sink.at - coded.ptr;
            try std.testing.expect(sizes[i] <= blockBound(plain.len));
            for (coded[blockBound(plain.len)..]) |byte| try std.testing.expectEqual(0xA5, byte);
        }
        try std.testing.expect(std.mem.eql(u8, self.coded[0][0..sizes[0]], self.coded[1][0..sizes[1]]));
        try std.testing.expectEqual(plain.len, try decoded(self.coded[0][0..sizes[0]], &self.output));
        try std.testing.expect(std.mem.eql(u8, plain, self.output[0..plain.len]));
        return sizes[0];
    }
};

test "[property] - [search]: every short length codes within the bound, whatever the table held, and reads nothing outside" {
    const room = try Room.init(1100);
    defer room.deinit();
    const trial = try std.testing.allocator.create(Trial);
    defer std.testing.allocator.destroy(trial);
    var plain: [1100]u8 = undefined;

    for (std.enums.values(Sample)) |kind| {
        sample(kind, &plain);
        for (0..300) |len| _ = try trial.expect(room, plain[0..len]);
        for (1000..1040) |len| _ = try trial.expect(room, plain[0..len]);
    }
}

test "[edge] - [search]: a block that ends near a move of the base codes and reads nothing outside" {
    const room = try Room.init(4 * PAGE);
    defer room.deinit();
    const trial = try std.testing.allocator.create(Trial);
    defer std.testing.allocator.destroy(trial);
    const plain = try std.testing.allocator.alloc(u8, 4 * PAGE);
    defer std.testing.allocator.free(plain);

    for ([_]Sample{ .numbers, .pattern, .noise }) |kind| {
        sample(kind, plain);
        for ([_]usize{ PAGE - 1, PAGE, PAGE + 7, PAGE + 13, PAGE + 21, PAGE + 40, 2 * PAGE - KEPT + 25, 3 * PAGE + 1 }) |len| {
            _ = try trial.expect(room, plain[0..len]);
        }
    }
}

test "[property] - [search]: what repeats within 48 KiB is found across every move of the base" {
    const room = try Room.init(4 * PAGE);
    defer room.deinit();
    const trial = try std.testing.allocator.create(Trial);
    defer std.testing.allocator.destroy(trial);
    const plain = try std.testing.allocator.alloc(u8, 4 * PAGE);
    defer std.testing.allocator.free(plain);
    var body: [700]u8 = undefined;
    sample(.noise, &body);
    const count = plain.len / body.len;

    for ([_]usize{ 1, 20, 70 }) |keys| {
        for (0..count) |i| {
            const record = plain[i * body.len ..][0..body.len];
            record.* = body;
            var key = std.Random.DefaultPrng.init(i % keys);
            key.fill(record[0..8]);
            record[body.len / 2] = @truncate(i);
        }
        const size = try trial.expect(room, plain[0 .. count * body.len]);
        try std.testing.expect(size < body.len + 16 * count);
    }
}

test "[property] - [search]: text after noise of any length is found again when the base moves" {
    const room = try Room.init(6 * PAGE);
    defer room.deinit();
    const trial = try std.testing.allocator.create(Trial);
    defer std.testing.allocator.destroy(trial);
    const plain = try std.testing.allocator.alloc(u8, 6 * PAGE);
    defer std.testing.allocator.free(plain);

    sample(.text, plain[3 * PAGE ..]);
    const alone = try trial.expect(room, plain[3 * PAGE ..]);
    sample(.noise, plain[0 .. 3 * PAGE]);
    for ([_]usize{ 1000, 20_000, PAGE, 3 * PAGE }) |noise| {
        const both = try trial.expect(room, plain[3 * PAGE - noise ..]);
        try std.testing.expect(both < noise + alone + PAGE * 3 / 4);
    }
}

test "[edge] - [search]: a match reaches back over bytes that were skipped as part of an earlier match" {
    const room = try Room.init(200);
    defer room.deinit();
    const trial = try std.testing.allocator.create(Trial);
    defer std.testing.allocator.destroy(trial);
    var noise: [100]u8 = undefined;
    sample(.noise, &noise);

    for (0..6) |back| {
        var plain: [120]u8 = undefined;
        var writer = std.Io.Writer.fixed(&plain);
        const first = noise[0..29];
        const next = noise[30..50];
        try writer.writeAll(first);
        try writer.writeAll(first[9..]);
        try writer.writeAll(next);
        try writer.writeAll(first[first.len - back ..]);
        try writer.writeAll(next);
        try writer.writeAll(noise[60..72]);
        try std.testing.expectEqual(72, try trial.expect(room, writer.buffered()));
    }
}

test "[unit] - [search]: the length of a match and the word after it are right for every length" {
    var plain: [160]u8 = undefined;
    sample(.noise, &plain);
    const from = 3;
    const here = 60;
    for (4..56) |len| {
        sample(.noise, &plain);
        @memcpy(plain[here..][0..len], plain[from..][0..len]);
        plain[here + len] = plain[from + len] ^ 1;
        const match = Fast(Sequences).measure(&plain, here, from, plain.len, here + 50);
        try std.testing.expectEqual(len, match.len);
        if (len <= 50) try std.testing.expectEqual(read64(plain[here + len ..].ptr), match.next);
    }
}
