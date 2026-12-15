//! zstd block encoding (RFC 8878, sections 3.1.1.3 to 4.2), following libzstd 1.5.7 (BSD; notice in `NOTICE`):
//! Huffman literal codes limited to 11 bits, FSE normalization, table descriptions and tables, and the sequences
//! bitstream. `encodeBlock` writes one compressed block body for literals and sequences gathered by a match finder,
//! choosing each table mode by estimated size, or reports that a raw block is smaller. Every table description
//! written here is one the decoder accepts; the tests check that through `decode.zig`. No Huffman tree is stored:
//! `pairLeaves` notes for each new node how many were taken before it, which gives the number of codes per length.
//! `planSplit` counts a block's literals and sequence codes over up to 16 segments and cuts it into parts wherever
//! coding both sides apart is estimated smaller than coding them together: the entropy of the four streams in 1/1024
//! bit, plus each part's tables and `part_bytes`, the caller's price for one more block, whose tables the decoder has
//! to build. Its counts serve `encodeBlock`, so a block is counted once. A part written raw leaves the decoder's
//! repeat offsets behind the parse's; `restateOffsets` rewrites the repeat codes of the parts after it.

const std = @import("std");
const entropy = @import("entropy.zig");
const copy = @import("../../kernel/copy.zig");
const zstd = std.compress.zstd;

pub const BLOCK_MAX = 1 << 17;
pub const MIN_MATCH = 3;

pub const BitWriter = struct {
    out: []u8,
    at: usize = 0,
    container: u64 = 0,
    pos: u32 = 0,
    overflow: bool = false,

    pub inline fn add(self: *BitWriter, value: u64, bits: u32) void {
        const mask = (@as(u64, 1) << @intCast(bits)) -% 1;
        self.container |= (value & mask) << @intCast(self.pos);
        self.pos += bits;
    }

    pub inline fn flush(self: *BitWriter) void {
        const bytes = self.pos >> 3;
        if (self.at + 8 > self.out.len) {
            self.overflow = true;
            self.at = self.out.len -| 8;
        } else {
            std.mem.writeInt(u64, self.out[self.at..][0..8], self.container, .little);
            self.at += bytes;
        }
        self.pos &= 7;
        self.container >>= @intCast(bytes * 8);
    }

    pub fn close(self: *BitWriter) ?usize {
        self.add(1, 1);
        self.flush();
        if (self.overflow) return null;
        return self.at + @intFromBool(self.pos > 0);
    }
};

pub const HufCode = struct {
    code: [256]u16 = undefined,
    bits: [256]u8 = @splat(0),
    max_symbol: u8 = 0,
    log: u5 = 0,
};

pub const HUF_LOG_MAX = 11;

fn highbit(x: u32) u5 {
    return @intCast(31 - @clz(x));
}

pub fn optimalLog(max_log: u32, size: usize, max_symbol: u32, minus: u32) u32 {
    const max_bits_src: i64 = @as(i64, highbit(@intCast(@max(size, 2) - 1))) - minus;
    const min_bits = @min(@as(u32, highbit(@intCast(size))) + 1, @as(u32, highbit(@max(max_symbol, 1))) + 2);
    var log: i64 = max_log;
    if (max_bits_src < log) log = max_bits_src;
    if (min_bits > log) log = min_bits;
    if (log < entropy.FSE_MIN_LOG) log = entropy.FSE_MIN_LOG;
    if (log > 12) log = 12;
    return @intCast(log);
}

const Ranks = [32]u16;
const Lengths = struct { ranks: Ranks, bits: u32 };
const SymbolSet = [4]u64;
const FRONT = 2;
const LEAF_END = 1 << 30;
const NODE_END = 1 << 29;

fn countedAs(count: *const [256]u32, value: u32) SymbolSet {
    const c: @Vector(256, u32) = count.*;
    return @bitCast(@as(u256, @bitCast(c == @as(@Vector(256, u32), @splat(value)))));
}

fn lastSymbol(used: SymbolSet) u8 {
    var w: usize = used.len - 1;
    while (used[w] == 0) w -= 1;
    return @intCast(w * 64 + 63 - @clz(used[w]));
}

pub fn huffmanLengths(code: *HufCode, count: *const [256]u32, used: SymbolSet, most: u32, max_bits: u5) Lengths {
    var symbols: [256]u8 = undefined;
    var counts: [FRONT + 256 + 8]u32 = undefined;
    const sorted = sortSymbols(&symbols, counts[FRONT..], count, used, most);
    const n = sorted.n;
    var bits: [256 + 16]u8 = undefined;
    var made: Lengths = .{ .ranks = @splat(0), .bits = undefined };
    var log = pairLeaves(&counts, n, (n - sorted.once) / 2, &bits, &made);
    if (log > max_bits) {
        log = setMaxHeight(bits[0..256], counts[FRONT..][0..256], n - 1, max_bits);
        made = .{ .ranks = @splat(0), .bits = 0 };
        for (bits[0..n], counts[FRONT..][0..n]) |b, c| {
            made.ranks[b] += 1;
            made.bits += b * c;
        }
    }
    code.bits = @splat(0);
    for (symbols[0..n], bits[0..n]) |s, b| code.bits[s] = b;
    code.max_symbol = lastSymbol(used);
    code.log = @intCast(log);
    return made;
}

fn pairLeaves(leaves: *[FRONT + 256 + 8]u32, n: usize, pairs: usize, bits: *[256 + 16]u8, made: *Lengths) u32 {
    leaves[0..FRONT].* = @splat(LEAF_END);
    var nodes: [256 + 8]u32 = undefined;
    var before: [256 + 8]u8 = undefined;
    var k: usize = 0;
    while (k < n + FRONT) : (k += 8) nodes[k..][0..8].* = @splat(NODE_END);
    k = 0;
    while (k < pairs) : (k += 1) {
        nodes[k] = 2;
        before[k] = 0;
    }
    made.bits = @intCast(2 * pairs);
    var leaf = FRONT + n - 1 - 2 * pairs;
    var node: usize = 0;
    for (pairs..n - 1) |t| {
        const l0 = leaves[leaf];
        const l1 = leaves[leaf - 1];
        const n0 = nodes[node];
        const n1 = nodes[node + 1];
        const sum = @min(l0 + l1, l0 + n0, n0 + n1);
        before[t] = @intCast(node);
        nodes[t] = sum;
        made.bits += sum;
        const taken = @as(usize, @intFromBool(l1 < n0)) + @intFromBool(l0 < n1);
        leaf -= taken;
        node += 2 - taken;
    }
    var depth: u32 = 0;
    var first = n - 2;
    var inner: usize = 1;
    var done: usize = 0;
    while (inner > 0) {
        depth += 1;
        const next: usize = before[first];
        const ends = 2 * inner - (first - next);
        k = 0;
        while (k < ends) : (k += 16) bits[done + k ..][0..16].* = @splat(@intCast(depth));
        made.ranks[depth] = @intCast(ends);
        done += ends;
        inner = first - next;
        first = next;
    }
    return depth;
}

fn assignCodes(code: *HufCode, used: SymbolSet, ranks: *const Ranks) void {
    var next_code: [HUF_LOG_MAX + 2]u16 = @splat(0);
    var min: u16 = 0;
    var r: usize = code.log;
    while (r > 0) : (r -= 1) {
        next_code[r] = min;
        min = (min + ranks[r]) >> 1;
    }
    for (used, 0..) |word, w| {
        var rest = word;
        while (rest != 0) : (rest &= rest - 1) {
            const s = w * 64 + @ctz(rest);
            const b = code.bits[s];
            code.code[s] = next_code[b];
            next_code[b] += 1;
        }
    }
}

const EXACT_BUCKETS = 128;
const BUCKETS = EXACT_BUCKETS + 25;

inline fn bucketOf(c: u32) usize {
    return if (c < EXACT_BUCKETS) c else EXACT_BUCKETS - 7 + @as(usize, 31 - @clz(c));
}

const Sorted = struct { n: usize, once: usize };

fn sortSymbols(symbols: *[256]u8, counts: *[256 + 8]u32, count: *const [256]u32, used: SymbolSet, most: u32) Sorted {
    const once = countedAs(count, 1);
    var size: [BUCKETS]u16 = @splat(0);
    for (used, once, 0..) |word, ones, w| {
        var rest = word & ~ones;
        while (rest != 0) : (rest &= rest - 1) size[bucketOf(count[w * 64 + @ctz(rest)])] += 1;
    }
    const top = bucketOf(most);
    var fill: [BUCKETS]u16 = undefined;
    var at: u16 = 0;
    var b = top;
    while (b > 1) : (b -= 1) {
        fill[b] = at;
        at += size[b];
    }
    for (used, once, 0..) |word, ones, w| {
        var rest = word & ~ones;
        while (rest != 0) : (rest &= rest - 1) {
            const s = w * 64 + @ctz(rest);
            const c = count[s];
            const k = fill[bucketOf(c)];
            fill[bucketOf(c)] = k + 1;
            symbols[k] = @intCast(s);
            counts[k] = c;
        }
    }
    b = top;
    while (b >= EXACT_BUCKETS) : (b -= 1) sortRun(symbols[fill[b] - size[b] .. fill[b]], counts[fill[b] - size[b] ..]);
    var n: usize = at;
    for (once, 0..) |word, w| {
        var rest = word;
        while (rest != 0) : (rest &= rest - 1) {
            symbols[n] = @intCast(w * 64 + @ctz(rest));
            n += 1;
        }
    }
    var k: usize = at;
    while (k < n) : (k += 8) counts[k..][0..8].* = @splat(1);
    return .{ .n = n, .once = at };
}

fn sortRun(symbols: []u8, counts: []u32) void {
    var i: usize = 1;
    while (i < symbols.len) : (i += 1) {
        const s = symbols[i];
        const c = counts[i];
        var j = i;
        while (j > 0 and counts[j - 1] < c) : (j -= 1) {
            symbols[j] = symbols[j - 1];
            counts[j] = counts[j - 1];
        }
        symbols[j] = s;
        counts[j] = c;
    }
}

