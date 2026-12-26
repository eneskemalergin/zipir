//! zstd match finding over a two-segment history, following libzstd 1.5.7 (BSD; notice in `NOTICE`). Input positions
//! are `u32` indices from the frame start; before they run out, `lower` moves them down by a multiple of 2 MiB.
//! `History` maps an index to the ring: indices from `prefix_lo` up sit at `ring[index - prefix_base]`, those in
//! `[ext_lo, prefix_lo)` at `ring[index - ext_base]`; a match into the older segment is counted across its end into the
//! prefix. Finders append to a `Store` and leave the block's trailing literals to the caller; hash tables are cleared
//! only when a frame starts or its key length turns: an index below the history's low bound reads as empty. From 8192
//! rows up, `Lazy` keeps sixteen 32-bit entries a row, one cache line: an 11-bit tag over the low `POSITION_BITS` of an
//! index, so a candidate is under 2 MiB away, and its bytes decide; smaller tables keep one-byte tags beside whole
//! indices. `Store.lits` and the ring need 32 bytes of slack for 16-byte copies. Two key lengths share `Lazy`'s table:
//! on blocks 2 to 5 and 8 of every 64 a search counts the entries with its tag, and `blockDone` turns `key.long` on
//! over 7 with repeat offsets under a tenth of the sequences, or over 10, and off under `back_line`, 4.4 until a turn
//! off is undone by the next count, then lower. `refill` then enters the newer segment again.

const std = @import("std");
const compare = @import("../search/compare.zig");
const encode = @import("encode.zig");
const read32 = compare.read32;
const read64 = compare.read64;
const copy = @import("../../kernel/copy.zig");

pub const History = struct {
    ring: []u8,
    prefix_lo: u32,
    prefix_base: u32,
    ext_lo: u32,
    ext_base: u32,
    window: u32,
    base: [*]u8,

    pub inline fn at(self: *const History, index: u32) [*]const u8 {
        return self.ring.ptr + (index - (if (index >= self.prefix_lo) self.prefix_base else self.ext_base));
    }

    pub inline fn prefix(self: *const History, index: u32) [*]u8 {
        return self.base + index;
    }

    pub inline fn low(self: *const History, current: u32) u32 {
        const reach = current -| self.window;
        const floor = if (self.ext_lo < self.prefix_lo) self.ext_lo else self.prefix_lo;
        return @max(reach, floor);
    }
};

pub const Store = struct {
    seqs: []encode.Sequence,
    lits: []u8,
    n: usize = 0,
    lit_len: usize = 0,
    rep: [3]u32,
    long: encode.Long = .none,
    long_at: usize = 0,

    pub inline fn add(self: *Store, literals: []const u8, offset: u32, match_len: u32) void {
        const dst = self.lits.ptr + self.lit_len;
        var i: usize = 0;
        while (i < literals.len) : (i += 16) {
            const v: @Vector(16, u8) = (literals.ptr + i)[0..16].*;
            (dst + i)[0..16].* = v;
        }
        self.lit_len += literals.len;
        const ll: u32 = @intCast(literals.len);
        var off_base: u32 = undefined;
        if (ll != 0) {
            if (offset == self.rep[0]) {
                off_base = 1;
            } else if (offset == self.rep[1]) {
                off_base = 2;
                self.rep = rotate(self.rep, offset, false);
            } else if (offset == self.rep[2]) {
                off_base = 3;
                self.rep = rotate(self.rep, offset, true);
            } else {
                off_base = offset + 3;
                self.rep = rotate(self.rep, offset, true);
            }
        } else {
            if (offset == self.rep[1]) {
                off_base = 1;
                self.rep = rotate(self.rep, offset, false);
            } else if (offset == self.rep[2]) {
                off_base = 2;
                self.rep = rotate(self.rep, offset, true);
            } else if (offset == self.rep[0] -% 1 and offset != 0) {
                off_base = 3;
                self.rep = rotate(self.rep, offset, true);
            } else {
                off_base = offset + 3;
                self.rep = rotate(self.rep, offset, true);
            }
        }
        const ml_base = match_len - encode.MIN_MATCH;
        if (ll > 0xFFFF or ml_base > 0xFFFF) {
            @branchHint(.unlikely);
            self.long = if (ll > 0xFFFF) .lit else .match;
            self.long_at = self.n;
        }
        self.seqs[self.n] = .{ .off_base = off_base, .lit_len = @truncate(ll), .ml_base = @truncate(ml_base) };
        self.n += 1;
    }
};

fn rotate(rep: [3]u32, offset: u32, drop_third: bool) [3]u32 {
    const r0 = rep[0];
    const r1 = rep[1];
    const r2 = rep[2];
    return if (drop_third) .{ offset, r0, r1 } else .{ offset, r0, r2 };
}

