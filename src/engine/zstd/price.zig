//! Parses a small zstd block by price: of the ways to cover it with literals and matches it takes the cheapest found. A
//! `way` is the best one to a position so far, in one word: its price in 1/1024 bit over the distance and length of the
//! match that ends there, 0 for a literal, so the smaller word is the better way. A `state` holds the three repeat
//! offsets on that way and the length of its literal run. Each position offers its repeat offsets and, of the last 15
//! places in its row, the nearest with the same four bytes and those with the same fifth byte too, each at the lengths
//! up to `TAKE` that no nearer one reached. Where a longer match ends the parse goes on, unless a repeat offset gives
//! nearly the same one place later, and a position is passed over when the next one costs no `WORTH` more. Prices need
//! the counts of a block that does not exist yet. `Forecast` starts with those of a draft, an earlier parse, or of
//! literals alone if they are a sixteenth smaller, and wherever all ways meet, `REFRESH` bytes apart or more, what is
//! settled takes the draft's place. Nothing is kept between blocks, so a result depends on the block and its draft
//! alone. A search may read 4 bytes past the block, which never change the result.

const std = @import("std");
const encode = @import("encode.zig");
const match = @import("match.zig");
const read32 = @import("../search/compare.zig").read32;

pub const MAX = 1 << 12;

const REPEAT_MIN = 3;
const MATCH_MIN = 4;
const TAKE = 32;
const CLOSE = 16;
const WORTH = 1024;
const REFRESH = 512;
const RUNS = 64;
const RUN_AT = 48;
const REPEATS = (1 << RUN_AT) - 1;
const ROW = 16;
const ROWS_LOG_MIN = 4;
const ROWS_LOG_MAX = 9;
const ENTER_FIRST = 96;
const ENTER_LAST = 32;
const HASH_PRIME: u32 = 2654435761;
const SPARE = 8;
const NOWHERE = std.math.maxInt(i64);
const TOO_SHORT = 1 << 24;
const FROM = 1 << 16;

pub const Draft = struct { seqs: []const encode.Sequence, lits: []const u8, size: usize };

const Row = extern struct { tags: [ROW]u8, fifth: [ROW]u8, places: [ROW]u16 };