fn setMaxHeight(bits: *[256]u8, counts: *const [256]u32, last: usize, target: u32) u32 {
    const largest: u32 = bits[last];
    var total: i32 = 0;
    const base_cost: i32 = @as(i32, 1) << @intCast(largest - target);
    var n: isize = @intCast(last);
    while (bits[@intCast(n)] > target) {
        total += base_cost - (@as(i32, 1) << @intCast(largest - bits[@intCast(n)]));
        bits[@intCast(n)] = @intCast(target);
        n -= 1;
    }
    while (bits[@intCast(n)] == target) n -= 1;
    total >>= @intCast(largest - target);
    const none: u32 = 0xF0F0F0F0;
    var rank_last: [HUF_LOG_MAX + 2]u32 = @splat(none);
    var current: u32 = target;
    var pos: isize = n;
    while (pos >= 0) : (pos -= 1) {
        const b = bits[@intCast(pos)];
        if (b >= current) continue;
        current = b;
        rank_last[target - current] = @intCast(pos);
    }
    while (total > 0) {
        var dec: u32 = @as(u32, highbit(@intCast(total))) + 1;
        while (dec > 1) : (dec -= 1) {
            const high = rank_last[dec];
            const low = rank_last[dec - 1];
            if (high == none) continue;
            if (low == none) break;
            if (counts[high] <= 2 * counts[low]) break;
        }
        while (dec <= HUF_LOG_MAX and rank_last[dec] == none) dec += 1;
        total -= @as(i32, 1) << @intCast(dec - 1);
        bits[rank_last[dec]] += 1;
        if (rank_last[dec - 1] == none) rank_last[dec - 1] = rank_last[dec];
        if (rank_last[dec] == 0) {
            rank_last[dec] = none;
        } else {
            rank_last[dec] -= 1;
            if (bits[rank_last[dec]] != target - dec) rank_last[dec] = none;
        }
    }
    while (total < 0) {
        if (rank_last[1] == none) {
            while (bits[@intCast(n)] == target) n -= 1;
            bits[@intCast(n + 1)] -= 1;
            rank_last[1] = @intCast(n + 1);
            total += 1;
            continue;
        }
        bits[rank_last[1] + 1] -= 1;
        rank_last[1] += 1;
        total += 1;
    }
    return target;
}

pub fn hufCost(code: *const HufCode, count: *const [256]u32) ?u64 {
    const V = @Vector(256, u32);
    const c: V = count.*;
    const b: V = code.bits;
    const iota = std.simd.iota(u32, 256);
    const missing = (c != @as(V, @splat(0))) & ((iota > @as(V, @splat(code.max_symbol))) | (b == @as(V, @splat(0))));
    if (@reduce(.Or, missing)) return null;
    return @as(u64, @reduce(.Add, c * b)) >> 3;
}

pub fn writeHuffmanTable(out: *[256]u8, code: *const HufCode, ranks: *const Ranks) ?usize {
    const V = @Vector(256, u8);
    const n: usize = code.max_symbol;
    const lengths: V = code.bits;
    const top: u8 = @as(u8, code.log) + 1;
    var weights: [256]u8 = @select(u8, lengths == @as(V, @splat(0)), lengths, @as(V, @splat(top)) -% lengths);
    if (compressWeights(out[1..], weights[0..n], code, ranks)) |size| {
        if (size < n / 2) {
            out[0] = @intCast(size);
            return size + 1;
        }
    }
    if (n > 128) return null;
    out[0] = @intCast(127 + n);
    weights[n] = 0;
    const even = std.simd.iota(i32, 128) * @as(@Vector(128, i32), @splat(2));
    const high: @Vector(128, u8) = @shuffle(u8, @as(V, weights), undefined, even);
    const low: @Vector(128, u8) = @shuffle(u8, @as(V, weights), undefined, even + @as(@Vector(128, i32), @splat(1)));
    out[1..][0..128].* = (high << @splat(4)) | low;
    return (n + 1) / 2 + 1;
}

fn compressWeights(out: *[255]u8, weights: []const u8, code: *const HufCode, ranks: *const Ranks) ?usize {
    if (weights.len <= 1) return null;
    var count: [16]u32 = @splat(0);
    var used: u64 = 0;
    var named: u32 = 0;
    const last = code.bits[code.max_symbol];
    for (1..@as(usize, code.log) + 1) |bits| {
        const c = @as(u32, ranks[bits]) - @intFromBool(bits == last);
        const w = code.log + 1 - bits;
        count[w] = c;
        used |= @as(u64, @intFromBool(c != 0)) << @intCast(w);
        named += c;
    }
    count[0] = @as(u32, @intCast(weights.len)) - named;
    used |= @intFromBool(count[0] != 0);
    if (used & (used - 1) == 0) return null;
    if (@reduce(.Max, @as(@Vector(count.len, u32), count)) == 1) return null;
    const max_symbol: u32 = 63 - @clz(used);
    const log = optimalLog(6, weights.len, max_symbol, 2);
    var norm: Norm = undefined;
    normalize(&norm, log, &count, used, weights.len, false) catch return null;
    const head = writeNCount(out[0..NCOUNT_MAX], &norm, used, log);
    var table: FseTable = undefined;
    table.build(&norm, used, @intCast(log));
    const body = encodeTwoStates(out[head..], &table, weights) orelse return null;
    return head + body;
}

fn encodeTwoStates(out: []u8, table: *const FseTable, src: []const u8) ?usize {
    if (src.len <= 2) return null;
    var bw: BitWriter = .{ .out = out };
    var ip = src.len;
    var s1: u32 = undefined;
    var s2: u32 = undefined;
    if (src.len & 1 != 0) {
        ip -= 1;
        s1 = table.initState(src[ip]);
        ip -= 1;
        s2 = table.initState(src[ip]);
        ip -= 1;
        table.encode(&bw, &s1, src[ip]);
        bw.flush();
    } else {
        ip -= 1;
        s2 = table.initState(src[ip]);
        ip -= 1;
        s1 = table.initState(src[ip]);
    }
    if ((src.len - 2) & 2 != 0) {
        ip -= 1;
        table.encode(&bw, &s2, src[ip]);
        ip -= 1;
        table.encode(&bw, &s1, src[ip]);
        bw.flush();
    }
    while (ip > 0) {
        ip -= 1;
        table.encode(&bw, &s2, src[ip]);
        ip -= 1;
        table.encode(&bw, &s1, src[ip]);
        ip -= 1;
        table.encode(&bw, &s2, src[ip]);
        ip -= 1;
        table.encode(&bw, &s1, src[ip]);
        bw.flush();
    }
    bw.add(s2, table.log);
    bw.flush();
    bw.add(s1, table.log);
    bw.flush();
    return bw.close();
}

pub const Norm = [entropy.ML_MAX + 1]i16;

pub const FseTable = struct {
    log: u32,
    states: [1 << entropy.LL_MAX_LOG]u16,
    delta_find: [entropy.ML_MAX + 1]i32,
    delta_bits: [entropy.ML_MAX + 1]u32,

    pub fn build(self: *FseTable, norm: *const Norm, used: u64, log: u5) void {
        const size: u32 = @as(u32, 1) << log;
        var symbols: [1 << entropy.LL_MAX_LOG]u8 = undefined;
        var next: [256]u16 = undefined;
        entropy.spreadSymbols(&symbols, norm, 63 - @clz(used), log, &next);
        var total: u16 = 0;
        var rest = used;
        while (rest != 0) : (rest &= rest - 1) {
            const s = @ctz(rest);
            const share: u16 = @abs(norm[s]);
            const bits = log - highbit(@max(share - 1, 1));
            self.delta_bits[s] = (@as(u32, bits) << 16) -% (@as(u32, share) << bits);
            self.delta_find[s] = @as(i32, total) - share;
            next[s] = total;
            total += share;
        }
        for (symbols[0..size], 0..) |s, u| {
            self.states[next[s]] = @intCast(size + u);
            next[s] += 1;
        }
        self.log = log;
    }

    pub fn buildRle(self: *FseTable, symbol: u8) void {
        self.log = 0;
        self.states[0] = 0;
        self.states[1] = 0;
        self.delta_bits[symbol] = 0;
        self.delta_find[symbol] = 0;
    }

    pub fn initState(self: *const FseTable, symbol: u32) u32 {
        const nb = (self.delta_bits[symbol] + (1 << 15)) >> 16;
        const value = (nb << 16) -% self.delta_bits[symbol];
        return self.states[@intCast(@as(i32, @intCast(value >> @intCast(nb))) + self.delta_find[symbol])];
    }

    pub inline fn encode(self: *const FseTable, bw: *BitWriter, state: *u32, symbol: u32) void {
        const nb = (state.* +% self.delta_bits[symbol]) >> 16;
        bw.add(state.*, nb);
        state.* = self.states[@intCast(@as(i32, @intCast(state.* >> @intCast(nb))) + self.delta_find[symbol])];
    }
};

const ROUND_OVER = [9]u64{ 0, 473195, 504333, 520860, 550000, 700000, 750000, 830000, 1 << 20 };

