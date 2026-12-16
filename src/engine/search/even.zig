//! The search for matches behind `even`, over blocks that may refer to the 64 KiB before them. Two tables keep the most
//! recent place of 8 equal bytes and of 5. Whatever is better than the first match found runs across its end, so both
//! are asked again there and at every new end, `rounds` times at most. An input uses a quarter of its length of their
//! 65,536 places each, as a power of two, and 4,096 at least. In up to `SHORT_INPUT` bytes a second table costs more
//! than it finds. They use one, for 4 equal bytes, with two places for each byte, and a hit asks the next byte too. The
//! `Format` is the one of `search.zig`. `begin` comes before the first block and wherever nothing before may be
//! referred to. It takes the most bytes that can follow and chooses by them. A block is `window[start..]`, and matches
//! may refer to all of `window` in reach. Between two blocks the window may move down by 64 KiB if as much stays before
//! the next one, as places are kept modulo 64 KiB. Nothing trusts an entry before its bytes are compared. Near the end
//! of a match an entry can be later than the place that asks: in the first 64 KiB still a place in the window, after
//! them the difference may wrap, so it is checked first. Nothing outside the window is read, and the same blocks after
//! a `begin` always give the same bytes. The output needs room for the format's worst case.

const std = @import("std");
const copy = @import("../../kernel/copy.zig");
const compare = @import("compare.zig");

const read32 = compare.read32;
const read64 = compare.read64;

const PAGE = 1 << 16;
const EIGHT_PRIME: u64 = 0xCF1BBCDCB7A56463;
const FIVE_PRIME: u64 = 889523592379;
const FOUR_PRIME: u64 = 2654435761;
const LOG = 16;
const LEAST_LOG = 12;
const UNROLL = 4;
const ROOM = 32;
const LITERALS_MOST = 3;
const TAIL = 4;
const VAIN_SHIFT = 9;
const VAIN_MOST = 1 << 8;
const SHORT_LEAST_LOG = 8;
const SHORT_VAIN = 6;

