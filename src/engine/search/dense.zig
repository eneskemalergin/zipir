//! The search for matches behind `dense`, over blocks that may refer to the 64 KiB before them. A row keeps the last
//! 128 places whose 4 bytes share a hash, with a tag for these 4 bytes and one for the 4 before them. A match longer
//! than a known one contains the 4 bytes that end one past it and what stands before those, so few places are left to
//! compare. Small inputs have chains instead. The tail of a match is a match, so of all ways to spend the same number
//! of bytes only the one that gets farthest counts, and of two that get as far the one inside a run of literals, if a
//! new run costs extra: one node for each price. The `Format` is the one of `search.zig` and says what its parts cost.
//! `STEPS` has pairs of a price in bytes and the longest match for it, `NEAR` may name a lower price for short matches
//! from nearby, and `literal(run)` is the price of the last literal of a run. That is one byte for each of the two
//! literals after a run shorter than `EASY`, if it has begun. There are 512 rows. `begin`, `block` and the window are
//! as in `even.zig`, but `slide` has to say when the window moved down by 64 KiB. Data that looks like noise is passed
//! over in growing steps. The nodes lie on the stack while a block is coded, about 17 KB.

const std = @import("std");
const copy = @import("../../kernel/copy.zig");
const compare = @import("compare.zig");

const read32 = compare.read32;
const read64 = compare.read64;

const PAGE = 1 << 16;
const LOG = 9;
const WAYS = 128;
const LEAST_LOG = 2;
const TAG_SHIFT = 32 - LOG - 8;
const ENOUGH = 256;
const STRETCH = 2048;
const ROUNDS = 4;
const FOUR_PRIME: u32 = 2654435761;
const BEFORE_PRIME: u32 = 0xE4B06CE7;
const KNOWN_BITS = [5]u8{ 0, 0xE0, 0xF8, 0xF8, 0xFF };
const VAIN_SHIFT = 18;
const VAIN_MOST = 1 << 13;
const NOISE_SHIFT = 14;
const NOISE_LEAST = 1 << 15;
const STEP_MOST = 1 << 10;
const REPEATED = 8;
const REPEATED_NEAR = 1 << 14;
const SMALL_LOG = 14;
const SPARSE_LOG = 3;
const SMALL_TRIES = 128;

const Match = struct { len: usize, distance: usize };
const Tags = @Vector(64, u8);
const Bytes16 = @Vector(16, u8);
const Words = @Vector(8, u32);