pub fn normalize(norm: *Norm, log: u32, count: []const u32, used: u64, total: usize, low_prob: bool) error{Unsupported}!void {
    const low: i16 = if (low_prob) -1 else 1;
    const scale: u6 = @intCast(62 - log);
    const step: u64 = (@as(u64, 1) << 62) / total;
    var still: i32 = @as(i32, 1) << @intCast(log);
    var largest: usize = 0;
    var largest_p: i16 = 0;
    const low_threshold: u32 = @intCast(total >> @intCast(log));
    norm.* = @splat(0);
    var rest = used;
    while (rest != 0) : (rest &= rest - 1) {
        const s = @ctz(rest);
        const c = count[s];
        if (c <= low_threshold) {
            norm[s] = low;
            still -= 1;
            continue;
        }
        const scaled = c * step;
        const whole: u32 = @intCast(scaled >> scale);
        const over = scaled - (@as(u64, whole) << scale);
        const p: i16 = @intCast(whole + @intFromBool(over > ROUND_OVER[@min(whole, 8)] << (scale - 20)));
        if (p > largest_p) {
            largest_p = p;
            largest = s;
        }
        norm[s] = p;
        still -= p;
    }
    if (-still >= (norm[largest] >> 1)) {
        const kinds: usize = 64 - @clz(used);
        try normalizeM2(norm[0..kinds], log, count[0..kinds], total, low);
    } else {
        norm[largest] += @intCast(still);
    }
}

fn normalizeM2(norm: []i16, log: u32, count: []const u32, total_in: usize, low: i16) error{Unsupported}!void {
    const not_yet: i16 = -2;
    var distributed: u32 = 0;
    var total: u64 = total_in;
    const low_threshold: u64 = total >> @intCast(log);
    var low_one: u64 = (total * 3) >> @intCast(log + 1);
    for (count, 0..) |c, s| {
        if (c == 0) {
            norm[s] = 0;
        } else if (c <= low_threshold) {
            norm[s] = low;
            distributed += 1;
            total -= c;
        } else if (c <= low_one) {
            norm[s] = 1;
            distributed += 1;
            total -= c;
        } else {
            norm[s] = not_yet;
        }
    }
    var to_distribute: u32 = (@as(u32, 1) << @intCast(log)) - distributed;
    if (to_distribute == 0) return;
    if (total / to_distribute > low_one) {
        low_one = (total * 3) / (@as(u64, to_distribute) * 2);
        for (count, 0..) |c, s| {
            if (norm[s] == not_yet and c <= low_one) {
                norm[s] = 1;
                distributed += 1;
                total -= c;
            }
        }
        to_distribute = (@as(u32, 1) << @intCast(log)) - distributed;
    }
    if (distributed == count.len) {
        var max_v: usize = 0;
        var max_c: u32 = 0;
        for (count, 0..) |c, s| if (c > max_c) {
            max_v = s;
            max_c = c;
        };
        norm[max_v] += @intCast(to_distribute);
        return;
    }
    if (total == 0) {
        var s: usize = 0;
        while (to_distribute > 0) : (s = (s + 1) % count.len) {
            if (norm[s] > 0) {
                to_distribute -= 1;
                norm[s] += 1;
            }
        }
        return;
    }
    const v_log: u6 = @intCast(62 - log);
    const mid: u64 = (@as(u64, 1) << (v_log - 1)) - 1;
    const r_step: u64 = ((@as(u64, 1) << v_log) * to_distribute + mid) / total;
    var tmp: u64 = mid;
    for (count, 0..) |c, s| {
        if (norm[s] != not_yet) continue;
        const end = tmp + c * r_step;
        const weight: u32 = @intCast((end >> v_log) - (tmp >> v_log));
        if (weight < 1) return error.Unsupported;
        norm[s] = @intCast(weight);
        tmp = end;
    }
}

const NCOUNT_MAX = 80;

pub fn writeNCount(out: *[NCOUNT_MAX]u8, norm: *const Norm, used: u64, log: u32) usize {
    const size: u32 = @as(u32, 1) << @intCast(log);
    var acc: u64 = log - entropy.FSE_MIN_LOG;
    var pos: u32 = 4;
    var at: usize = 0;
    var remaining: u32 = size + 1;
    var threshold: u32 = size;
    var nb: u32 = log + 1;
    var next: u32 = 0;
    var rest = used;
    while (true) : (rest &= rest - 1) {
        const symbol: u32 = @ctz(rest);
        if (symbol != next) {
            const max = 2 * threshold - 1 - remaining;
            acc |= @as(u64, 1) << @intCast(pos);
            pos += nb - @intFromBool(1 < max);
            var zeros = symbol - next - 1;
            while (zeros >= 24) : (zeros -= 24) {
                acc |= @as(u64, 0xFFFF) << @intCast(pos);
                pos += 16;
                std.mem.writeInt(u64, out[at..][0..8], acc, .little);
                at += pos >> 3;
                acc >>= @intCast(pos & 56);
                pos &= 7;
            }
            const threes = zeros / 3 * 2;
            acc |= (((@as(u64, 1) << @intCast(threes)) - 1) | (@as(u64, zeros % 3) << @intCast(threes))) << @intCast(pos);
            pos += threes + 2;
        }
        const p = norm[symbol];
        const max = 2 * threshold - 1 - remaining;
        remaining -= @abs(p);
        var value: u32 = @intCast(p + 1);
        if (value >= threshold) value += max;
        acc |= @as(u64, value) << @intCast(pos);
        pos += nb - @intFromBool(value < max);
        std.mem.writeInt(u64, out[at..][0..8], acc, .little);
        at += pos >> 3;
        acc >>= @intCast(pos & 56);
        pos &= 7;
        if (remaining <= 1) break;
        const wanted: u32 = highbit(remaining);
        nb = wanted + 1;
        threshold = @as(u32, 1) << @intCast(wanted);
        next = symbol + 1;
    }
    return at + @intFromBool(pos > 0);
}

pub const Sequence = extern struct { off_base: u32, lit_len: u16, ml_base: u16 };

pub const Long = enum(u2) { none, lit, match };

pub const Code = extern struct { ll: u8, ml: u8, of: u8 };

pub const Sequences = struct {
    items: []const Sequence,
    codes: []Code,
    long: Long = .none,
    long_at: usize = 0,
};

fn codeTable(comptime kind: entropy.Kind, comptime n: usize) [n]u8 {
    @setEvalBranchQuota(100_000);
    var t: [n]u8 = undefined;
    for (0..n) |v| {
        var code: u8 = 0;
        for (0..kind.maxSymbol() + 1) |c| {
            const base = kind.base(c) - (if (kind == .ml) MIN_MATCH else 0);
            if (base <= v) code = @intCast(c);
        }
        t[v] = code;
    }
    return t;
}

const LL_CODE = codeTable(.ll, 64);
const ML_CODE = codeTable(.ml, 128);

pub inline fn llCode(ll: u32) u8 {
    return if (ll < 64) LL_CODE[ll] else @as(u8, highbit(ll)) + 19;
}

pub inline fn mlCode(ml_base: u32) u8 {
    return if (ml_base < 128) ML_CODE[ml_base] else @as(u8, highbit(ml_base)) + 36;
}

pub inline fn ofCode(off_base: u32) u8 {
    return highbit(off_base);
}

const Mode = enum(u2) { predefined = 0, rle = 1, fse = 2, repeat = 3 };

pub const TableState = struct {
    mode: Mode = .predefined,
    norm: Norm = undefined,
    log: u32 = 0,
    table: FseTable = undefined,
};

pub const Entropy = struct {
    huf: HufCode = .{},
    huf_valid: bool = false,
    ll: TableState = .{},
    ml: TableState = .{},
    of: TableState = .{},
    started: bool = false,
};

fn defaultNorm(comptime kind: entropy.Kind) []const i16 {
    return switch (kind) {
        .ll => &zstd.literals_length_default_distribution,
        .ml => &zstd.match_lengths_default_distribution,
        .of => &zstd.offset_codes_default_distribution,
    };
}

fn defaultLog(comptime kind: entropy.Kind) u32 {
    return switch (kind) {
        .ll => zstd.default_accuracy_log.literal,
        .ml => zstd.default_accuracy_log.match,
        .of => zstd.default_accuracy_log.offset,
    };
}

fn predefinedTable(comptime kind: entropy.Kind) FseTable {
    @setEvalBranchQuota(200_000);
    var t: FseTable = undefined;
    var norm: Norm = @splat(0);
    const default = defaultNorm(kind);
    @memcpy(norm[0..default.len], default);
    t.build(&norm, (@as(u64, 1) << default.len) - 1, defaultLog(kind));
    return t;
}

const PREDEFINED = struct {
    const ll = predefinedTable(.ll);
    const ml = predefinedTable(.ml);
    const of = predefinedTable(.of);
};

const LOG2_256 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [513]u32 = undefined;
    t[0] = 0;
    for (1..513) |i| t[i] = @intFromFloat(@round(@log2(@as(f64, @floatFromInt(i))) * 256.0));
    break :blk t;
};

fn defaultPrices(comptime kind: entropy.Kind) [64]u32 {
    @setEvalBranchQuota(100_000);
    var t: [64]u32 = @splat(0);
    for (defaultNorm(kind), 0..) |p, s| t[s] = defaultLog(kind) * 256 - LOG2_256[@abs(p)];
    return t;
}

fn normCost(norm: *const Norm, log: u32, count: []const u32, used: u64) ?u64 {
    var cost: u64 = 0;
    var rest = used;
    while (rest != 0) : (rest &= rest - 1) {
        const s = @ctz(rest);
        if (norm[s] == 0) return null;
        cost += @as(u64, count[s]) * (log * 256 - LOG2_256[@abs(norm[s])]);
    }
    return cost >> 8;
}