pub inline fn count(a: [*]const u8, b: [*]const u8, limit: usize) usize {
    var n: usize = 0;
    if (limit >= 8) {
        const x = read64(a) ^ read64(b);
        if (x != 0) return @ctz(x) >> 3;
        n = 8;
        while (n + 32 <= limit) {
            const va: @Vector(32, u8) = (a + n)[0..32].*;
            const vb: @Vector(32, u8) = (b + n)[0..32].*;
            const same: u32 = @bitCast(va == vb);
            if (same != 0xFFFF_FFFF) return n + @ctz(~same);
            n += 32;
        }
    }
    while (n + 8 <= limit) {
        const x = read64(a + n) ^ read64(b + n);
        if (x != 0) return n + (@ctz(x) >> 3);
        n += 8;
    }
    while (n < limit and a[n] == b[n]) n += 1;
    return n;
}

inline fn hash(p: [*]const u8, comptime bytes: u32, comptime log: u32) usize {
    const primes = [_]u64{ 0, 0, 0, 0, 0, 889523592379, 227718039650203, 58295818150454627, 0xCF1BBCDCB7A56463 };
    comptime std.debug.assert(bytes >= 5 and bytes <= 8);
    return @intCast(((read64(p) << (64 - 8 * bytes)) *% primes[bytes]) >> (64 - log));
}

fn lowerTable(table: []u32, by: u32) void {
    for (table) |*index| index.* -|= by;
}

pub fn Fast(comptime log: u32, comptime min_match: u32) type {
    return struct {
        const Self = @This();
        pub const SIZE = @as(usize, 1) << log;
        const STEP_INCR = 128;

        table: [SIZE]u32,

        pub fn clear(self: *Self) void {
            copy.zero(std.mem.asBytes(&self.table));
        }

        pub fn lower(self: *Self, by: u32) void {
            lowerTable(&self.table, by);
        }

        inline fn at(base: [*]const u8, index: u32) [*]const u8 {
            return base + index;
        }

        inline fn same(h: *const History, base: [*]const u8, ip: u32, from: u32) bool {
            const older = from < h.prefix_lo;
            const bytes = if (older) @as([*]const u8, @ptrFromInt(@intFromPtr(h.ring.ptr) -% h.ext_base)) else base;
            return read32(at(bytes, from)) == read32(at(base, ip)) and (!older or from + 4 <= h.prefix_lo);
        }

        inline fn found(comptime two: bool, h: *const History, base: [*]const u8, ip: u32, cand: u32, lo: u32, plo: u32) bool {
            if (!two) return ip -% cand -% 1 < ip - plo and read32(at(base, cand)) == read32(at(base, ip));
            return ip -% cand -% 1 < ip - lo and same(h, base, ip, cand);
        }

        inline fn length(comptime two: bool, h: *const History, ip: u32, cand: u32, end: u32) u32 {
            if (!two or cand >= h.prefix_lo) return @intCast(4 + count(h.prefix(ip + 4), h.prefix(cand + 4), end - ip - 4));
            const room = @min(h.prefix_lo - cand, end - ip);
            var len = count(h.prefix(ip), h.at(cand), room);
            if (len == h.prefix_lo - cand) len += count(h.prefix(ip + @as(u32, @intCast(len))), h.prefix(h.prefix_lo), end - ip - len);
            return @intCast(len);
        }

        pub noinline fn parse(self: *Self, comptime two: bool, history: *const History, start: u32, end: u32, store: *Store) u32 {
            const local = history.*;
            const h = &local;
            var anchor = start;
            if (end - start < 16) return anchor;
            const limit = end - 8;
            const lo = h.low(end);
            const plo = @max(lo, h.prefix_lo);
            const base: [*]const u8 = h.ring.ptr - h.prefix_base;
            var ip0 = start;
            var rep1 = store.rep[0];
            var rep2 = store.rep[1];
            const max_rep = ip0 -| lo;
            const usable1 = rep1 <= max_rep;
            const usable2 = rep2 <= max_rep;
            if (!usable1) rep1 = 0;
            if (!usable2) rep2 = 0;
            outer: while (true) {
                var step: u32 = 2;
                var next_step = ip0 + STEP_INCR;
                var ip2 = ip0 + step;
                if (ip2 + 1 >= limit) break;
                var hash0 = hash(at(base, ip0), min_match, log);
                var hash1 = hash(at(base, ip0 + 1), min_match, log);
                var cand = self.table[hash0];
                var match_ip: u32 = undefined;
                var match_from: u32 = undefined;
                var rep_hit = false;
                const rep_mask: u32 = @intFromBool(rep1 == 0);
                search: while (true) {
                    self.table[hash0] = ip0;
                    const rep_hit_now = if (two)
                        rep1 != 0 and same(h, base, ip2, ip2 - rep1)
                    else
                        read32(at(base, ip2)) == read32(at(base, ip2 -% rep1)) ^ rep_mask;
                    if (rep_hit_now) {
                        match_ip = ip2;
                        match_from = ip2 - rep1;
                        if (match_ip > anchor and match_from > plo and at(base, match_ip - 1)[0] == at(base, match_from - 1)[0]) {
                            match_ip -= 1;
                            match_from -= 1;
                        }
                        self.table[hash1] = ip0 + 1;
                        rep_hit = true;
                        break :search;
                    }
                    if (found(two, h, base, ip0, cand, lo, plo)) {
                        self.table[hash1] = ip0 + 1;
                        match_ip = ip0;
                        match_from = cand;
                        break :search;
                    }
                    cand = self.table[hash1];
                    hash0 = hash1;
                    hash1 = hash(at(base, ip2), min_match, log);
                    ip0 += 1;
                    self.table[hash0] = ip0;
                    if (found(two, h, base, ip0, cand, lo, plo)) {
                        if (step <= 4) self.table[hash1] = ip2;
                        match_ip = ip0;
                        match_from = cand;
                        break :search;
                    }
                    cand = self.table[hash1];
                    hash0 = hash1;
                    hash1 = hash(at(base, ip2 + 1), min_match, log);
                    ip0 = ip2;
                    ip2 += step;
                    if (ip2 >= next_step) {
                        step += 1;
                        next_step += STEP_INCR;
                    }
                    if (ip2 + 1 >= limit) break :outer;
                }
                var len: u32 = undefined;
                if (rep_hit) {
                    len = repLength(two, h, match_ip, match_ip - match_from, end);
                } else {
                    len = length(two, h, match_ip, match_from, end);
                    if (match_from >= h.prefix_lo) {
                        while (match_ip > anchor and match_from > plo and at(base, match_ip - 1)[0] == at(base, match_from - 1)[0]) {
                            match_ip -= 1;
                            match_from -= 1;
                            len += 1;
                        }
                    }
                }
                const offset = match_ip - match_from;
                store.add(at(base, anchor)[0 .. match_ip - anchor], offset, len);
                if (offset != rep1) {
                    rep2 = rep1;
                    rep1 = offset;
                }
                ip0 = match_ip + len;
                anchor = ip0;
                if (ip0 <= limit) {
                    self.table[hash(at(base, match_ip + 2), min_match, log)] = match_ip + 2;
                    self.table[hash(at(base, ip0 - 2), min_match, log)] = ip0 - 2;
                }
                while (ip0 <= limit and repFound(two, h, ip0, rep2, lo)) {
                    const rlen = repLength(two, h, ip0, rep2, end);
                    const swap = rep2;
                    rep2 = rep1;
                    rep1 = swap;
                    self.table[hash(at(base, ip0), min_match, log)] = ip0;
                    store.add(at(base, anchor)[0..0], rep1, rlen);
                    ip0 += rlen;
                    anchor = ip0;
                }
                continue :outer;
            }
            return anchor;
        }
    };
}