pub fn Dense(comptime Format: type) type {
    return struct {
        const Self = @This();
        const STEPS = Format.STEPS;
        const AHEAD = STEPS[STEPS.len - 1].price + 1;
        const REOPENS = Format.literal(1) > 1;
        const Node = struct { place: u16, from: u16, len: u16, distance: u16 };
        const Nodes = [STRETCH + STRETCH / 64 + AHEAD]Node;
        const Job = struct {
            base: [*]const u8,
            size: usize,
            last: usize,
            stop: usize,
            anchor: usize,
            out: *Format,
            nodes: *Nodes,
        };

        comptime {
            std.debug.assert(ENOUGH <= STEPS[STEPS.len - 1].longest);
        }

        memory: [@sizeOf(Rows)]u8 align(@alignOf(Rows)),
        small: bool,
        vain: usize,

        pub fn begin(self: *Self, most: usize) void {
            self.small = most <= 1 << SMALL_LOG;
            self.vain = 0;
            if (self.small) self.holding(Links).begin(most) else self.holding(Rows).begin(most);
        }

        pub fn slide(self: *Self) void {
            if (!self.small) self.holding(Rows).entered -|= PAGE;
        }

        pub fn block(self: *Self, window: []const u8, start: usize, out: *Format) void {
            std.debug.assert(!self.small or window.len <= 1 << SMALL_LOG);
            var nodes: Nodes = undefined;
            if (self.small) self.code(Links, window, start, out, &nodes) else self.code(Rows, window, start, out, &nodes);
        }

        inline fn holding(self: *Self, comptime Places: type) *Places {
            comptime std.debug.assert(@sizeOf(Places) <= @sizeOf(Rows) and @alignOf(Places) <= @alignOf(Rows));
            return @ptrCast(&self.memory);
        }

        noinline fn code(self: *Self, comptime Places: type, window: []const u8, start: usize, out: *Format, nodes: *Nodes) void {
            const places = self.holding(Places);
            const base = window.ptr;
            const size = window.len;
            const least = @max(Format.START, 8);
            if (size - start <= least) return out.end(base + start, size - start);
            var sink = out.*;
            var job: Job = .{
                .base = base,
                .size = size,
                .last = size - least,
                .stop = size - Format.LAST,
                .anchor = start,
                .out = &sink,
                .nodes = nodes,
            };
            var here = start;
            const noise = size - start >= NOISE_LEAST and isNoise(window[start..]);
            const shift: std.math.Log2Int(usize) = if (noise) NOISE_SHIFT else VAIN_SHIFT;
            const calm = @as(usize, 1) << (shift / 2);
            while (here <= job.last) {
                places.enter(base, here);
                const found = places.first(base, here, job.stop - here) orelse {
                    self.vain += 1;
                    here += 1;
                    if (self.vain < calm) continue;
                    self.vain = @min(self.vain, VAIN_MOST);
                    here += @min(self.vain * self.vain >> shift, STEP_MOST);
                    places.entered = @min(here, job.last);
                    continue;
                };
                const from = here - found.distance;
                const back = if (self.vain < calm) 0 else compare.before(base, here, from, here - job.anchor);
                self.vain = 0;
                here = self.take(Places, &job, here - back, .{ .len = found.len + back, .distance = found.distance });
            }
            sink.end(base + job.anchor, size - job.anchor);
            out.* = sink;
        }

        inline fn take(self: *Self, comptime Places: type, job: *Job, here: usize, found: Match) usize {
            const places = self.holding(Places);
            if (found.len >= ENOUGH) {
                self.write(Places, job, here, found);
                return here + found.len;
            }
            var early: [3]?Match = .{ found, null, null };
            var known: usize = 1;
            if (here - job.anchor < Format.EASY and found.len <= STEPS[0].longest and here + 2 <= job.last) {
                const len = found.len - @intFromBool(REOPENS and here != job.anchor);
                early[1] = places.longer(job.base, here + 1, len, job.stop - here - 1);
                known = 2;
                if (early[1] == null) {
                    early[2] = places.longer(job.base, here + 2, len, job.stop - here - 2);
                    known = 3;
                    if (early[2] == null) {
                        self.write(Places, job, here, found);
                        return here + found.len;
                    }
                }
            }
            return self.weigh(Places, job, here, early[0..known]);
        }

        noinline fn weigh(
            self: *Self,
            comptime Places: type,
            job: *Job,
            origin: usize,
            early: []const ?Match,
        ) usize {
            const places = self.holding(Places);
            const nodes = job.nodes;
            for (nodes[1..AHEAD]) |*node| node.place = 0;
            const literals: u16 = @intCast(@min(origin - job.anchor, PAGE - STRETCH));
            nodes[0] = .{ .place = 0, .from = 0, .len = 0, .distance = literals };
            var price: usize = 0;
            var place: usize = 0;
            var meet: usize = 0;
            var found = early[0];
            while (true) {
                const node = nodes[price];
                nodes[price + AHEAD].place = 0;
                const run: u16 = if (node.len == 0) node.distance + 1 else 1;
                const from: u16 = if (node.len == 0) node.from else @intCast(price);
                const next: u16 = @intCast(place + 1);
                arrive(nodes, price + Format.literal(run), .{ .place = next, .from = from, .len = 0, .distance = run });
                if (found) |match| {
                    const to = place + match.len;
                    if (match.len >= ENOUGH or to >= STRETCH) {
                        self.follow(Places, job, origin, price);
                        self.write(Places, job, origin + place, match);
                        return origin + to;
                    }
                    inline for (STEPS) |step| {
                        arrive(nodes, price + step.price, nodeOf(place, price, match, @min(match.len, step.longest)));
                        if (match.len <= step.longest) break;
                    }
                    if (@hasDecl(Format, "NEAR") and match.distance <= Format.NEAR.distance)
                        arrive(nodes, price + Format.NEAR.price, nodeOf(place, price, match, @min(match.len, Format.NEAR.longest)));
                    meet = @max(meet, to);
                }
                price += 1;
                while (nodes[price].place <= place) : (price += 1) nodes[price + AHEAD].place = 0;
                place = nodes[price].place;
                if (place >= meet) break;
                const here = origin + place;
                if (place < early.len) {
                    found = early[place];
                } else if (here <= job.last) {
                    places.enter(job.base, here);
                    found = places.longer(job.base, here, beyond(nodes, price, place) - place, job.stop - here);
                } else found = null;
            }
            self.follow(Places, job, origin, price);
            return origin + place;
        }

        inline fn nodeOf(place: usize, price: usize, match: Match, len: usize) Node {
            return .{
                .place = @intCast(place + len),
                .from = @intCast(price),
                .len = @intCast(len),
                .distance = @intCast(match.distance),
            };
        }

        inline fn arrive(nodes: *Nodes, price: usize, node: Node) void {
            const held = &nodes[price];
            const opens = REOPENS and node.len == 0 and held.len != 0;
            if (node.place > held.place or (opens and node.place == held.place)) held.* = node;
        }

        inline fn beyond(nodes: *const Nodes, price: usize, place: usize) usize {
            const far = @max(place + 4, reached(nodes, price, STEPS[0].price));
            return if (far - place < STEPS[0].longest) far else @max(far, reached(nodes, price, STEPS[1].price));
        }

        inline fn reached(nodes: *const Nodes, price: usize, comptime more: usize) usize {
            var far: usize = 0;
            inline for (1..more + 1) |j| {
                const node = &nodes[price + j];
                const closed = REOPENS and j < more and node.len != 0;
                far = @max(far, @as(usize, node.place) + more - j - @intFromBool(closed));
            }
            return far;
        }

        fn follow(self: *Self, comptime Places: type, job: *Job, origin: usize, to: usize) void {
            const nodes = job.nodes;
            var last: usize = to;
            var next: usize = 0;
            while (last != 0) {
                const node = nodes[last];
                if (node.len != 0) {
                    nodes[last].from = @intCast(next);
                    next = last;
                }
                last = node.from;
            }
            while (next != 0) {
                const node = nodes[next];
                const at = origin + node.place - node.len;
                self.write(Places, job, at, .{ .len = node.len, .distance = node.distance });
                next = node.from;
            }
        }

        inline fn write(self: *Self, comptime Places: type, job: *Job, at: usize, match: Match) void {
            const places = self.holding(Places);
            const literals = job.base + job.anchor;
            const count = at - job.anchor;
            if (at + 16 <= job.size) {
                @branchHint(.likely);
                job.out.sequence(false, literals, count, match.distance, match.len);
            } else job.out.sequence(true, literals, count, match.distance, match.len);
            job.anchor = at + match.len;
            if (match.len >= REPEATED and match.distance <= REPEATED_NEAR) {
                places.enter(job.base, at + 1);
                places.entered = @max(places.entered, job.anchor - Places.TAIL);
            }
        }
    };
}