fn chooseTable(comptime kind: entropy.Kind, prev: *const TableState, next: *TableState, count: []u32, used: u64, n: usize, last_code: u8, out: []u8) ?usize {
    const max_symbol: u8 = @intCast(63 - @clz(used));
    const prices = comptime defaultPrices(kind);
    const has_default = max_symbol < comptime defaultNorm(kind).len;
    const single = used & (used - 1) == 0;
    if (single and (n > 2 or !has_default)) {
        next.mode = .rle;
        next.table.buildRle(max_symbol);
        if (out.len < 1) return null;
        out[0] = max_symbol;
        return 1;
    }
    var best: Mode = .fse;
    var best_cost: u64 = std.math.maxInt(u64);
    if (has_default) {
        var cost: u64 = 0;
        var rest = used;
        while (rest != 0) : (rest &= rest - 1) cost += @as(u64, count[@ctz(rest)]) * prices[@ctz(rest)];
        best = .predefined;
        best_cost = cost >> 8;
    }
    const repeated = if (prev.mode == .fse) normCost(&prev.norm, prev.log, count, used) else null;
    if (repeated) |cost| if (cost < best_cost) {
        best = .repeat;
        best_cost = cost;
    };
    var norm: Norm = undefined;
    var header: [NCOUNT_MAX]u8 = undefined;
    var header_len: usize = 0;
    var log: u32 = 0;
    if (!single) {
        const discount = @intFromBool(count[last_code] > 1);
        count[last_code] -= discount;
        const n1 = n - discount;
        log = optimalLog(kind.maxLog(), n1, max_symbol, 2);
        if (normalize(&norm, log, count, used, n1, n1 >= 2048)) {
            header_len = writeNCount(&header, &norm, used, log);
            if (normCost(&norm, log, count, used).? + header_len * 8 < best_cost) best = .fse;
        } else |_| {}
        count[last_code] += discount;
    }
    switch (best) {
        .predefined => {
            next.mode = .predefined;
            return 0;
        },
        .repeat => {
            next.* = prev.*;
            next.mode = .repeat;
            return 0;
        },
        .fse => {
            if (header_len == 0 or out.len < header_len) return null;
            next.mode = .fse;
            next.log = log;
            next.norm = norm;
            next.table.build(&norm, used, @intCast(log));
            @memcpy(out[0..header_len], header[0..header_len]);
            return header_len;
        },
        .rle => unreachable,
    }
}

pub fn minGain(size: usize) usize {
    return (size >> 6) + 2;
}

const LANE = 64;

fn occurring(count: *const [LANE]u32) u64 {
    return @bitCast(@as(@Vector(LANE, u32), count.*) != @as(@Vector(LANE, u32), @splat(0)));
}

fn countCodes(block: Sequences, ll_count: *[LANE]u32, ml_count: *[LANE]u32, of_count: *[LANE]u32) void {
    var lanes: [4][3][LANE]u32 align(32) = undefined;
    copy.zero(std.mem.asBytes(&lanes));
    const codes = block.codes[0..block.items.len];
    for (block.items, codes, 0..) |q, *c, i| {
        const code: Code = .{ .ll = llCode(q.lit_len), .ml = mlCode(q.ml_base), .of = ofCode(q.off_base) };
        c.* = code;
        lanes[i & 3][0][code.ll] += 1;
        lanes[i & 3][1][code.ml] += 1;
        lanes[i & 3][2][code.of] += 1;
    }
    const at = block.long_at;
    switch (block.long) {
        .none => {},
        .lit => {
            lanes[at & 3][0][codes[at].ll] -= 1;
            codes[at].ll = llCode(@as(u32, block.items[at].lit_len) + 65536);
            lanes[at & 3][0][codes[at].ll] += 1;
        },
        .match => {
            lanes[at & 3][1][codes[at].ml] -= 1;
            codes[at].ml = mlCode(@as(u32, block.items[at].ml_base) + 65536);
            lanes[at & 3][1][codes[at].ml] += 1;
        },
    }
    for ([_]*[LANE]u32{ ll_count, ml_count, of_count }, 0..) |count, k| {
        const V = @Vector(LANE, u32);
        count.* = @as(V, lanes[0][k]) + @as(V, lanes[1][k]) + @as(V, lanes[2][k]) + @as(V, lanes[3][k]);
    }
}

pub fn encodeBlock(state: *const Entropy, next: *Entropy, lits: []const u8, block: Sequences, counted: ?*const Counts, comptime every_byte: bool, out: []u8) ?usize {
    const seqs = block.items;
    if (state.huf_valid) next.huf = state.huf;
    next.huf_valid = state.huf_valid;
    next.started = state.started;
    const suspect = seqs.len == 0 or lits.len / seqs.len >= 20;
    var at = encodeLiterals(next, lits, suspect, every_byte, if (counted) |c| c[0..256] else null, out) orelse return null;
    if (out.len - at < 4) return null;
    const n = seqs.len;
    if (n < 128) {
        out[at] = @intCast(n);
        at += 1;
    } else if (n < 0x7F00) {
        out[at] = @intCast((n >> 8) + 128);
        out[at + 1] = @truncate(n);
        at += 2;
    } else {
        out[at] = 255;
        std.mem.writeInt(u16, out[at + 1 ..][0..2], @intCast(n - 0x7F00), .little);
        at += 3;
    }
    if (n == 0) {
        next.ll = state.ll;
        next.ml = state.ml;
        next.of = state.of;
        return at;
    }
    const codes = block.codes[0..n];
    var ll_count: [LANE]u32 align(32) = undefined;
    var ml_count: [LANE]u32 align(32) = undefined;
    var of_count: [LANE]u32 align(32) = undefined;
    if (counted) |c| {
        copy.zero(std.mem.asBytes(&ll_count));
        copy.zero(std.mem.asBytes(&ml_count));
        copy.zero(std.mem.asBytes(&of_count));
        ll_count[0 .. ML_AT - LL_AT].* = c[LL_AT..ML_AT].*;
        ml_count[0 .. OF_AT - ML_AT].* = c[ML_AT..OF_AT].*;
        of_count[0 .. COUNTS - OF_AT].* = c[OF_AT..COUNTS].*;
    } else {
        countCodes(block, &ll_count, &ml_count, &of_count);
    }
    const last = codes[n - 1];
    const modes_at = at;
    at += 1;
    at += @call(.never_inline, chooseTable, .{ .ll, &state.ll, &next.ll, &ll_count, occurring(&ll_count), n, last.ll, out[at..] }) orelse return null;
    at += @call(.never_inline, chooseTable, .{ .of, &state.of, &next.of, &of_count, occurring(&of_count), n, last.of, out[at..] }) orelse return null;
    at += @call(.never_inline, chooseTable, .{ .ml, &state.ml, &next.ml, &ml_count, occurring(&ml_count), n, last.ml, out[at..] }) orelse return null;
    out[modes_at] = (@as(u8, @intFromEnum(next.ll.mode)) << 6) | (@as(u8, @intFromEnum(next.of.mode)) << 4) | (@as(u8, @intFromEnum(next.ml.mode)) << 2);
    at += encodeSequences(next, seqs, codes, out[at..]) orelse return null;
    for ([_]*TableState{ &next.ll, &next.ml, &next.of }) |t| if (t.mode == .repeat) {
        t.mode = .fse;
    };
    return at;
}

const LL_EXTRA = extraTable(.ll, entropy.LL_MAX + 1);
const ML_EXTRA = extraTable(.ml, entropy.ML_MAX + 1);

fn extraTable(comptime kind: entropy.Kind, comptime n: usize) [n]u8 {
    var t: [n]u8 = undefined;
    for (0..n) |i| t[i] = kind.extra(@intCast(i));
    return t;
}

fn encodeSequences(state: *const Entropy, seqs: []const Sequence, codes: []const Code, out: []u8) ?usize {
    var bw: BitWriter = .{ .out = out };
    const n = seqs.len;
    const ll_t = if (state.ll.mode == .predefined) &PREDEFINED.ll else &state.ll.table;
    const ml_t = if (state.ml.mode == .predefined) &PREDEFINED.ml else &state.ml.table;
    const of_t = if (state.of.mode == .predefined) &PREDEFINED.of else &state.of.table;
    const last = seqs[n - 1];
    var ml_code = codes[n - 1].ml;
    var of_code = codes[n - 1].of;
    var ll_code = codes[n - 1].ll;
    var ml_state = ml_t.initState(ml_code);
    var of_state = of_t.initState(of_code);
    var ll_state = ll_t.initState(ll_code);
    bw.add(last.lit_len, entropy.Kind.ll.extra(ll_code));
    bw.add(last.ml_base, entropy.Kind.ml.extra(ml_code));
    bw.flush();
    bw.add(last.off_base, of_code);
    bw.flush();
    var k = n - 1;
    if (out.len >= 24) {
        const room_end = out.len - 24;
        var c = bw.container;
        var pos = bw.pos;
        var at = bw.at;
        while (k > 0 and at <= room_end) {
            k -= 1;
            const q = seqs[k];
            const code = codes[k];
            const ll_bits: u32 = LL_EXTRA[code.ll];
            const ml_bits: u32 = ML_EXTRA[code.ml];
            const of_bits: u32 = code.of;
            const extra = ll_bits + ml_bits + of_bits;
            inline for (.{ .{ of_t, &of_state, code.of }, .{ ml_t, &ml_state, code.ml }, .{ ll_t, &ll_state, code.ll } }) |e| {
                const t = e[0];
                const st = e[1];
                const nb: u32 = (st.* +% t.delta_bits[e[2]]) >> 16;
                c |= @as(u64, st.* & ((@as(u32, 1) << @intCast(nb)) -% 1)) << @intCast(pos);
                pos += nb;
                st.* = t.states[@intCast(@as(i32, @intCast(st.* >> @intCast(nb))) + t.delta_find[e[2]])];
            }
            if (extra >= 31) {
                std.mem.writeInt(u64, out[at..][0..8], c, .little);
                at += pos >> 3;
                c >>= @intCast(pos & 56);
                pos &= 7;
            }
            c |= @as(u64, q.lit_len & ((@as(u32, 1) << @intCast(ll_bits)) -% 1)) << @intCast(pos);
            pos += ll_bits;
            c |= @as(u64, q.ml_base & ((@as(u32, 1) << @intCast(ml_bits)) -% 1)) << @intCast(pos);
            pos += ml_bits;
            if (extra > 56) {
                std.mem.writeInt(u64, out[at..][0..8], c, .little);
                at += pos >> 3;
                c >>= @intCast(pos & 56);
                pos &= 7;
            }
            c |= (@as(u64, q.off_base) & ((@as(u64, 1) << @intCast(of_bits)) -% 1)) << @intCast(pos);
            pos += of_bits;
            std.mem.writeInt(u64, out[at..][0..8], c, .little);
            at += pos >> 3;
            c >>= @intCast(pos & 56);
            pos &= 7;
        }
        bw.container = c;
        bw.pos = pos;
        bw.at = at;
    }
    while (k > 0) {
        k -= 1;
        const q = seqs[k];
        ll_code = codes[k].ll;
        ml_code = codes[k].ml;
        of_code = codes[k].of;
        const ll_bits = entropy.Kind.ll.extra(ll_code);
        const ml_bits = entropy.Kind.ml.extra(ml_code);
        const extra = @as(u32, ll_bits) + ml_bits + of_code;
        of_t.encode(&bw, &of_state, of_code);
        ml_t.encode(&bw, &ml_state, ml_code);
        ll_t.encode(&bw, &ll_state, ll_code);
        if (extra >= 31) bw.flush();
        bw.add(q.lit_len, ll_bits);
        bw.add(q.ml_base, ml_bits);
        if (extra > 56) bw.flush();
        bw.add(q.off_base, of_code);
        bw.flush();
    }
    bw.add(ml_state, ml_t.log);
    bw.flush();
    bw.add(of_state, of_t.log);
    bw.flush();
    bw.add(ll_state, ll_t.log);
    bw.flush();
    return bw.close();
}