inline fn candidate(comptime two: bool, comptime bytes: u32, h: *const History, ip: u32, cand: u32, lo: u32) bool {
    if (!two) {
        if (ip -% cand -% 1 >= ip - @max(lo, h.prefix_lo)) return false;
        if (bytes == 8) return read64(h.prefix(cand)) == read64(h.prefix(ip));
        return read32(h.prefix(cand)) == read32(h.prefix(ip));
    }
    if (cand >= ip or cand < lo) return false;
    if (cand >= h.prefix_lo) {
        if (bytes == 8) return read64(h.prefix(cand)) == read64(h.prefix(ip));
        return read32(h.prefix(cand)) == read32(h.prefix(ip));
    }
    if (cand + bytes > h.prefix_lo) return false;
    if (bytes == 8) return read64(h.at(cand)) == read64(h.prefix(ip));
    return read32(h.at(cand)) == read32(h.prefix(ip));
}

inline fn matchLength(comptime two: bool, h: *const History, ip: u32, cand: u32, end: u32) u32 {
    if (!two or cand >= h.prefix_lo) return @intCast(count(h.prefix(ip), h.prefix(cand), end - ip));
    const room = @min(h.prefix_lo - cand, end - ip);
    var len = count(h.prefix(ip), h.at(cand), room);
    if (len == h.prefix_lo - cand) len += count(h.prefix(ip + @as(u32, @intCast(len))), h.prefix(h.prefix_lo), end - ip - len);
    return @intCast(len);
}

inline fn repFound(comptime two: bool, h: *const History, ip: u32, rep: u32, lo: u32) bool {
    if (rep == 0 or rep > ip - lo) return false;
    const src = ip - rep;
    if (!two or src >= h.prefix_lo) return read32(h.prefix(src)) == read32(h.prefix(ip));
    if (src + 4 > h.prefix_lo) return false;
    return read32(h.at(src)) == read32(h.prefix(ip));
}