fn isNoise(bytes: []const u8) bool {
    const PIECES = 8;
    const PIECE = 64;
    var counts: [256]u16 = @splat(0);
    for (0..PIECES) |i| {
        for (bytes[(bytes.len - PIECE) / (PIECES - 1) * i ..][0..PIECE]) |byte| counts[byte] += 1;
    }
    var squares: u32 = 0;
    for (counts) |count| squares += @as(u32, count) * count;
    const expected = PIECES * PIECE + PIECES * PIECE * PIECES * PIECE / 256;
    return squares < expected + expected / 2;
}

const Rows = struct {
    const Self = @This();
    const TAIL = 4;
    const Key = struct { row: usize, tag: u8, before: u8 };

    tags: [1 << LOG][WAYS]u8 align(64),
    befores: [1 << LOG][WAYS]u8 align(64),
    places: [1 << LOG][WAYS]u16 align(64),
    newest: [1 << LOG]u8,
    row_shift: u5,
    entered: usize,

    fn begin(self: *Self, most: usize) void {
        const log = std.math.clamp(std.math.log2_int_ceil(usize, most), LEAST_LOG + 7, LOG + 7) - 7;
        const rows = @as(usize, 1) << @intCast(log);
        copy.zero(std.mem.sliceAsBytes(self.tags[0..rows]));
        copy.zero(self.newest[0..rows]);
        self.row_shift = @intCast(32 - @as(u6, @intCast(log)));
        self.entered = 0;
    }

    inline fn first(self: *Self, base: [*]const u8, here: usize, limit: usize) ?Match {
        const key = self.keyOf(base, here);
        const low = self.fours(key, 0);
        const high = self.fours(key, 1);
        var marks = Marks.from(low, high, self.newest[key.row]);
        const places: [*]const u16 = &self.places[key.row];
        self.put(key, here);
        self.entered = here + 1;
        const at = base + here;
        const four = read32(at);
        const rest = (marks.now & (marks.now -% 1)) | (marks.later & (marks.later -% 1));
        const one = @min(distanceTo(here, places[marks.slot(marks.now)]), here);
        const two = @min(distanceTo(here, places[marks.slot(marks.later) ^ 64]), here);
        const equal = @intFromBool(read32(at - one) == four) | @intFromBool(read32(at - two) == four);
        if (equal | @intFromBool(rest != 0) == 0) return null;
        var best: Match = .{ .len = 3, .distance = 0 };
        var tail = at;
        var want = four;
        while (marks.take()) |slot| {
            const distance = distanceTo(here, places[slot]);
            if (read32(tail - distance) != want or distance == 0) continue;
            const len = compare.same(at, at - distance, limit);
            if (len <= best.len) continue;
            best = .{ .len = len, .distance = distance };
            if (len >= limit) return best;
            tail = at + len - 3;
            want = read32(tail);
        }
        if (best.distance == 0) return null;
        return self.longer(base, here, best.len, limit) orelse best;
    }

    inline fn longer(self: *Self, base: [*]const u8, here: usize, known: usize, limit: usize) ?Match {
        const at = base + here;
        const front = read64(at);
        var best: Match = .{ .len = known, .distance = 0 };
        for (0..ROUNDS) |_| {
            if (best.len >= limit or best.len >= ENOUGH) break;
            const ahead = best.len - 3;
            const was = best.len;
            const key = self.keyOf(base, here + ahead);
            const bits = KNOWN_BITS[@min(ahead, 4)];
            const low = self.eights(key, bits, 0);
            const high = self.eights(key, bits, 1);
            if (low | high == 0) break;
            var marks = Marks.from(low, high, self.newest[key.row]);
            const places: [*]const u16 = &self.places[key.row];
            while (marks.take()) |slot| {
                const distance = distanceTo(here + ahead, places[slot]);
                if (distance -% 1 >= here) continue;
                const equal: usize = @ctz(front ^ read64(at - distance)) / 8;
                if (equal <= best.len and equal < 8) continue;
                const more = if (equal < 8) 0 else compare.same(at + 8, at + 8 - distance, limit -| 8);
                const len = @min(equal + more, limit);
                if (len > best.len) best = .{ .len = len, .distance = distance };
            }
            if (best.len == was) break;
        }
        return if (best.distance == 0) null else best;
    }

    inline fn distanceTo(here: usize, place: u16) usize {
        return @as(u16, @truncate(here)) -% place;
    }

    const Marks = struct {
        now: u64,
        later: u64,
        turn: usize,

        inline fn from(low: u64, high: u64, newest: usize) Marks {
            const swap = newest & 64 != 0;
            const a = if (swap) high else low;
            const b = if (swap) low else high;
            const by: u6 = @truncate(newest);
            return .{ .now = a >> by | b << 1 << (63 - by), .later = b >> by | a << 1 << (63 - by), .turn = newest };
        }

        inline fn slot(self: *const Marks, half: u64) usize {
            return (@ctz(half) + self.turn) % WAYS;
        }

        inline fn take(self: *Marks) ?usize {
            if (self.now == 0) {
                if (self.later == 0) return null;
                self.now = self.later;
                self.later = 0;
                self.turn += 64;
            }
            const taken = self.slot(self.now);
            self.now &= self.now - 1;
            return taken;
        }
    };

    inline fn fours(self: *const Self, key: Key, comptime half: usize) u64 {
        const tags: Tags = self.tags[key.row][64 * half ..][0..64].*;
        return compare.marks(u64, tags == @as(Tags, @splat(key.tag)));
    }

    inline fn eights(self: *const Self, key: Key, bits: u8, comptime half: usize) u64 {
        const befores: Tags = self.befores[key.row][64 * half ..][0..64].*;
        const wanted = befores & @as(Tags, @splat(bits)) == @as(Tags, @splat(key.before & bits));
        return self.fours(key, half) & compare.marks(u64, wanted);
    }

    inline fn keyOf(self: *const Self, base: [*]const u8, here: usize) Key {
        var word: u64 = undefined;
        if (here >= 4) word = read64(base + here - 4) else {
            @branchHint(.unlikely);
            word = @as(u64, read32(base + here)) << 32;
            for (0..here) |j| word |= @as(u64, base[here - 1 - j]) << @intCast(24 - 8 * j);
        }
        const hash = @as(u32, @truncate(word >> 32)) *% FOUR_PRIME;
        const mixed = @byteSwap(@as(u32, @truncate(word))) *% BEFORE_PRIME;
        const before = mixed >> 29 | (mixed >> 11 & 0x18) | (mixed & 0xE0);
        const tag = @max(@as(u8, @truncate(hash >> TAG_SHIFT)), 1);
        return .{ .row = hash >> self.row_shift, .tag = tag, .before = @truncate(before) };
    }

    inline fn put(self: *Self, key: Key, here: usize) void {
        const slot = (self.newest[key.row] -% 1) % WAYS;
        self.newest[key.row] = slot;
        self.tags[key.row][slot] = key.tag;
        self.befores[key.row][slot] = key.before;
        self.places[key.row][slot] = @truncate(here);
    }

    inline fn enter(self: *Self, base: [*]const u8, to: usize) void {
        if (self.entered >= to) return;
        var here = self.entered;
        while (here + 8 <= to and here >= 4) : (here += 8) self.putEight(base, here);
        while (here < to) : (here += 1) self.putOne(base, here);
        self.entered = to;
    }

    fn putOne(self: *Self, base: [*]const u8, here: usize) void {
        self.put(self.keyOf(base, here), here);
    }

    fn putEight(self: *Self, base: [*]const u8, here: usize) void {
        const bytes: Bytes16 = base[here - 4 ..][0..16].*;
        const fours_of = compare.words(@shuffle(u8, bytes, undefined, FOURS));
        const before_of = compare.words(@shuffle(u8, bytes, undefined, BEFORES));
        const hash = fours_of *% @as(Words, @splat(FOUR_PRIME));
        const mixed = before_of *% @as(Words, @splat(BEFORE_PRIME));
        const rows: [8]u32 = hash >> @splat(self.row_shift);
        const tags: [8]u32 = @max(hash >> @splat(TAG_SHIFT) & @as(Words, @splat(0xFF)), @as(Words, @splat(1)));
        const nearest = mixed & @as(Words, @splat(0xE0));
        const next = mixed >> @splat(11) & @as(Words, @splat(0x18));
        const befores: [8]u32 = nearest | next | mixed >> @splat(29);
        for (rows, tags, befores, 0..) |row, tag, before, j| {
            self.put(.{ .row = row, .tag = @truncate(tag), .before = @truncate(before) }, here + j);
        }
    }
};