fn literalsHeader(out: []u8, kind: u2, size: usize, compressed: usize, four: bool) ?usize {
    if (kind < 2) {
        if (size < 32) {
            if (out.len < 1) return null;
            out[0] = @intCast(kind | (size << 3));
            return 1;
        }
        if (size < 4096) {
            if (out.len < 2) return null;
            std.mem.writeInt(u16, out[0..2], @intCast(@as(u32, kind) | (1 << 2) | (size << 4)), .little);
            return 2;
        }
        if (out.len < 3) return null;
        std.mem.writeInt(u24, out[0..3], @intCast(@as(u32, kind) | (3 << 2) | (size << 4)), .little);
        return 3;
    }
    const big = @max(size, compressed);
    if (big < 1024) {
        const fmt: u64 = if (four) 1 else 0;
        if (out.len < 3) return null;
        std.mem.writeInt(u24, out[0..3], @intCast(@as(u64, kind) | (fmt << 2) | (@as(u64, size) << 4) | (@as(u64, compressed) << 14)), .little);
        return 3;
    }
    if (!four) return null;
    if (big < 16384) {
        if (out.len < 4) return null;
        std.mem.writeInt(u32, out[0..4], @intCast(@as(u64, kind) | (2 << 2) | (@as(u64, size) << 4) | (@as(u64, compressed) << 18)), .little);
        return 4;
    }
    if (big >= 1 << 18) return null;
    if (out.len < 5) return null;
    std.mem.writeInt(u40, out[0..5], @as(u40, kind) | (3 << 2) | (@as(u40, @intCast(size)) << 4) | (@as(u40, @intCast(compressed)) << 22), .little);
    return 5;
}

pub fn histogram(count: *[256]u32, bytes: []const u8) void {
    if (bytes.len < 256) {
        var short: [4][256]u8 = undefined;
        copy.zero(std.mem.asBytes(&short));
        var k: usize = 0;
        while (k + 8 <= bytes.len) : (k += 8) {
            const w = std.mem.readInt(u64, bytes[k..][0..8], .little);
            inline for (0..8) |b| short[b & 3][@as(u8, @truncate(w >> (8 * b)))] += 1;
        }
        for (bytes[k..]) |b| short[0][b] += 1;
        const V = @Vector(256, u8);
        count.* = @as(@Vector(256, u32), @as(V, short[0]) + @as(V, short[1]) + @as(V, short[2]) + @as(V, short[3]));
        return;
    }
    var lanes: [4][256]u32 = undefined;
    copy.zero(std.mem.asBytes(&lanes));
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 4) {
        const w = std.mem.readInt(u32, bytes[i..][0..4], .little);
        lanes[0][@as(u8, @truncate(w))] += 1;
        lanes[1][@as(u8, @truncate(w >> 8))] += 1;
        lanes[2][@as(u8, @truncate(w >> 16))] += 1;
        lanes[3][@as(u8, @truncate(w >> 24))] += 1;
    }
    for (bytes[i..]) |b| lanes[0][b] += 1;
    const V = @Vector(256, u32);
    count.* = @as(V, lanes[0]) + @as(V, lanes[1]) + @as(V, lanes[2]) + @as(V, lanes[3]);
}

fn rawLiterals(out: []u8, lits: []const u8) ?usize {
    const h = literalsHeader(out, 0, lits.len, 0, false) orelse return null;
    if (out.len - h < lits.len) return null;
    @memcpy(out[h..][0..lits.len], lits);
    return h + lits.len;
}

const SAMPLE = 4096;
const LITERALS_MIN = 32;

fn encodeLiterals(state: *Entropy, lits: []const u8, suspect: bool, comptime every_byte: bool, counted: ?*const [256]u32, out: []u8) ?usize {
    if (lits.len == 0) return rawLiterals(out, lits);
    var count: [256]u32 = undefined;
    if (counted == null and suspect and lits.len >= 10 * SAMPLE) {
        histogram(&count, lits[0..SAMPLE]);
        var tail: [256]u32 = undefined;
        histogram(&tail, lits[lits.len - SAMPLE ..]);
        var top: u32 = 0;
        for (count, tail) |a, b| top = @max(top, a + b);
        if (top <= (2 * SAMPLE >> 7) + 4) return rawLiterals(out, lits);
    }
    if (counted) |c| count = c.* else histogram(&count, lits);
    const most: u32 = @reduce(.Max, @as(@Vector(256, u32), count));
    if (most == lits.len) {
        if (lits.len > 2) {
            const h = literalsHeader(out, 1, lits.len, 0, false) orelse return null;
            if (out.len - h < 1) return null;
            out[h] = lits[0];
            return h + 1;
        }
        return rawLiterals(out, lits);
    }
    if (lits.len < 64 and !(every_byte and lits.len >= LITERALS_MIN)) return rawLiterals(out, lits);
    if (most <= (lits.len >> 7) + 4) return rawLiterals(out, lits);
    const four = lits.len > @as(usize, if (every_byte) 256 else 255);
    const jumps: usize = if (four) 6 else 0;
    const limit = lits.len - minGain(lits.len) - if (every_byte) jumps else 6;
    var used = countedAs(&count, 0);
    for (&used) |*word| word.* = ~word.*;
    const last = lastSymbol(used);
    const old_cost: ?u64 = if (state.huf_valid) hufCost(&state.huf, &count) else null;
    var fresh: HufCode = undefined;
    const log: u5 = @intCast(optimalLog(HUF_LOG_MAX, lits.len, last, 1));
    const lengths = huffmanLengths(&fresh, &count, used, most, @min(log, HUF_LOG_MAX));
    const fresh_cost = lengths.bits >> 3;
    if (old_cost == null and fresh_cost + @min(5, (@as(usize, last) + 3) / 2) >= limit) return rawLiterals(out, lits);
    var table: [256]u8 = undefined;
    const table_len: ?usize = writeHuffmanTable(&table, &fresh, &lengths.ranks);
    const new_cost = if (table_len) |t| fresh_cost + t else std.math.maxInt(u64);
    const use_old = old_cost != null and old_cost.? <= new_cost;
    if ((if (use_old) old_cost.? else new_cost) >= limit) return rawLiterals(out, lits);
    const head: usize = if (lits.len < 1024) 3 else if (lits.len < 16384) 4 else 5;
    var at = head;
    if (!use_old) {
        assignCodes(&fresh, used, &lengths.ranks);
        if (out.len < at + table.len) return null;
        out[at..][0..table.len].* = table;
        at += table_len.?;
    }
    const code = if (use_old) &state.huf else &fresh;
    if (four) {
        if (out.len - at < 6) return null;
        const jump = at;
        at += 6;
        const seg = (lits.len + 3) / 4;
        var start: usize = 0;
        for (0..4) |k| {
            const end = if (k == 3) lits.len else start + seg;
            const len = huffmanStream(code, lits[start..end], out[at..]) orelse return null;
            if (k < 3) {
                if (len > 0xFFFF) return null;
                std.mem.writeInt(u16, out[jump + 2 * k ..][0..2], @intCast(len), .little);
            }
            at += len;
            start = end;
        }
    } else {
        at += huffmanStream(code, lits, out[at..]) orelse return null;
    }
    const compressed = at - head;
    if (compressed >= limit + if (every_byte) jumps else 0) return rawLiterals(out, lits);
    if (!use_old) {
        state.huf = fresh;
        state.huf_valid = true;
    }
    std.debug.assert(literalsHeader(out, if (use_old) 3 else 2, lits.len, compressed, four).? == head);
    return at;
}

fn huffmanStream(code: *const HufCode, src: []const u8, out: []u8) ?usize {
    if (out.len >= src.len / 8 * HUF_LOG_MAX + 32) return huffmanRoomy(code, src, out);
    var bw: BitWriter = .{ .out = out };
    var i = src.len;
    while (i >= 4) {
        inline for (0..4) |_| {
            i -= 1;
            bw.add(code.code[src[i]], code.bits[src[i]]);
        }
        bw.flush();
    }
    while (i > 0) {
        i -= 1;
        bw.add(code.code[src[i]], code.bits[src[i]]);
    }
    return bw.close();
}