pub fn Even(comptime Format: type, comptime rounds: comptime_int) type {
    return struct {
        const Self = @This();
        const Match = struct { at: usize, from: usize, len: usize };
        const Job = struct { base: [*]const u8, stop: usize, here: usize, anchor: usize };
        const SHORT_INPUT = if (rounds == 0) 4 << 10 else 2 << 10;

        long: [1 << LOG]u16 align(64),
        short: [1 << LOG]u16 align(64),
        shift: u6,
        is_short: bool,
        vain: u16,

        pub fn begin(self: *Self, most: usize) void {
            const bits: usize = std.math.log2_int_ceil(usize, @max(most, 1));
            self.is_short = most <= SHORT_INPUT;
            const log = if (self.is_short) @max(bits + 1, SHORT_LEAST_LOG) else std.math.clamp(bits - 2, LEAST_LOG, LOG);
            const slots = @as(usize, 1) << @intCast(log);
            copy.zero(std.mem.sliceAsBytes(self.short[0..slots]));
            if (!self.is_short) copy.zero(std.mem.sliceAsBytes(self.long[0..slots]));
            self.shift = @intCast(64 - @as(u7, @intCast(log)));
            self.vain = 0;
        }

        pub fn block(self: *Self, window: []const u8, start: usize, out: *Format) void {
            const size = window.len;
            const stop = size -| Format.LAST;
            const least: usize = if (self.is_short) 1 else 8;
            var job: Job = .{ .base = window.ptr, .stop = stop, .here = @max(start, least), .anchor = start };
            var sink = out.*;
            if (self.is_short) {
                self.searchShort(size, &job, &sink);
                self.finish(4, size, &job, &sink);
            } else {
                if (start < PAGE) self.search(true, @min(size, PAGE), &job, &sink);
                if (size > PAGE) self.search(false, size, &job, &sink);
                self.finish(5, size, &job, &sink);
            }
            sink.end(window.ptr + job.anchor, size - job.anchor);
            out.* = sink;
        }

        fn search(self: *Self, comptime first_page: bool, to: usize, whole: *Job, output: *Format) void {
            if (whole.here + ROOM > to) return;
            const limit = to - ROOM;
            var job = whole.*;
            var out = output.*;
            defer {
                whole.* = job;
                output.* = out;
            }
            const base = job.base;
            while (self.next(first_page, limit, &job)) |found| {
                const first = job.here;
                const back = compare.before(base, found.at, found.from, found.at - job.anchor);
                var match: Match = .{ .at = found.at - back, .from = found.from - back, .len = found.len + back };
                for (0..rounds) |_| {
                    if (match.at + match.len > limit) break;
                    match = self.across(first_page, 8, &job, match) orelse
                        self.across(first_page, 5, &job, match) orelse break;
                }
                const literals = base + job.anchor;
                out.sequence(false, literals, match.at - job.anchor, match.at - match.from, match.len);
                job.here = match.at + match.len;
                job.anchor = job.here;
                if (job.here > limit) return;
                self.enter(base, first + 1);
                inline for (1..TAIL + 1) |j| self.enter(base, job.here - j);
            }
        }

        fn searchShort(self: *Self, size: usize, whole: *Job, output: *Format) void {
            const last = size -| (ROOM + 1);
            var job = whole.*;
            var out = output.*;
            defer {
                whole.* = job;
                output.* = out;
            }
            const base = job.base;
            while (job.here <= last) {
                var tries: usize = 1 << SHORT_VAIN;
                var word = read64(base + job.here);
                var from = self.swapFour(job.here, word);
                while (read32(base + from) != @as(u32, @truncate(word))) {
                    job.here += tries >> SHORT_VAIN;
                    tries += 1;
                    if (job.here > last) return;
                    word = read64(base + job.here);
                    from = self.swapFour(job.here, word);
                }
                var match: Match = .{ .at = job.here, .from = from, .len = roomy(&job, job.here, from, 4) };
                const next_from = self.swapFour(job.here + 1, word >> 8);
                if (read32(base + next_from) == @as(u32, @truncate(word >> 8))) {
                    const len = roomy(&job, job.here + 1, next_from, 4);
                    if (len > match.len + 1) match = .{ .at = job.here + 1, .from = next_from, .len = len };
                }
                const back = compare.before(base, match.at, match.from, match.at - job.anchor);
                match = .{ .at = match.at - back, .from = match.from - back, .len = match.len + back };
                for (0..rounds) |_| {
                    if (match.at + match.len > last) break;
                    match = self.across(true, 4, &job, match) orelse break;
                }
                out.sequence(false, base + job.anchor, match.at - job.anchor, match.at - match.from, match.len);
                job.here = match.at + match.len;
                job.anchor = job.here;
                if (job.here > last) return;
                inline for (1..3) |j| self.short[self.slotOf(4, read64(base + job.here - j))] = @truncate(job.here - j);
            }
        }

        inline fn next(self: *Self, comptime first_page: bool, limit: usize, job: *Job) ?Match {
            const base = job.base;
            var here = job.here;
            var vain: usize = self.vain;
            defer {
                job.here = here;
                self.vain = @intCast(vain);
            }
            while (true) {
                const step = 1 + (vain * vain >> VAIN_SHIFT);
                if (here + UNROLL * step > limit) return null;
                inline for (0..UNROLL) |_| {
                    const word = read64(base + here);
                    const short = self.swapShort(first_page, here, word);
                    const long = self.swapLong(first_page, here, word);
                    const is_long = read64(base + long) == word;
                    const is_short = read32(base + short) == @as(u32, @truncate(word));
                    const from = if (is_long) long else short;
                    if ((is_short or is_long) and from != here) {
                        vain = 0;
                        if (!is_long) inline for (1..3) |j| {
                            if (self.later(first_page, here + j, job)) |match| return match;
                        };
                        return .{ .at = here, .from = from, .len = roomy(job, here, from, 0) };
                    }
                    here += step;
                }
                vain = @min(vain + 1, VAIN_MOST);
            }
        }

        inline fn later(self: *Self, comptime first_page: bool, here: usize, job: *const Job) ?Match {
            const word = read64(job.base + here);
            const from = self.swapLong(first_page, here, word);
            if (read64(job.base + from) != word or from == here) return null;
            return .{ .at = here, .from = from, .len = roomy(job, here, from, 8) };
        }

        inline fn across(
            self: *Self,
            comptime first_page: bool,
            comptime key: comptime_int,
            job: *const Job,
            match: Match,
        ) ?Match {
            const bytes = if (key == 8) 8 else 4;
            const base = job.base;
            const end = match.at + match.len;
            const at = end - (bytes - 1);
            const word = read64(base + at);
            const entry = if (key == 8) self.long[self.slotOf(8, word)] else self.short[self.slotOf(key, word)];
            const from: usize = if (first_page) entry else at -% (@as(u16, @truncate(at)) -% entry);
            const earlier = from < at;
            if (!first_page and !earlier) return null;
            const equal = switch (bytes) {
                8 => read64(base + from) == word,
                else => read32(base + from) == @as(u32, @truncate(word)),
            };
            if (!equal or !earlier) return null;
            const to = at + roomy(job, at, from, bytes);
            const begins = if (at <= job.anchor) job.anchor else at - compare.before(base, at, from, at - job.anchor);
            const literals = begins -| match.at;
            if (literals > LITERALS_MOST or to - end <= literals) return null;
            return .{ .at = begins, .from = begins - (at - from), .len = to - begins };
        }

        inline fn roomy(job: *const Job, at: usize, from: usize, comptime known: usize) usize {
            return known + compare.sameRoomy(job.base + at + known, job.base + from + known, job.stop - at - known);
        }

        fn finish(self: *Self, comptime key: comptime_int, size: usize, job: *Job, out: *Format) void {
            const base = job.base;
            while (job.here + @max(Format.START, 8) <= size) {
                const here = job.here;
                const word = read64(base + here);
                const slot = &self.short[self.slotOf(key, word)];
                const distance: usize = @as(u16, @truncate(here)) -% slot.*;
                slot.* = @truncate(here);
                if (distance -% 1 >= here or read32(base + here - distance) != @as(u32, @truncate(word))) {
                    job.here += 1;
                    continue;
                }
                const len = compare.same(base + here, base + here - distance, job.stop - here);
                out.sequence(true, base + job.anchor, here - job.anchor, distance, len);
                job.here += len;
                job.anchor = job.here;
            }
        }

        inline fn enter(self: *Self, base: [*]const u8, here: usize) void {
            const word = read64(base + here);
            self.short[self.slotOf(5, word)] = @truncate(here);
            self.long[self.slotOf(8, word)] = @truncate(here);
        }

        inline fn swapShort(self: *Self, comptime first_page: bool, here: usize, word: u64) usize {
            const slot = &self.short[self.slotOf(5, word)];
            defer slot.* = @truncate(here);
            return placeOf(first_page, here, slot.*);
        }

        inline fn swapLong(self: *Self, comptime first_page: bool, here: usize, word: u64) usize {
            const slot = &self.long[self.slotOf(8, word)];
            defer slot.* = @truncate(here);
            return placeOf(first_page, here, slot.*);
        }

        inline fn swapFour(self: *Self, here: usize, word: u64) usize {
            const slot = &self.short[self.slotOf(4, word)];
            defer slot.* = @truncate(here);
            return slot.*;
        }

        inline fn placeOf(comptime first_page: bool, here: usize, entry: u16) usize {
            return if (first_page) entry else here - (@as(u16, @truncate(here)) -% entry);
        }

        inline fn slotOf(self: *const Self, comptime key: comptime_int, word: u64) usize {
            const prime = switch (key) {
                4 => FOUR_PRIME,
                5 => FIVE_PRIME,
                else => EIGHT_PRIME,
            };
            return @intCast(((word << 64 - 8 * key) *% prime) >> self.shift);
        }
    };
}