pub const Parser = struct {
    rows: [1 << ROWS_LOG_MAX]Row align(64),
    shift: u5,
    ways: [MAX + TAKE + SPARE]i64,
    states: [MAX + 1]u64,
    ends: [MAX / REPEAT_MIN + 1]u16,
    counts: encode.Counts,
    prices: encode.Counts,
    lengths: [TAKE + 1]i64,
    run_steps: [RUNS]u32,

    pub fn parse(self: *Parser, block: [*]const u8, size: u32, draft: Draft, store: *match.Store) u32 {
        std.debug.assert(size > 0 and size <= MAX);
        self.start(size, store.rep);
        var forecast: Forecast = .init(self, block[0..size], draft);
        var at: u32 = 0;
        var ends: usize = 0;
        while (true) {
            self.setPrices();
            const done = at;
            const due = if (size - at >= REFRESH + REFRESH / 2) at + REFRESH else size;
            at = self.walk(block, size, at, due);
            ends = self.settle(done, at, ends);
            if (at == size) break;
            forecast.settle(self, block, done, at, ends);
        }
        var anchor: u32 = 0;
        for (self.ends[0..ends]) |end| {
            const taken = matchOf(self.ways[end]);
            const from = end - taken.len;
            store.add(block[anchor..from], taken.distance, taken.len);
            anchor = end;
        }
        return anchor;
    }

    noinline fn walk(self: *Parser, block: [*]const u8, size: u32, from: u32, due: u32) u32 {
        const search_end = size -| (REPEAT_MIN - 1);
        const no_run = self.prices[encode.LL_AT];
        var at = from;
        var reach = from;
        var way = self.ways[at];
        var state = self.states[at];
        while (true) {
            const here = block + at;
            var next: i64 = NOWHERE;
            var step: u32 = 1;
            if (at >= search_end or self.ways[at + 1] >> 32 > (way >> 32) + WORTH) {
                self.states[at] = state;
                const price: u32 = @intCast(way >> 32);
                next = pack(price + self.prices[here[0]] +% self.runStep(@intCast(state >> RUN_AT)), 0, 0);
                if (at < search_end) {
                    const found = self.tryMatches(here, at, size, price + no_run, state);
                    reach = @max(reach, at + found.longest);
                    if (found.stop != 0 and (found.repeats or !repeatsSoon(here, at, size, found.longest, state))) {
                        @branchHint(.unlikely);
                        next = NOWHERE;
                        step = found.stop;
                        self.enterRange(block, at + 1, @min(at + step, search_end));
                    }
                }
            } else self.enter(self.key(here), at, here[4]);
            at += step;
            way = self.ways[at];
            if (next <= way) {
                way = next;
                self.ways[at] = way;
                state += 1 << RUN_AT;
            } else {
                const taken = matchOf(way);
                state = turned(self.states[at - taken.len], taken.distance);
            }
            if (at >= due and (at >= reach or at == size)) {
                self.states[at] = state;
                return at;
            }
        }
    }

    fn start(self: *Parser, size: u32, rep: [3]u32) void {
        const bits = 32 - @clz(@max(size, 2) - 1);
        const rows_log = std.math.clamp(bits -| 3, ROWS_LOG_MIN, ROWS_LOG_MAX);
        self.shift = @intCast(32 - 8 - rows_log);
        for (self.rows[0 .. @as(usize, 1) << @intCast(rows_log)]) |*row| row.tags = @as(@Vector(ROW, u8), @splat(0));
        var i: usize = 0;
        while (i <= size) : (i += SPARE) self.ways[i..][0..SPARE].* = @splat(NOWHERE);
        self.ways[0] = pack(FROM, 0, 0);
        self.states[0] = rep[0] | @as(u64, rep[1]) << 16 | @as(u64, rep[2]) << 32;
    }

    fn setPrices(self: *Parser) void {
        encode.priceCounts(&self.counts, &self.prices);
        for (&self.lengths, 0..) |*packed_price, len| {
            const price = if (len < REPEAT_MIN) TOO_SHORT else self.prices[encode.ML_AT + @as(usize, encode.mlCode(@intCast(len - encode.MIN_MATCH)))];
            packed_price.* = pack(price, 0, @intCast(len));
        }
        for (&self.run_steps, 0..) |*step, run| step.* = self.longRunStep(@intCast(run));
    }

    inline fn runStep(self: *const Parser, run: u32) u32 {
        return if (run < RUNS) self.run_steps[run] else self.longRunStep(run);
    }

    fn longRunStep(self: *const Parser, run: u32) u32 {
        return self.prices[encode.LL_AT + @as(usize, encode.llCode(run + 1))] -% self.prices[encode.LL_AT + @as(usize, encode.llCode(run))];
    }

    const Found = struct { longest: u32 = 0, stop: u32 = 0, repeats: bool = false };

    inline fn tryMatches(self: *Parser, here: [*]const u8, at: u32, size: u32, base: u32, state: u64) Found {
        var found: Found = .{};
        const tries = repeatsOf(state);
        const word = read32(here);
        inline for (0..3) |k| {
            const distance: u32 = @truncate(tries >> 16 * k & 0xFFFF);
            if (distance -% 1 < at and (read32(here - distance) ^ word) << 8 == 0) {
                const len: u32 = @intCast(match.count(here, here - distance, size - at));
                const price = base + self.prices[encode.OF_AT + @as(usize, @intFromBool(k > 0))];
                self.offer(at, REPEAT_MIN, len, distance, price, &found);
            }
        }
        found.repeats = found.stop != 0;
        const v = self.key(here);
        const row = &self.rows[v >> 8];
        var hits = std.math.rotr(u16, equal(&row.tags, tagOf(v)) & 0xFFFE, row.tags[0]);
        if (hits != 0) {
            const longer = std.math.rotr(u16, equal(&row.fifth, here[4]), row.tags[0]);
            var longest: u32 = MATCH_MIN - 1;
            hits &= longer | (hits & -%hits);
            while (hits != 0) : (hits &= hits - 1) {
                const place: u32 = row.places[(row.tags[0] +% @ctz(hits)) & (ROW - 1)];
                const from = here - (at - place);
                if (read32(from + longest - 3) != read32(here + longest - 3)) continue;
                const len: u32 = @intCast(match.count(here, from, size - at));
                if (len <= longest) continue;
                const distance = at - place;
                const price = base + self.prices[encode.OF_AT + @as(usize, encode.ofCode(distance + 3))];
                self.offer(at, longest + 1, len, distance, price, &found);
                longest = len;
            }
        }
        self.enter(v, at, here[4]);
        return found;
    }

    inline fn offer(self: *Parser, at: u32, from: u32, len: u32, distance: u32, price: u32, found: *Found) void {
        if (from <= TAKE) self.relax(at, from, @min(len, TAKE), distance, price);
        if (len >= TAKE) {
            const whole = price + self.prices[encode.ML_AT + @as(usize, encode.mlCode(len - encode.MIN_MATCH))];
            self.ways[at + len] = @min(self.ways[at + len], pack(whole, distance, len));
            if (len > found.longest + CLOSE or found.stop == 0) found.stop = len else if (len + CLOSE >= found.longest) found.stop = @min(found.stop, len);
        }
        found.longest = @max(found.longest, len);
    }

    inline fn relax(self: *Parser, at: u32, from: u32, to: u32, distance: u32, price: u32) void {
        const V = @Vector(4, i64);
        const base: V = @splat(pack(price, distance, 0));
        var len = to - 3;
        while (true) : (len -|= 4) {
            const ways = self.ways[at + len ..][0..4];
            ways.* = @min(@as(V, ways.*), base + @as(V, self.lengths[len..][0..4].*));
            if (len <= from) return;
        }
    }

    inline fn key(self: *const Parser, here: [*]const u8) u32 {
        return (read32(here) *% HASH_PRIME) >> self.shift;
    }

    inline fn enter(self: *Parser, v: u32, at: u32, fifth: u8) void {
        const row = &self.rows[v >> 8];
        const head = if (row.tags[0] <= 1) ROW - 1 else row.tags[0] - 1;
        row.tags[0] = head;
        row.tags[head] = tagOf(v);
        row.fifth[head] = fifth;
        row.places[head] = @intCast(at);
    }

    fn enterRange(self: *Parser, block: [*]const u8, from: u32, to: u32) void {
        var at = from;
        while (at < to) : (at += 1) {
            if (at - from == ENTER_FIRST) at = @max(at, to - @min(to, ENTER_LAST));
            self.enter(self.key(block + at), at, block[at + 4]);
        }
    }

    fn settle(self: *Parser, from: u32, to: u32, before: usize) usize {
        var n = before;
        var at = to;
        while (at > from) {
            const taken = matchOf(self.ways[at]);
            if (taken.len == 0) {
                at -|= @intCast(self.states[at] >> RUN_AT);
                continue;
            }
            self.ends[n] = @intCast(at);
            n += 1;
            at -= taken.len;
        }
        std.mem.reverse(u16, self.ends[before..n]);
        return n;
    }
};