fn huffmanRoomy(code: *const HufCode, src: []const u8, out: []u8) usize {
    var container: u64 = 0;
    var pos: u32 = 0;
    var at: usize = 0;
    var i = src.len;
    while (i >= 5) {
        inline for (0..5) |_| {
            i -= 1;
            container |= @as(u64, code.code[src[i]]) << @intCast(pos);
            pos += code.bits[src[i]];
        }
        std.mem.writeInt(u64, out[at..][0..8], container, .little);
        at += pos >> 3;
        container >>= @intCast(pos & ~@as(u32, 7));
        pos &= 7;
    }
    while (i > 0) {
        i -= 1;
        container |= @as(u64, code.code[src[i]]) << @intCast(pos);
        pos += code.bits[src[i]];
    }
    container |= @as(u64, 1) << @intCast(pos);
    pos += 1;
    std.mem.writeInt(u64, out[at..][0..8], container, .little);
    return at + (pos + 7) / 8;
}

pub const SEGMENTS = 16;
pub const SEGMENT_MIN = 4096;
pub const COUNTS = 384;
pub const LL_AT = 256;
pub const ML_AT = 296;
pub const OF_AT = 352;
const LITERAL_TABLE_BITS = 88;
const LITERAL_SYMBOL_BITS = 4;
const RAW_LITERALS_BITS = 24;
const CODE_TABLE_BITS = 8;
const CODE_SYMBOL_BITS = 5;
const SEARCH_STEPS = 4;

comptime {
    std.debug.assert(LL_AT + entropy.LL_MAX + 1 <= ML_AT and ML_AT + entropy.ML_MAX + 1 <= OF_AT and OF_AT + entropy.OF_MAX + 1 <= COUNTS);
    std.debug.assert(LL_AT % 8 == 0 and ML_AT % 8 == 0 and OF_AT % 8 == 0 and COUNTS % 8 == 0);
    std.debug.assert(SEGMENTS < 32);
}

pub const Counts = [COUNTS]u32;

const Lanes = @Vector(8, u32);

pub const Part = struct { seqs: u32, lits: u32, bytes: u32, row: u32 };

pub const Split = struct {
    sums: [SEGMENTS + 1]Counts,
    parts: [SEGMENTS]Part,

    pub fn counts(self: *const Split, from: u32, to: u32, out: *Counts) void {
        for (out, &self.sums[to], &self.sums[from]) |*v, hi, lo| v.* = hi - lo;
    }
};

inline fn logBits(c: Lanes) Lanes {
    const float: @Vector(8, f32) = @floatFromInt(c);
    const bits: Lanes = @bitCast(float);
    const exponent = (bits >> @splat(23)) -% @as(Lanes, @splat(127));
    const x = (bits >> @splat(8)) & @as(Lanes, @splat(0x7FFF));
    const bend = (x * (@as(Lanes, @splat(32768)) - x)) >> @splat(15);
    const slope = @as(Lanes, @splat(13860)) - ((x * @as(Lanes, @splat(5220))) >> @splat(15));
    const fraction = x + ((bend * slope) >> @splat(15));
    return (exponent << @splat(10)) +% (fraction >> @splat(5));
}

inline fn selfBits(c: Lanes) Lanes {
    return c *% logBits(c);
}

inline fn streamBits(hi: [*]const u32, lo: [*]const u32, comptime vectors: usize, symbol_bits: u64, table_bits: u64, comptime literals: bool) u64 {
    var total: Lanes = @splat(0);
    var spent: Lanes = @splat(0);
    var distinct: u32 = 0;
    inline for (0..vectors) |k| {
        const c = @as(Lanes, hi[8 * k ..][0..8].*) - @as(Lanes, lo[8 * k ..][0..8].*);
        total += c;
        spent += selfBits(c);
        distinct += @popCount(@as(u8, @bitCast(c != @as(Lanes, @splat(0)))));
    }
    const n = @reduce(.Add, total);
    if (n == 0) return 0;
    const whole: u64 = selfBits(@splat(n))[0];
    const coded = whole - @min(whole, @as(u64, @reduce(.Add, spent))) + (distinct * symbol_bits + table_bits) * 1024;
    if (literals) return @min(coded, (@as(u64, n) * 8 + RAW_LITERALS_BITS) * 1024);
    return coded;
}

const NONE: Counts = @splat(0);
const ONE_BIT = 1024;
const LITERAL_PRICE_MAX = 12 * ONE_BIT;
const CODE_PRICE_MAX = 9 * ONE_BIT;

pub const START: Counts = blk: {
    var t: Counts = @splat(0);
    t[LL_AT..][0..16].* = .{ 4, 2 } ++ @as([14]u32, @splat(1));
    t[ML_AT..][0..16].* = @as([4]u32, @splat(4)) ++ @as([12]u32, @splat(1));
    t[OF_AT..][0..14].* = .{ 6, 2, 1, 1, 2, 3, 4, 4, 4, 3, 2, 1, 1, 1 };
    break :blk t;
};

const FIXED: Counts = blk: {
    var t: Counts = @splat(0);
    for (.{ entropy.Kind.ll, entropy.Kind.ml, entropy.Kind.of }, .{ LL_AT, ML_AT, OF_AT }) |kind, at| {
        for (t[at..][0..defaultNorm(kind).len], defaultPrices(kind)[0..defaultNorm(kind).len]) |*o, price| o.* = 4 * price;
    }
    break :blk t;
};

const EXTRA: Counts = blk: {
    var t: Counts = @splat(0);
    for (LL_EXTRA, t[LL_AT..][0..LL_EXTRA.len]) |bits, *o| o.* = @as(u32, bits) * ONE_BIT;
    for (ML_EXTRA, t[ML_AT..][0..ML_EXTRA.len]) |bits, *o| o.* = @as(u32, bits) * ONE_BIT;
    for (t[OF_AT..], 0..) |*o, bits| o.* = bits * ONE_BIT;
    break :blk t;
};

pub fn literalSize(count: *const [256]u32) usize {
    return @intCast(streamBits(count, &NONE, LL_AT / 8, LITERAL_SYMBOL_BITS, LITERAL_TABLE_BITS, true) / (8 * ONE_BIT));
}

pub fn priceCounts(counts: *const Counts, prices: *Counts) void {
    const n: u64 = @reduce(.Add, @as(@Vector(256, u32), counts[0..256].*));
    const coded = streamBits(counts, &NONE, LL_AT / 8, LITERAL_SYMBOL_BITS, LITERAL_TABLE_BITS, false);
    if (n < LITERALS_MIN or coded >= n * 8 * ONE_BIT) {
        prices[0..256].* = @splat(8 * ONE_BIT);
    } else ownPrices(counts, prices, 0, LL_AT, @intCast(n), ONE_BIT, LITERAL_PRICE_MAX);
    inline for (.{ .{ LL_AT, ML_AT }, .{ ML_AT, OF_AT }, .{ OF_AT, COUNTS } }) |stream| {
        const at, const end = stream;
        var total: Lanes = @splat(0);
        var fixed: Lanes = @splat(0);
        comptime var k = at;
        inline while (k < end) : (k += 8) {
            const c: Lanes = counts[k..][0..8].*;
            total += c;
            fixed += c * @as(Lanes, FIXED[k..][0..8].*);
        }
        const own = streamBits(counts[at..], NONE[at..], (end - at) / 8, CODE_SYMBOL_BITS, CODE_TABLE_BITS, false);
        if (own < @reduce(.Add, fixed)) {
            ownPrices(counts, prices, at, end, @reduce(.Add, total), 0, CODE_PRICE_MAX);
        } else prices[at..end].* = FIXED[at..end].*;
        k = at;
        inline while (k < end) : (k += 8) prices[k..][0..8].* = @as(Lanes, prices[k..][0..8].*) + @as(Lanes, EXTRA[k..][0..8].*);
    }
}

inline fn ownPrices(counts: *const Counts, prices: *Counts, comptime at: usize, comptime end: usize, n: u32, least: u32, most: u32) void {
    const whole: Lanes = @splat(logBits(@splat(n))[0]);
    var k = at;
    while (k < end) : (k += 8) {
        const c: Lanes = counts[k..][0..8].*;
        const seen = @max(whole - @min(whole, logBits(c)), @as(Lanes, @splat(least)));
        const unseen = whole + @as(Lanes, @splat(ONE_BIT));
        const price = @select(u32, c == @as(Lanes, @splat(0)), unseen, seen);
        prices[k..][0..8].* = @min(price, @as(Lanes, @splat(most)));
    }
}

fn rangeBits(sums: *const [SEGMENTS + 1]Counts, a: usize, b: usize, part_bits: u64) u64 {
    const hi: [*]const u32 = &sums[b];
    const lo: [*]const u32 = &sums[a];
    var cost = streamBits(hi, lo, LL_AT / 8, LITERAL_SYMBOL_BITS, LITERAL_TABLE_BITS, true);
    cost += streamBits(hi + LL_AT, lo + LL_AT, (ML_AT - LL_AT) / 8, CODE_SYMBOL_BITS, CODE_TABLE_BITS, false);
    cost += streamBits(hi + ML_AT, lo + ML_AT, (OF_AT - ML_AT) / 8, CODE_SYMBOL_BITS, CODE_TABLE_BITS, false);
    cost += streamBits(hi + OF_AT, lo + OF_AT, (COUNTS - OF_AT) / 8, CODE_SYMBOL_BITS, CODE_TABLE_BITS, false);
    return if (cost == 0) 0 else cost + part_bits;
}

const Cut = struct { at: usize = 0, bits: u64 = std.math.maxInt(u64), left: u64 = 0, right: u64 = 0 };

inline fn tryCut(sums: *const [SEGMENTS + 1]Counts, a: usize, m: usize, b: usize, part_bits: u64, best: *Cut) void {
    const left = rangeBits(sums, a, m, part_bits);
    const right = rangeBits(sums, m, b, part_bits);
    if (left == 0 or right == 0 or left + right >= best.bits) return;
    best.* = .{ .at = m, .bits = left + right, .left = left, .right = right };
}