inline fn repLength(comptime two: bool, h: *const History, ip: u32, rep: u32, end: u32) u32 {
    const src = ip - rep;
    if (!two or src >= h.prefix_lo) return @intCast(4 + count(h.prefix(ip + 4), h.prefix(src + 4), end - ip - 4));
    return matchLength(true, h, ip, src, end);
}

pub fn Double(comptime long_log: u32, comptime short_log: u32, comptime min_match: u32) type {
    return struct {
        const Self = @This();
        const STEP_INCR = 256;
        const LAZY_DEPTH = 1;

        long: [@as(usize, 1) << long_log]u32,
        short: [@as(usize, 1) << short_log]u32,

        pub fn clear(self: *Self) void {
            copy.zero(std.mem.asBytes(&self.long));
            copy.zero(std.mem.asBytes(&self.short));
        }

        pub fn lower(self: *Self, by: u32) void {
            lowerTable(&self.long, by);
            lowerTable(&self.short, by);
        }

        pub noinline fn parse(self: *Self, comptime two: bool, history: *const History, start: u32, end: u32, store: *Store) u32 {
            const local = history.*;
            const h = &local;
            var anchor = start;
            if (end - start < 16) return anchor;
            const limit = end - 8;
            const lo = h.low(end);
            const plo = @max(lo, h.prefix_lo);
            var ip = start;
            var rep1 = store.rep[0];
            var rep2 = store.rep[1];
            if (rep1 > ip -| lo) rep1 = 0;
            if (rep2 > ip -| lo) rep2 = 0;
            outer: while (true) {
                var step: u32 = 1;
                var next_step = ip + STEP_INCR;
                var ip1 = ip + step;
                if (ip1 > limit) break;
                var hl0 = hash(h.prefix(ip), 8, long_log);
                var idxl0 = self.long[hl0];
                var cur: u32 = ip;
                var offset: u32 = undefined;
                var len: u32 = undefined;
                var is_rep = false;
                var hl1: usize = undefined;
                found: {
                    while (true) {
                        const hs0 = hash(h.prefix(ip), min_match, short_log);
                        const idxs0 = self.short[hs0];
                        cur = ip;
                        self.long[hl0] = cur;
                        self.short[hs0] = cur;
                        const rep_hit = if (two)
                            repFound(true, h, ip + 1, rep1, lo)
                        else
                            (read32(h.prefix(ip + 1 -% rep1)) == read32(h.prefix(ip + 1))) & (rep1 > 0);
                        if (rep_hit) {
                            len = repLength(two, h, ip + 1, rep1, end);
                            ip += 1;
                            offset = rep1;
                            is_rep = true;
                            break :found;
                        }
                        hl1 = hash(h.prefix(ip1), 8, long_log);
                        if (candidate(two, 8, h, ip, idxl0, lo)) {
                            len = matchLength(two, h, ip, idxl0, end);
                            var from = idxl0;
                            const floor = if (from >= h.prefix_lo) plo else lo;
                            while (ip > anchor and from > floor and h.prefix(ip - 1)[0] == h.at(from - 1)[0]) {
                                ip -= 1;
                                from -= 1;
                                len += 1;
                            }
                            offset = ip - from;
                            break;
                        }
                        const idxl1 = self.long[hl1];
                        if (candidate(two, 4, h, ip, idxs0, lo)) {
                            len = matchLength(two, h, ip, idxs0, end);
                            var from = idxs0;
                            if (candidate(two, 8, h, ip1, idxl1, lo)) {
                                const len1 = matchLength(two, h, ip1, idxl1, end);
                                if (len1 > len) {
                                    ip = ip1;
                                    len = len1;
                                    from = idxl1;
                                }
                            }
                            const floor = if (from >= h.prefix_lo) plo else lo;
                            while (ip > anchor and from > floor and h.prefix(ip - 1)[0] == h.at(from - 1)[0]) {
                                ip -= 1;
                                from -= 1;
                                len += 1;
                            }
                            offset = ip - from;
                            break;
                        }
                        if (ip1 >= next_step) {
                            step += 1;
                            next_step += STEP_INCR;
                        }
                        ip = ip1;
                        ip1 += step;
                        hl0 = hl1;
                        idxl0 = idxl1;
                        if (ip1 > limit) break :outer;
                    }
                    if (step < 4) self.long[hl1] = ip1;
                }
                var probes: u32 = 0;
                while (probes < LAZY_DEPTH and ip + 1 <= limit) : (probes += 1) {
                    const p = ip + 1;
                    const hlp = hash(h.prefix(p), 8, long_log);
                    const hsp = hash(h.prefix(p), min_match, short_log);
                    const idxlp = self.long[hlp];
                    const idxsp = self.short[hsp];
                    self.long[hlp] = p;
                    self.short[hsp] = p;
                    var best_len: u32 = 0;
                    var best_from: u32 = 0;
                    var best_rep = false;
                    if (repFound(two, h, p, rep1, lo)) {
                        best_len = repLength(two, h, p, rep1, end);
                        best_from = p - rep1;
                        best_rep = true;
                    }
                    if (candidate(two, 8, h, p, idxlp, lo)) {
                        const n = matchLength(two, h, p, idxlp, end);
                        if (n > best_len) {
                            best_len = n;
                            best_from = idxlp;
                            best_rep = false;
                        }
                    }
                    if (candidate(two, 4, h, p, idxsp, lo)) {
                        const n = matchLength(two, h, p, idxsp, end);
                        if (n > best_len) {
                            best_len = n;
                            best_from = idxsp;
                            best_rep = false;
                        }
                    }
                    if (best_len == 0) break;
                    const gain2: i32 = @as(i32, @intCast(best_len * 4)) - @as(i32, @intCast(highbit(if (best_rep) 1 else p - best_from + 3)));
                    const gain1: i32 = @as(i32, @intCast(len * 4)) - @as(i32, @intCast(highbit(if (is_rep) 1 else offset + 3))) + 4;
                    if (gain2 <= gain1) break;
                    ip = p;
                    cur = p;
                    len = best_len;
                    is_rep = best_rep;
                    if (is_rep) {
                        offset = rep1;
                    } else {
                        var from = best_from;
                        const floor = if (from >= h.prefix_lo) plo else lo;
                        while (ip > anchor and from > floor and h.prefix(ip - 1)[0] == h.at(from - 1)[0]) {
                            ip -= 1;
                            from -= 1;
                            len += 1;
                        }
                        offset = ip - from;
                    }
                }
                if (!is_rep) {
                    rep2 = rep1;
                    rep1 = offset;
                }
                store.add(h.prefix(anchor)[0 .. ip - anchor], offset, len);
                ip += len;
                anchor = ip;
                if (ip <= limit) {
                    const insert = cur + 2;
                    if (insert < ip) {
                        self.long[hash(h.prefix(insert), 8, long_log)] = insert;
                        self.short[hash(h.prefix(insert), min_match, short_log)] = insert;
                    }
                    self.long[hash(h.prefix(ip - 2), 8, long_log)] = ip - 2;
                    self.short[hash(h.prefix(ip - 1), min_match, short_log)] = ip - 1;
                    while (ip <= limit and repFound(two, h, ip, rep2, lo)) {
                        const rlen = repLength(two, h, ip, rep2, end);
                        const swap = rep2;
                        rep2 = rep1;
                        rep1 = swap;
                        self.short[hash(h.prefix(ip), min_match, short_log)] = ip;
                        self.long[hash(h.prefix(ip), 8, long_log)] = ip;
                        store.add(h.prefix(anchor)[0..0], rep1, rlen);
                        ip += rlen;
                        anchor = ip;
                    }
                }
                continue :outer;
            }
            return anchor;
        }
    };
}