inline fn tagOf(v: u32) u8 {
    return @max(@as(u8, @truncate(v)), 1);
}

inline fn pack(price: u32, distance: u32, len: u32) i64 {
    return @as(i64, price) << 32 | distance << 16 | len;
}

inline fn matchOf(way: i64) struct { distance: u32, len: u32 } {
    const link: u32 = @truncate(@as(u64, @bitCast(way)));
    return .{ .distance = link >> 16, .len = link & 0xFFFF };
}

inline fn equal(bytes: *const [ROW]u8, byte: u8) u16 {
    return @bitCast(@as(@Vector(ROW, u8), bytes.*) == @as(@Vector(ROW, u8), @splat(byte)));
}

inline fn repeatsOf(state: u64) u64 {
    return if (state >> RUN_AT != 0) state & REPEATS else state >> 16 | (state -% 1 & 0xFFFF) << 32;
}

inline fn turned(state: u64, distance: u32) u64 {
    if (state >> RUN_AT != 0 and distance == state & 0xFFFF) return state & REPEATS;
    const kept: u64 = if (distance == state >> 16 & 0xFFFF) state & 0xFFFF_0000_0000 else (state & 0xFFFF_0000) << 16;
    return kept | (state & 0xFFFF) << 16 | distance;
}

fn offBase(state: u64, distance: u32) u32 {
    for (0..3) |k| if (repeatsOf(state) >> @intCast(16 * k) & 0xFFFF == distance) return @intCast(k + 1);
    return distance + 3;
}