const Links = struct {
    const TAIL = 8;

    newest: [1 << SMALL_LOG]u16 align(64),
    older: [1 << SMALL_LOG]u16 align(64),
    shift: u5,
    entered: usize,

    fn begin(self: *Links, most: usize) void {
        const log = @min(std.math.log2_int_ceil(usize, @max(most, 1)) + SPARSE_LOG, SMALL_LOG);
        copy.zero(std.mem.sliceAsBytes(self.newest[0 .. @as(usize, 1) << @intCast(log)]));
        self.shift = @intCast(32 - @as(u6, @intCast(log)));
        self.entered = 0;
    }

    inline fn enter(self: *Links, base: [*]const u8, to: usize) void {
        while (self.entered < to) : (self.entered += 1) {
            const newest = &self.newest[self.slot(base, self.entered)];
            self.older[self.entered] = newest.*;
            newest.* = @intCast(self.entered + 1);
        }
    }

    inline fn slot(self: *const Links, base: [*]const u8, here: usize) usize {
        return (read32(base + here) *% FOUR_PRIME) >> self.shift;
    }

    inline fn first(self: *Links, base: [*]const u8, here: usize, limit: usize) ?Match {
        const newest = &self.newest[self.slot(base, here)];
        const next = newest.*;
        self.older[here] = next;
        newest.* = @intCast(here + 1);
        self.entered = here + 1;
        return if (next == 0) null else self.longest(next, base, here, 3, limit);
    }

    inline fn longer(self: *Links, base: [*]const u8, here: usize, known: usize, limit: usize) ?Match {
        if (known >= limit or here + known < self.entered + 3) return null;
        return self.longest(self.newest[self.slot(base, here + known - 3)], base, here, known, limit);
    }

    inline fn longest(self: *Links, newest: u16, base: [*]const u8, here: usize, known: usize, limit: usize) ?Match {
        const at = base + here;
        const ahead = known - 3;
        var best: Match = .{ .len = known, .distance = 0 };
        var next = newest;
        for (0..SMALL_TRIES) |_| {
            if (next <= ahead) break;
            const distance = here + ahead + 1 - next;
            next = self.older[next - 1];
            if (read32(at + best.len - 3 - distance) != read32(at + best.len - 3)) continue;
            const len = compare.same(at, at - distance, limit);
            if (len <= best.len) continue;
            best = .{ .len = len, .distance = distance };
            if (len >= limit or len >= ENOUGH) break;
        }
        return if (best.distance == 0) null else best;
    }
};