fn cutRange(sums: *const [SEGMENTS + 1]Counts, a: usize, b: usize, whole: u64, part_bits: u64, cuts: *u32) void {
    if (b - a < 2 or whole == 0) return;
    var best: Cut = .{};
    var stride: usize = std.math.floorPowerOfTwo(usize, @max(1, (b - a) / SEARCH_STEPS));
    var m = a + stride;
    while (m < b) : (m += stride) tryCut(sums, a, m, b, part_bits, &best);
    while (stride > 1 and best.at != 0) {
        stride /= 2;
        const middle = best.at;
        tryCut(sums, a, middle - stride, b, part_bits, &best);
        if (middle + stride < b) tryCut(sums, a, middle + stride, b, part_bits, &best);
    }
    if (best.at == 0 or best.bits >= whole) return;
    cuts.* |= @as(u32, 1) << @intCast(best.at);
    cutRange(sums, a, best.at, best.left, part_bits, cuts);
    cutRange(sums, best.at, b, best.right, part_bits, cuts);
}

inline fn countSegments(comptime long: bool, split: *Split, ends: *[SEGMENTS]Part, block: Sequences, segments: usize, step: u32) void {
    const seqs = block.items;
    const codes = block.codes;
    var seg: usize = 0;
    var pos: u32 = 0;
    var lit: u32 = 0;
    var i: usize = 0;
    while (i < seqs.len) {
        var lanes: [4][COUNTS - LL_AT]u32 = undefined;
        copy.zero(std.mem.asBytes(&lanes));
        const edge: u32 = if (seg + 1 < segments) step * @as(u32, @intCast(seg + 1)) else std.math.maxInt(u32);
        while (i < seqs.len) {
            const q = seqs[i];
            var ll: u32 = q.lit_len;
            var ml: u32 = q.ml_base;
            if (long and i == block.long_at) {
                if (block.long == .lit) ll += 65536 else ml += 65536;
            }
            const code: Code = .{ .ll = llCode(ll), .ml = mlCode(ml), .of = ofCode(q.off_base) };
            codes[i] = code;
            const lane = &lanes[i & 3];
            lane[@as(usize, code.ll)] += 1;
            lane[ML_AT - LL_AT + @as(usize, code.ml)] += 1;
            lane[OF_AT - LL_AT + @as(usize, code.of)] += 1;
            lit += ll;
            pos += ll + ml + MIN_MATCH;
            i += 1;
            if (pos >= edge) break;
        }
        const row: [*]u32 = split.sums[seg + 1][LL_AT..];
        inline for (0..(COUNTS - LL_AT) / 8) |v| {
            row[8 * v ..][0..8].* = @as(Lanes, lanes[0][8 * v ..][0..8].*) + @as(Lanes, lanes[1][8 * v ..][0..8].*) + @as(Lanes, lanes[2][8 * v ..][0..8].*) + @as(Lanes, lanes[3][8 * v ..][0..8].*);
        }
        if (i == seqs.len) break;
        while (seg + 1 < segments and pos >= step * @as(u32, @intCast(seg + 1))) : (seg += 1) {
            ends[seg] = .{ .seqs = @intCast(i), .lits = lit, .bytes = pos, .row = @intCast(seg + 1) };
        }
    }
    for (seg..segments) |k| ends[k] = .{ .seqs = @intCast(seqs.len), .lits = lit, .bytes = pos, .row = @intCast(k + 1) };
}

pub inline fn segmentsIn(size: anytype) usize {
    return @min(SEGMENTS, size / SEGMENT_MIN);
}

pub fn planSplit(split: *Split, lits: []const u8, block: Sequences, size: u32, part_bytes: u32) usize {
    const segments = segmentsIn(size);
    if (segments < 2) return 0;
    const seqs = block.items;
    if ((seqs.len == 0 or lits.len / seqs.len >= 20) and lits.len >= 10 * SAMPLE) {
        var count: [256]u32 = undefined;
        var tail: [256]u32 = undefined;
        histogram(&count, lits[0..SAMPLE]);
        histogram(&tail, lits[lits.len - SAMPLE ..]);
        var top: u32 = 0;
        for (count, tail) |a, b| top = @max(top, a + b);
        if (top <= (2 * SAMPLE >> 7) + 4) return 0;
    }
    const sums = &split.sums;
    copy.zero(std.mem.sliceAsBytes(sums[0 .. segments + 1]));
    var ends: [SEGMENTS]Part = undefined;
    const step: u32 = @intCast(size / segments);
    if (block.long == .none) countSegments(false, split, &ends, block, segments, step) else countSegments(true, split, &ends, block, segments, step);
    for (ends[0..segments]) |*end| if (end.seqs == seqs.len) {
        end.lits = @intCast(lits.len);
        end.bytes = size;
    };
    var from: u32 = 0;
    for (ends[0..segments], sums[1 .. segments + 1]) |end, *row| {
        if (end.lits > from) histogram(row[0..256], lits[from..end.lits]);
        from = end.lits;
    }
    for (1..segments + 1) |k| {
        const row: [*]u32 = &sums[k];
        const before: [*]const u32 = &sums[k - 1];
        inline for (0..COUNTS / 8) |v| row[8 * v ..][0..8].* = @as(Lanes, row[8 * v ..][0..8].*) + @as(Lanes, before[8 * v ..][0..8].*);
    }
    var cuts: u32 = 0;
    const part_bits = @as(u64, part_bytes) * 8 * 1024;
    cutRange(sums, 0, segments, rangeBits(sums, 0, segments, part_bits), part_bits, &cuts);
    var n: usize = 0;
    for (1..segments) |k| if (cuts >> @intCast(k) & 1 != 0) {
        split.parts[n] = ends[k - 1];
        n += 1;
    };
    split.parts[n] = ends[segments - 1];
    return n + 1;
}

inline fn repeatOffset(rep: [3]u32, off_base: u32, no_literals: bool) u32 {
    const which = off_base - 1 + @intFromBool(no_literals);
    return if (which == 3) rep[0] -% 1 else rep[which];
}

inline fn nextRep(rep: [3]u32, off_base: u32, no_literals: bool) [3]u32 {
    const r0 = rep[0];
    const r1 = rep[1];
    const r2 = rep[2];
    if (off_base > 3) return .{ off_base - 3, r0, r1 };
    return switch (off_base - 1 + @intFromBool(no_literals)) {
        0 => .{ r0, r1, r2 },
        1 => .{ r1, r0, r2 },
        2 => .{ r2, r0, r1 },
        else => .{ r0 -% 1, r0, r1 },
    };
}

pub fn replayOffsets(rep: *[3]u32, seqs: []const Sequence, long: Long, long_at: usize) void {
    var now = rep.*;
    for (seqs, 0..) |q, i| now = nextRep(now, q.off_base, q.lit_len == 0 and !(long == .lit and i == long_at));
    rep.* = now;
}

pub fn restateOffsets(seen: *[3]u32, made: *[3]u32, seqs: []Sequence, long: Long, long_at: usize) void {
    var theirs = seen.*;
    var ours = made.*;
    for (seqs, 0..) |*q, i| {
        const no_literals = q.lit_len == 0 and !(long == .lit and i == long_at);
        const code = q.off_base;
        if (code <= 3) {
            const offset = repeatOffset(ours, code, no_literals);
            if (repeatOffset(theirs, code, no_literals) != offset) q.off_base = offset + 3;
        }
        ours = nextRep(ours, code, no_literals);
        theirs = nextRep(theirs, q.off_base, no_literals);
    }
    seen.* = theirs;
    made.* = ours;
}

test "[property] - [zstd entropy]: normalized counts fill the table, give every symbol that occurs a share, and read back from their description" {
    var rng = std.Random.DefaultPrng.init(2048);
    const r = rng.random();
    var done: usize = 0;
    for (0..3000) |_| {
        var count: [entropy.ML_MAX + 1]u32 = @splat(0);
        const width = r.intRangeAtMost(usize, 2, count.len);
        const most = @as(u32, 1) << r.uintAtMost(u5, 11);
        const skewed = r.boolean();
        for (count[0..width]) |*c| {
            const top = if (skewed) @as(u32, 1) << r.uintAtMost(u5, 11) else most;
            if (r.uintLessThan(u8, 3) != 0) c.* = 1 + r.uintLessThan(u32, top);
        }
        count[0] += 1;
        count[width - 1] += 1;
        var total: usize = 0;
        var used: u64 = 0;
        for (count, 0..) |c, s| {
            total += c;
            used |= @as(u64, @intFromBool(c != 0)) << @intCast(s);
        }
        const log = optimalLog(entropy.Kind.ml.maxLog(), total, @intCast(width - 1), 2);
        for ([_]bool{ false, true }) |low_prob| {
            var norm: Norm = undefined;
            normalize(&norm, log, &count, used, total, low_prob) catch continue;
            var sum: u32 = 0;
            for (norm, count) |share, c| {
                try std.testing.expect(if (c == 0) share == 0 else share > 0 or (low_prob and share == -1));
                sum += @abs(share);
            }
            try std.testing.expectEqual(@as(u32, 1) << @intCast(log), sum);
            var described_as: [NCOUNT_MAX]u8 = undefined;
            const len = writeNCount(&described_as, &norm, used, log);
            var read: Norm = undefined;
            var max_symbol: u32 = entropy.ML_MAX;
            var read_log: u32 = undefined;
            try std.testing.expectEqual(len, try entropy.readNCount(&read, &max_symbol, &read_log, entropy.Kind.ml.maxLog(), described_as[0..len]));
            try std.testing.expectEqual(log, read_log);
            try std.testing.expectEqualSlices(i16, &norm, &read);
            done += 1;
        }
    }
    try std.testing.expect(done > 5000);
}