fn repeatsSoon(here: [*]const u8, at: u32, size: u32, longest: u32, state: u64) bool {
    for (0..3) |k| {
        const distance: u32 = @truncate(state >> @intCast(16 * k) & 0xFFFF);
        if (distance -% 1 >= at) continue;
        if (read32(here + longest - 4 - distance) != read32(here + longest - 4)) continue;
        if (match.count(here + 1, here + 1 - distance, size - at - 1) + 1 >= longest) return true;
    }
    return false;
}

const Forecast = struct {
    seqs: []const encode.Sequence,
    lits: []const u8,
    literals_only: bool,
    at: u32,
    anchor: u32,
    ends: usize,

    fn init(parser: *Parser, block: []const u8, draft: Draft) Forecast {
        const counts = &parser.counts;
        counts.* = encode.START;
        encode.histogram(counts[0..256], block);
        const plain = encode.literalSize(counts[0..256]);
        const literals_only = plain + plain / 16 < draft.size;
        if (!literals_only) {
            encode.histogram(counts[0..256], draft.lits);
            for (draft.seqs) |q| count(counts, q, 1);
        }
        return .{ .seqs = draft.seqs, .lits = draft.lits, .literals_only = literals_only, .at = 0, .anchor = 0, .ends = 0 };
    }

    fn settle(self: *Forecast, parser: *Parser, block: [*]const u8, from: u32, to: u32, ends: usize) void {
        const counts = &parser.counts;
        if (self.literals_only) {
            for (block[from..to]) |byte| counts[byte] -= 1;
        } else while (self.seqs.len > 0 and self.at < to) {
            const q = self.seqs[0];
            for (self.lits[0..q.lit_len]) |byte| counts[byte] -= 1;
            count(counts, q, std.math.maxInt(u32));
            self.seqs = self.seqs[1..];
            self.lits = self.lits[q.lit_len..];
            self.at += @as(u32, q.lit_len) + q.ml_base + encode.MIN_MATCH;
        }
        for (parser.ends[self.ends..ends]) |end| {
            const taken = matchOf(parser.ways[end]);
            const start = end - taken.len;
            for (block[self.anchor..start]) |byte| counts[byte] += 1;
            count(counts, .{
                .off_base = offBase(parser.states[start], taken.distance),
                .lit_len = @intCast(start - self.anchor),
                .ml_base = @intCast(taken.len - encode.MIN_MATCH),
            }, 1);
            self.anchor = end;
        }
        self.ends = ends;
    }
};

fn count(counts: *encode.Counts, q: encode.Sequence, by: u32) void {
    counts[encode.LL_AT + @as(usize, encode.llCode(q.lit_len))] +%= by;
    counts[encode.ML_AT + @as(usize, encode.mlCode(q.ml_base))] +%= by;
    counts[encode.OF_AT + @as(usize, encode.ofCode(q.off_base))] +%= by;
}

test "[property] - [zstd price]: repeat offsets turn and are named as the sequence store does it" {
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    var seqs: [4000]encode.Sequence = undefined;
    var lits: [8 * seqs.len + 32]u8 = undefined;
    var store: match.Store = .{ .seqs = &seqs, .lits = &lits, .rep = .{ 1, 4, 8 } };
    var state: u64 = 1 | 4 << 16 | 8 << 32;
    var named: usize = 0;
    for (&seqs) |*q| {
        const run = r.uintLessThan(u32, 3);
        state += @as(u64, run) << RUN_AT;
        const near: u32 = @truncate(repeatsOf(state) >> 16 * r.uintLessThan(u6, 3) & 0xFFFF);
        const distance = if (r.boolean() and near != 0) near else 1 + r.uintLessThan(u32, 40);
        const name = offBase(state, distance);
        store.add(lits[0..run], distance, 4);
        try std.testing.expectEqual(q.off_base, name);
        named += @intFromBool(name <= 3);
        state = turned(state, distance);
        for (store.rep, 0..) |repeat, k| try std.testing.expectEqual(repeat, state >> @intCast(16 * k) & 0xFFFF);
    }
    try std.testing.expect(named > 2000 and named < 4000);
}