const Sequences = @import("../lz4/encode.zig").Sequences;
const readback = @import("readback.zig");

test "[property] - [even]: every short length codes within the bound and reads nothing outside, whatever memory held" {
    try readback.shortBlocks(Even(Sequences, 4));
}

test "[edge] - [even]: noise repeats up to 65,535 bytes back and no farther" {
    try readback.farBlocks(Even(Sequences, 4));
}

test "[edge] - [even]: matches that meet around 64 KiB of a longer block read back, and nothing before it is read" {
    try readback.borderBlocks(Even(Sequences, 4));
}

test "[property] - [even]: linked blocks of every length read back while the window slides, at little cost in size" {
    try readback.linkedBlocks(Even(Sequences, 4), &.{ .copies, .zeros, .pattern, .noise }, 140_000);
}

test "[property] - [even]: linked blocks of text, numbers and matches without a gap read back at little cost in size" {
    try readback.linkedBlocks(Even(Sequences, 4), &.{ .text, .numbers, .overlaps }, 100_000);
}

test "[property] - [even]: short inputs read back at every length where the search changes, as one block and as three" {
    const lengths = [_]usize{ 34, 35, 128, 129, 2047, 2048, 2049, 4095, 4096, 4097 };
    var plain: [4097]u8 = undefined;
    var output: [4097]u8 = undefined;
    var coded: [5000]u8 = undefined;
    inline for (.{ 0, 4 }) |rounds| {
        const search = try std.testing.allocator.create(Even(Sequences, rounds));
        defer std.testing.allocator.destroy(search);
        for (std.enums.values(readback.Sample)) |kind| for (lengths) |len| {
            readback.fill(kind, len, plain[0..len]);
            for ([_][4]usize{ .{ 0, len, len, len }, .{ 0, len / 3, len - 9, len } }, [_]usize{ 1, 3 }) |ends, count| {
                @memset(std.mem.asBytes(search), 0xA5);
                search.begin(len);
                for (ends[0..count], ends[1..][0..count]) |from, to| {
                    var sink: Sequences = .{ .at = &coded };
                    search.block(plain[0..to], from, &sink);
                    try std.testing.expectEqual(to, try readback.read(coded[0 .. sink.at - &coded], &output, from));
                }
                try std.testing.expectEqualSlices(u8, plain[0..len], output[0..len]);
            }
        };
    }
}

test "[edge] - [even]: a short input can refer to its first bytes, and to four bytes that repeat between others" {
    const search = try std.testing.allocator.create(Even(Sequences, 4));
    defer std.testing.allocator.destroy(search);
    var coded: [1200]u8 = undefined;
    var plain: [1050]u8 = undefined;
    readback.fill(.noise, 5, &plain);
    plain[60..68].* = plain[1..9].*;
    for ([_]usize{ 120, plain.len }, [_]usize{ 118, 1000 }, 0..) |len, most, i| {
        const input = plain[0..len];
        if (i == 1) for (0..plain.len / 7) |k| {
            plain[7 * k ..][0..4].* = "fourbyteevery7th"[4 * (k * k % 4) ..][0..4].*;
        };
        search.begin(input.len);
        var sink: Sequences = .{ .at = &coded };
        search.block(input, 0, &sink);
        try std.testing.expect(sink.at - &coded <= most);
    }
}