pub const Key = packed struct(u8) { long: bool = false, counting: bool = false, unused: u6 = 0 };

pub const POSITION_BITS = 21;
const POSITION_MASK = (1 << POSITION_BITS) - 1;

pub fn Lazy(comptime row_log: u32, comptime min_match: u32) type {
    return struct {
        const Self = @This();
        const ROWS = @as(usize, 1) << row_log;
        const SKIP = 384;
        const KEEP_START = 96;
        const KEEP_END = 32;
        const TALLY_FROM = 16;
        const TALLY_BLOCKS = 8;
        const TALLY_PERIOD = 64;
        const EARLY_FROM = 2;
        const EARLY_BLOCKS = 4;
        const REFILL = 1 << 19;
        const BACK_LINE = 44;
        const BACK_FLOOR = 20;
        const NO_PROBE = 255;
        const WIDE = row_log >= 13;
        const TAG_BITS = if (WIDE) 11 else 8;
        const TAG_MASK = (1 << TAG_BITS) - 1;

        rows: [if (WIDE) ROWS else 0][16]u32 align(64),
        positions: [if (WIDE) 0 else ROWS][16]u32,
        tags: [if (WIDE) 0 else ROWS][16]u8,
        next: u32,
        skipping: bool,
        cache: [8]u32,
        cache_from: u32,
        blocks: u32,
        searches: u32,
        same_tag: u32,
        sequences: u32,
        repeats: u32,
        key: Key,
        back_line: u8,
        probe: u8,

        pub fn clear(self: *Self) void {
            self.blocks = 0;
            self.key = .{};
            self.back_line = BACK_LINE;
            self.probe = NO_PROBE;
            if (WIDE) {
                copy.zero(std.mem.asBytes(&self.rows));
            } else {
                copy.zero(std.mem.asBytes(&self.tags));
                copy.zero(std.mem.asBytes(&self.positions));
            }
            self.next = 0;
            self.skipping = false;
            self.cache_from = std.math.maxInt(u32) - 8;
        }

        pub fn lower(self: *Self, by: u32) void {
            comptime std.debug.assert(WIDE);
            std.debug.assert(by & POSITION_MASK == 0);
            self.next -|= by;
        }

        inline fn rowHash(h: *const History, index: u32) u32 {
            return @intCast(hash(h.prefix(index), min_match, row_log + TAG_BITS));
        }

        inline fn prefetchRow(self: *Self, v: u32) void {
            const row = v >> TAG_BITS;
            if (WIDE) {
                @prefetch(&self.rows[row], .{ .rw = .write, .locality = 3 });
            } else {
                @prefetch(&self.positions[row], .{ .rw = .write, .locality = 3 });
                @prefetch(&self.tags[row], .{ .rw = .write, .locality = 3 });
            }
        }

        inline fn take(self: *Self, h: *const History, index: u32) u32 {
            if (index == self.cache_from) {
                const v = self.cache[index & 7];
                const ahead = rowHash(h, index + 8);
                self.cache[index & 7] = ahead;
                self.cache_from = index + 1;
                self.prefetchRow(ahead);
                return v;
            }
            if (index -% self.cache_from < 8) return self.cache[index & 7];
            return rowHash(h, index);
        }

        inline fn put(self: *Self, v: u32, index: u32) void {
            const row = v >> TAG_BITS;
            if (WIDE) {
                const entries = &self.rows[row];
                var head = (entries[0] -% 1) & 15;
                if (head == 0) head = 15;
                entries[0] = head;
                entries[head] = (v << POSITION_BITS) | (index & POSITION_MASK);
            } else {
                var head = (self.tags[row][0] -% 1) & 15;
                if (head == 0) head = 15;
                self.tags[row][0] = head;
                self.tags[row][head] = @truncate(v);
                self.positions[row][head] = index;
            }
        }

        fn fill(self: *Self, h: *const History, from: u32) void {
            for (0..8) |k| {
                const v = rowHash(h, from + @as(u32, @intCast(k)));
                self.cache[(from + k) & 7] = v;
                self.prefetchRow(v);
            }
            self.cache_from = from;
        }

        inline fn update(self: *Self, h: *const History, target: u32) void {
            var i = @max(self.next, h.prefix_lo);
            if (target > i + SKIP) {
                const bound = i + KEEP_START;
                while (i < bound) : (i += 1) self.put(self.take(h, i), i);
                i = target - KEEP_END;
            }
            if (i < target and i -% self.cache_from >= 8) self.fill(h, i);
            while (i < target) : (i += 1) {
                if (target - i <= 16 or (i & 1) == 0) self.put(self.take(h, i), i) else _ = self.take(h, i);
            }
            self.next = target;
        }

        inline fn offer(comptime two: bool, h: *const History, ip: u32, cand: u32, end: u32, len: *u32, best_off: *u32) bool {
            var got: u32 = 0;
            if (cand >= h.prefix_lo) {
                if (len.* < 4 or read32(h.prefix(cand + len.* - 3)) == read32(h.prefix(ip + len.* - 3))) {
                    got = @intCast(count(h.prefix(ip), h.prefix(cand), end - ip));
                }
            } else if (two) {
                got = matchLength(true, h, ip, cand, end);
            }
            if (got <= len.*) return false;
            len.* = got;
            best_off.* = ip - cand;
            return ip + got == end;
        }

        inline fn search(self: *Self, comptime two: bool, comptime tally: bool, h: *const History, ip: u32, end: u32, lo: u32, best_len: *u32, best_off: *u32) void {
            if (self.skipping) self.next = ip else self.update(h, ip);
            const v = self.take(h, ip);
            var len = best_len.*;
            if (WIDE) {
                const row = &self.rows[v >> TAG_BITS];
                const lane: @Vector(16, u32) = row.*;
                const tags = lane >> @as(@Vector(16, u5), @splat(POSITION_BITS));
                const hits: u16 = @as(u16, @bitCast(tags == @as(@Vector(16, u32), @splat(v & TAG_MASK)))) & 0xFFFE;
                const head: u4 = @truncate(row[0]);
                var bits = std.math.rotr(u16, hits, head);
                if (tally) {
                    self.searches += 1;
                    self.same_tag += @popCount(bits);
                }
                while (bits != 0) {
                    const k: u4 = @intCast(@ctz(bits));
                    bits &= bits - 1;
                    const distance = (ip -% row[(head +% k) & 15]) & POSITION_MASK;
                    if (distance == 0) continue;
                    if (distance > ip - lo) break;
                    if (offer(two, h, ip, ip - distance, end, &len, best_off)) break;
                }
            } else {
                const row = v >> TAG_BITS;
                const tag: u8 = @truncate(v);
                const lane: @Vector(16, u8) = self.tags[row];
                const hits: u16 = @as(u16, @bitCast(lane == @as(@Vector(16, u8), @splat(tag)))) & 0xFFFE;
                const head = self.tags[row][0];
                var bits = std.math.rotr(u16, hits, head);
                while (bits != 0) {
                    const k: u4 = @intCast(@ctz(bits));
                    bits &= bits - 1;
                    const cand = self.positions[row][(head +% k) & 15];
                    if (cand < lo) break;
                    if (cand >= ip) continue;
                    if (offer(two, h, ip, cand, end, &len, best_off)) break;
                }
            }
            best_len.* = len;
            self.put(v, ip);
            self.next = ip + 1;
        }

        fn tallyStarts(self: *const Self) bool {
            return self.blocks % TALLY_PERIOD == TALLY_FROM or self.blocks == EARLY_FROM;
        }

        fn tallyEnds(self: *const Self) bool {
            return self.blocks % TALLY_PERIOD == TALLY_FROM + TALLY_BLOCKS - 1 or self.blocks == EARLY_FROM + EARLY_BLOCKS - 1;
        }

        pub fn blockDone(self: *Self, seqs: []const encode.Sequence) bool {
            const turned = self.key.counting and self.countBlock(seqs);
            self.blocks +%= 1;
            const at = self.blocks % TALLY_PERIOD;
            const early = self.blocks >= EARLY_FROM and self.blocks < EARLY_FROM + EARLY_BLOCKS;
            self.key.counting = early or (at >= TALLY_FROM and at < TALLY_FROM + TALLY_BLOCKS);
            return turned;
        }

        fn countBlock(self: *Self, seqs: []const encode.Sequence) bool {
            if (self.tallyStarts()) {
                self.sequences = 0;
                self.repeats = 0;
            }
            self.sequences += @intCast(seqs.len);
            for (seqs) |q| self.repeats += @intFromBool(q.off_base <= 3);
            if (!self.tallyEnds()) return false;
            const tags: u64 = self.same_tag;
            const searches: u64 = self.searches;
            var turn: bool = undefined;
            if (self.key.long) {
                turn = tags * 10 < searches * self.back_line;
                if (turn) self.probe = @intCast(tags * 10 / searches);
            } else {
                const repeats: u64 = self.repeats;
                const few = repeats * 10 < self.sequences;
                turn = tags > 7 * searches and (few or tags > 10 * searches);
                if (self.blocks < TALLY_FROM) turn = turn and repeats * 2 < self.sequences;
                if (turn and self.probe != NO_PROBE) self.back_line = if (self.back_line == BACK_FLOOR) 0 else @max(BACK_FLOOR, self.probe * 4 / 5);
                self.probe = NO_PROBE;
            }
            if (!turn) return false;
            self.key.long = !self.key.long;
            if (WIDE) copy.zero(std.mem.asBytes(&self.rows));
            return self.blocks < TALLY_FROM;
        }

        pub noinline fn refill(self: *Self, h: *const History, end: u32) void {
            var i = @max(h.prefix_lo, end -| REFILL);
            if (i + 16 <= end) self.fill(h, i);
            while (i + 16 <= end) : (i += 1) self.put(self.take(h, i), i);
            self.next = i;
        }

        pub fn parse(self: *Self, comptime two: bool, comptime tally: bool, history: *const History, start: u32, end: u32, store: *Store) u32 {
            if (tally and self.tallyStarts()) {
                self.searches = 0;
                self.same_tag = 0;
            }
            const local = history.*;
            const h = &local;
            var anchor = start;
            if (end - start < 16) return anchor;
            const limit = end - 8;
            const lo = h.low(end);
            const plo = @max(lo, h.prefix_lo);
            var ip = start;
            var rep1 = store.rep[0];
            var rep2 = store.rep[1];
            if (rep1 > ip -| lo) rep1 = 0;
            if (rep2 > ip -| lo) rep2 = 0;
            if (self.next < h.prefix_lo or self.next > start) self.next = start;
            self.skipping = false;
            self.cache_from = std.math.maxInt(u32) - 8;
            while (ip < limit) {
                var len: u32 = 0;
                var off: u32 = 0;
                var is_rep = false;
                var at = ip + 1;
                if (repFound(two, h, ip + 1, rep1, lo)) {
                    len = repLength(two, h, ip + 1, rep1, end);
                    off = rep1;
                    is_rep = true;
                }
                {
                    var l2: u32 = 3;
                    var o2: u32 = 0;
                    self.search(two, tally, h, ip, end, lo, &l2, &o2);
                    if (l2 > len and o2 != 0) {
                        len = l2;
                        off = o2;
                        at = ip;
                        is_rep = false;
                    }
                }
                if (len < 4) {
                    const step = ((ip - anchor) >> 8) + 1;
                    ip += step;
                    self.skipping = step > 8;
                    continue;
                }
                self.skipping = false;
                var depth: u32 = 0;
                while (ip < limit and depth < 2) {
                    ip += 1;
                    depth += 1;
                    const tail_bonus: i32 = if (depth == 1) 4 else 7;
                    if (repFound(two, h, ip, rep1, lo)) {
                        const ml_rep = repLength(two, h, ip, rep1, end);
                        const gain2: i32 = @intCast(ml_rep * if (depth == 1) @as(u32, 3) else 4);
                        const gain1: i32 = @as(i32, @intCast(len * if (depth == 1) @as(u32, 3) else 4)) - @as(i32, @intCast(highbit(if (is_rep) 1 else off + 3))) + 1;
                        if (gain2 > gain1) {
                            len = ml_rep;
                            off = rep1;
                            at = ip;
                            is_rep = true;
                        }
                    }
                    var l2: u32 = 3;
                    var o2: u32 = 0;
                    self.search(two, tally, h, ip, end, lo, &l2, &o2);
                    if (l2 >= 4) {
                        const gain2: i32 = @as(i32, @intCast(l2 * 4)) - @as(i32, @intCast(highbit(o2 + 3)));
                        const gain1: i32 = @as(i32, @intCast(len * 4)) - @as(i32, @intCast(highbit(if (is_rep) 1 else off + 3))) + tail_bonus;
                        if (gain2 > gain1) {
                            len = l2;
                            off = o2;
                            at = ip;
                            is_rep = false;
                            depth = 0;
                            continue;
                        }
                    }
                    if (depth == 2) break;
                }
                var from = at - off;
                if (!is_rep and from >= h.prefix_lo) {
                    while (at > anchor and from > plo and h.prefix(at - 1)[0] == h.prefix(from - 1)[0]) {
                        at -= 1;
                        from -= 1;
                        len += 1;
                    }
                }
                store.add(h.prefix(anchor)[0 .. at - anchor], off, len);
                if (off != rep1) {
                    rep2 = rep1;
                    rep1 = off;
                }
                ip = at + len;
                anchor = ip;
                while (ip <= limit and repFound(two, h, ip, rep2, lo)) {
                    const rlen = repLength(two, h, ip, rep2, end);
                    const swap = rep2;
                    rep2 = rep1;
                    rep1 = swap;
                    store.add(h.prefix(anchor)[0..0], rep1, rlen);
                    ip += rlen;
                    anchor = ip;
                }
            }
            return anchor;
        }
    };
}