const FOURS = eightWords(.{ 4, 5, 6, 7 });
const BEFORES = eightWords(.{ 3, 2, 1, 0 });

fn eightWords(comptime first: [4]i32) [32]i32 {
    var at: [32]i32 = undefined;
    for (&at, 0..) |*to, i| to.* = first[i % 4] + @as(i32, i / 4);
    return at;
}

const Sequences = @import("../lz4/encode.zig").Sequences;
const readback = @import("readback.zig");

test "[property] - [dense]: every short length codes within the bound and reads nothing outside, whatever memory held" {
    try readback.shortBlocks(Dense(Sequences));
}

test "[edge] - [dense]: noise repeats up to 65,535 bytes back and no farther" {
    try readback.farBlocks(Dense(Sequences));
}

test "[edge] - [dense]: matches that meet around 64 KiB of a longer block read back, and nothing before it is read" {
    try readback.borderBlocks(Dense(Sequences));
}

test "[property] - [dense]: linked blocks of every length read back while the window slides, at little cost in size" {
    try readback.linkedBlocks(Dense(Sequences), &.{.copies}, 140_000);
}

test "[property] - [dense]: linked blocks of zeros, a pattern and noise read back while the window slides" {
    try readback.linkedBlocks(Dense(Sequences), &.{ .zeros, .pattern, .noise }, 140_000);
}