test "[property] - [zstd huffman]: every count table gives a complete code within the limit, and no symbol a longer one than a rarer symbol" {
    var rng = std.Random.DefaultPrng.init(1100);
    const r = rng.random();
    var limited: usize = 0;
    var described_codes: usize = 0;
    for (0..400) |_| {
        var count: [256]u32 = @splat(0);
        const width = r.intRangeAtMost(usize, 2, count.len);
        for (count[0..width]) |*c| {
            if (r.uintLessThan(u8, 4) != 0) c.* = 1 + r.uintLessThan(u32, @as(u32, 1) << r.uintAtMost(u5, 16));
        }
        count[0] += 1;
        count[width - 1] += 1;
        var code: HufCode = undefined;
        var symbols = countedAs(&count, 0);
        for (&symbols) |*word| word.* = ~word.*;
        const made = huffmanLengths(&code, &count, symbols, std.mem.max(u32, &count), HUF_LOG_MAX);
        limited += @intFromBool(code.log == HUF_LOG_MAX);
        try std.testing.expectEqual(hufCost(&code, &count).?, made.bits >> 3);
        var table: [256]u8 = undefined;
        if (writeHuffmanTable(&table, &code, &made.ranks)) |len| {
            var weights: [256]u8 = undefined;
            var read: u32 = undefined;
            try std.testing.expectEqual(len, (try entropy.readWeights(&weights, &read, table[0..len])).header);
            try std.testing.expectEqual(width, read);
            for (weights[0..width], code.bits[0..width]) |weight, bits| try std.testing.expectEqual(if (bits == 0) 0 else code.log + 1 - bits, weight);
            described_codes += 1;
        }
        var used: u32 = 0;
        var rarest: [HUF_LOG_MAX + 1]u32 = @splat(std.math.maxInt(u32));
        for (count, code.bits) |c, bits| {
            try std.testing.expectEqual(c == 0, bits == 0);
            if (c == 0) continue;
            used += @as(u32, 1) << @intCast(code.log - bits);
            rarest[bits] = @min(rarest[bits], c);
        }
        try std.testing.expectEqual(@as(u32, 1) << code.log, used);
        for (count, code.bits) |c, bits| {
            for (rarest[1..@max(bits, 1)]) |shorter| try std.testing.expect(c <= shorter);
        }
    }
    try std.testing.expect(limited > 100);
    try std.testing.expect(described_codes > 300);
}

test "[property] - [zstd entropy]: a coding table lists each symbol's states as the decoder spreads them" {
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    for (0..600) |round| {
        const log: u5 = 5 + @as(u5, @intCast(round % 5));
        const low = round % 3 == 0;
        var norm: Norm = @splat(0);
        var left = @as(u32, 1) << log;
        var s: usize = 0;
        while (left > 0) : (s += 1) {
            if (s < norm.len - 1 and r.uintLessThan(u8, 4) == 0) continue;
            const share = if (s == norm.len - 1) left else 1 + r.uintLessThan(u32, @min(left, @as(u32, 1) << r.uintAtMost(u5, log)));
            norm[s] = if (low and share == 1) -1 else @intCast(share);
            left -= share;
        }
        var used: u64 = 0;
        for (norm, 0..) |share, symbol| used |= @as(u64, @intFromBool(share != 0)) << @intCast(symbol);
        var table: FseTable = undefined;
        table.build(&norm, used, log);
        var spread: [1 << entropy.LL_MAX_LOG]u8 = undefined;
        var next: [256]u16 = undefined;
        entropy.spreadSymbols(&spread, &norm, entropy.ML_MAX, log, &next);
        var seen: Norm = @splat(0);
        for (spread[0 .. @as(usize, 1) << log], 0..) |symbol, u| {
            const share: u32 = @abs(norm[symbol]);
            const at = table.delta_find[symbol] + @as(i32, @intCast(share)) + seen[symbol];
            try std.testing.expectEqual((@as(usize, 1) << log) + u, table.states[@intCast(at)]);
            seen[symbol] += 1;
        }
    }
}

test "[unit] - [zstd split]: the fixed-point c log2 c is within 0.002 bit per count of the exact value" {
    var c: u32 = 1;
    while (c <= BLOCK_MAX) : (c += 1) {
        const got: f64 = @floatFromInt(selfBits(@splat(c))[0]);
        const count: f64 = @floatFromInt(c);
        try std.testing.expect(@abs(got - count * @log2(count) * 1024) <= count * 2.048 + 1);
    }
    try std.testing.expectEqual(@as(u32, 0), selfBits(@splat(0))[0]);
}

test "[property] - [zstd prices]: a symbol costs its share of the counts, one that does not occur more, and literals never more than a byte when stored" {
    var rng = std.Random.DefaultPrng.init(17);
    const r = rng.random();
    var stored: usize = 0;
    var own: usize = 0;
    for (0..300) |_| {
        var counts = START;
        const kinds = r.intRangeAtMost(usize, 2, 256);
        for (0..r.uintLessThan(usize, 9000)) |_| counts[@min(r.uintLessThan(usize, kinds), r.uintLessThan(usize, kinds))] += 1;
        for ([_]usize{ LL_AT, ML_AT, OF_AT }) |at| {
            const width = 1 + r.uintLessThan(usize, 14);
            for (0..r.uintLessThan(usize, 2000)) |_| counts[at + r.uintLessThan(usize, width)] += 1;
        }
        var prices: Counts = undefined;
        priceCounts(&counts, &prices);
        const given: Counts = @as(@Vector(COUNTS, u32), FIXED) + @as(@Vector(COUNTS, u32), EXTRA);
        for ([_][2]usize{ .{ 0, 256 }, .{ LL_AT, LL_AT + 36 }, .{ ML_AT, ML_AT + 53 }, .{ OF_AT, OF_AT + 14 } }) |stream| {
            const at, const end = stream;
            var total: f64 = 0;
            for (counts[at..end]) |c| total += @floatFromInt(c);
            const plain = if (at == 0) prices[0] == 8 * ONE_BIT and prices[1] == 8 * ONE_BIT else std.mem.eql(u32, prices[at..end], given[at..end]);
            if (plain) {
                stored += 1;
                continue;
            }
            own += 1;
            for (counts[at..end], prices[at..end], EXTRA[at..end]) |c, price, extra| {
                const bits = @as(f64, @floatFromInt(price - extra)) / ONE_BIT;
                const share = @log2(total / @as(f64, @floatFromInt(@max(c, 1))));
                const most: f64 = if (at == 0) 12 else 9;
                if (c == 0) try std.testing.expect(bits > @min(share, most) - 0.01) else try std.testing.expectApproxEqAbs(std.math.clamp(share, @as(f64, if (at == 0) 1 else 0), most), bits, 0.01);
            }
        }
    }
    try std.testing.expect(stored > 30 and own > 500);
}

const RepeatHistory = struct {
    first: u32,
    second: u32,
    third: u32,

    fn take(self: *RepeatHistory, q: Sequence) u32 {
        const first = self.first;
        const second = self.second;
        const third = self.third;
        const no_literals = q.lit_len == 0;
        if (q.off_base > 3) {
            self.first = q.off_base - 3;
            self.second = first;
            self.third = second;
            return q.off_base - 3;
        }
        if (!no_literals and q.off_base == 1) return first;
        if ((!no_literals and q.off_base == 2) or (no_literals and q.off_base == 1)) {
            self.first = second;
            self.second = first;
            return second;
        }
        const offset = if (no_literals and q.off_base == 3) first - 1 else third;
        self.first = offset;
        self.second = first;
        self.third = second;
        return offset;
    }
};

test "[unit] - [zstd split]: after a raw part, restated repeat codes decode to the offsets the parse chose" {
    var rng = std.Random.DefaultPrng.init(8878);
    const r = rng.random();
    var seqs: [512]Sequence = undefined;
    var wanted: [512]u32 = undefined;
    var rewritten: usize = 0;
    for (0..200) |_| {
        const start: [3]u32 = .{ 2 + r.uintLessThan(u32, 9), 12 + r.uintLessThan(u32, 9), 22 + r.uintLessThan(u32, 9) };
        var parse: RepeatHistory = .{ .first = start[0], .second = start[1], .third = start[2] };
        const long_at = r.uintLessThan(usize, seqs.len);
        for (&seqs, &wanted, 0..) |*q, *offset, i| {
            q.* = .{ .off_base = 1 + r.uintLessThan(u32, 3), .lit_len = if (i != long_at and r.boolean()) 0 else 1 + r.uintLessThan(u16, 9), .ml_base = r.uintLessThan(u16, 30) };
            if (r.uintLessThan(u8, 4) == 0 or (q.lit_len == 0 and q.off_base == 3 and parse.first == 1)) q.off_base = 4 + r.uintLessThan(u32, 60);
            offset.* = parse.take(q.*);
        }
        const raw = r.uintLessThan(usize, seqs.len);
        const long_run = seqs[long_at].lit_len;
        seqs[long_at].lit_len = 0;
        var made = start;
        replayOffsets(&made, seqs[0..raw], if (long_at < raw) .lit else .none, long_at);
        var seen = start;
        var codes: usize = 0;
        for (seqs[raw..]) |q| codes += @intFromBool(q.off_base <= 3);
        restateOffsets(&seen, &made, seqs[raw..], if (long_at < raw) .none else .lit, long_at -| raw);
        seqs[long_at].lit_len = long_run;
        for (seqs[raw..]) |q| codes -= @intFromBool(q.off_base <= 3);
        rewritten += codes;
        try std.testing.expectEqual([3]u32{ parse.first, parse.second, parse.third }, made);
        var decoder: RepeatHistory = .{ .first = start[0], .second = start[1], .third = start[2] };
        for (seqs[raw..], wanted[raw..]) |q, offset| try std.testing.expectEqual(offset, decoder.take(q));
        try std.testing.expectEqual([3]u32{ decoder.first, decoder.second, decoder.third }, seen);
    }
    try std.testing.expect(rewritten > 0);
}