inline fn highbit(x: u32) u32 {
    return 31 - @clz(x);
}

test "[unit] - [zstd match]: a refill enters the last 512 KiB before a block's end and nothing older" {
    const allocator = std.testing.allocator;
    const Rows = Lazy(15, 7);
    const rows = try allocator.create(Rows);
    defer allocator.destroy(rows);
    const from = 5000;
    const end = from + Rows.REFILL + 1000;
    const ring = try allocator.alloc(u8, end + 32);
    defer allocator.free(ring);
    var rng = std.Random.DefaultPrng.init(15);
    rng.random().bytes(ring);
    const h: History = .{ .ring = ring, .prefix_lo = 0, .prefix_base = 0, .ext_lo = 0, .ext_base = 0, .window = 1 << 21, .base = ring.ptr };
    rows.clear();
    rows.refill(&h, end);
    var held: usize = 0;
    for (rows.rows) |row| {
        for (row[1..]) |entry| held += @intFromBool(entry != 0);
    }
    try std.testing.expect(held * 10 > Rows.REFILL * 7);
    try std.testing.expect(rows.next + 16 > end and rows.next <= end);
    for ([_][2]u32{ .{ 1, end - Rows.REFILL }, .{ rows.next - 40_000, rows.next } }) |range| {
        var index = range[0];
        while (index < range[1]) : (index += 101) {
            const v = Rows.rowHash(&h, index);
            const row = rows.rows[v >> Rows.TAG_BITS][1..];
            try std.testing.expectEqual(range[0] != 1, std.mem.indexOfScalar(u32, row, (v << POSITION_BITS) | index) != null);
        }
    }
}

test "[property] - [zstd match]: count agrees with a byte-by-byte count at every limit and mismatch" {
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    for (0..96) |limit| {
        for (0..limit + 1) |at| {
            @memset(&a, 7);
            @memset(&b, 7);
            if (at < limit) b[at] = 9;
            var want: usize = 0;
            while (want < limit and a[want] == b[want]) want += 1;
            try std.testing.expectEqual(want, count(&a, &b, limit));
        }
    }
}