test "[property] - [dense]: linked blocks of text, numbers and matches without a gap read back at little cost in size" {
    try readback.linkedBlocks(Dense(Sequences), &.{ .text, .numbers, .overlaps }, 30_000);
}

test "[edge] - [dense]: a chain of matches longer than a stretch reads back, and so do short ones after 14 literals" {
    const plain = try std.testing.allocator.alloc(u8, 50_000);
    defer std.testing.allocator.free(plain);
    readback.fill(.chains, 90, plain);
    const sizes = try readback.blocks(Dense(Sequences), plain, &.{plain.len});
    try std.testing.expect(sizes.total < plain.len);
}

test "[property] - [dense]: short blocks stay within a quarter of a percent of the smallest their content can have" {
    const search = try std.testing.allocator.create(Dense(Sequences));
    defer std.testing.allocator.destroy(search);
    var plain: [180]u8 = undefined;
    var coded: [240]u8 = undefined;
    var size: usize = 0;
    var smallest: usize = 0;
    for (std.enums.values(readback.Sample)) |kind| {
        for (0..10) |seed| {
            readback.fill(kind, seed, &plain);
            for ([_]usize{ 13, 40, 97, 180 }) |len| {
                var sink: Sequences = .{ .at = &coded };
                search.begin(len);
                search.block(plain[0..len], 0, &sink);
                size += sink.at - &coded;
                smallest += readback.smallest(plain[0..len]);
            }
        }
    }
    try std.testing.expect(size >= smallest and size - smallest <= smallest / 400);
}
