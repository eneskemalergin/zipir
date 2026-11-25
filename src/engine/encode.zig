//! DEFLATE encoding (RFC 1951), a window at a time: `codeWindow` codes `windowSpace()[0..n]`, 32 KiB except in the
//! last window, and the `carried` bytes after it begin the next; `fullFlush` ends on a byte boundary and starts a new
//! history. A stream begins with every head it can read at zero: a stream whole in its first window, at most 2048
//! bytes, reads heads only at the hashes of its own positions and zeroes just those, whatever the workspace held;
//! any other clears every head. The preset tags are the zlib levels the CLI's hidden `--level 1|5|9` alias maps to.

const std = @import("std");
const copy = @import("../kernel/copy.zig");
const codes = @import("codes.zig");

const CLEN_ORDER = codes.CLEN_ORDER;
const LEN_EXTRA = codes.LEN_EXTRA;
const DIST_EXTRA = codes.DIST_EXTRA;
const LEN_BASE = codes.LEN_BASE;
const DIST_BASE = codes.DIST_BASE;
const WINDOW = codes.WINDOW;
const FIXED_LIT_LENS = codes.FIXED_LIT_LENS;
const FIXED_DIST_LENS = codes.FIXED_DIST_LENS;
const bitReverse = codes.bitReverse;
const buildCodes = codes.buildCodes;

const ENCODE_HASH = 65536;

fn rebase(positions: []u16) void {
    const V = @Vector(16, u16);
    var p: usize = 0;
    while (p + 16 <= positions.len) : (p += 16) {
        const values: V = positions[p..][0..16].*;
        positions[p..][0..16].* = values -| @as(V, @splat(WINDOW));
    }
    for (positions[p..]) |*value| value.* -|= WINDOW;
}

fn matchLength(a: []const u8, b: []const u8) usize {
    var n: usize = 0;
    while (n + 32 <= a.len) : (n += 32) {
        const va: @Vector(32, u8) = a[n..][0..32].*;
        const vb: @Vector(32, u8) = b[n..][0..32].*;
        const different = va != vb;
        const mask: u32 = @bitCast(different);
        if (mask != 0) return n + @ctz(mask);
    }
    while (n < a.len and a[n] == b[n]) : (n += 1) {}
    return n;
}

fn distCode(d: usize) usize {
    if (d <= 4) return d - 1;
    const top = std.math.log2_int(usize, d - 1);
    return 2 * @as(usize, top) + (((d - 1) >> (top - 1)) & 1);
}

const BitWriter = struct {
    writer: *std.Io.Writer,
    value: u64 = 0,
    count: u32 = 0,

    fn put(self: *BitWriter, value: u32, n: u5) EncodeError!void {
        std.debug.assert(n <= 16 and (n == 0 or value < (@as(u32, 1) << n)));
        if (n == 0) return;
        if (self.count > 47) try self.drain();
        self.value |= @as(u64, value) << @intCast(self.count);
        self.count += n;
    }

    fn drain(self: *BitWriter) EncodeError!void {
        const n: usize = self.count / 8;
        if (n == 0) return;
        if (self.writer.buffer.len - self.writer.end >= 8) {
            std.mem.writeInt(u64, self.writer.buffer[self.writer.end..][0..8], self.value, .little);
            self.writer.end += n;
        } else {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, self.value, .little);
            try self.writer.writeAll(bytes[0..n]);
        }
        self.value >>= @intCast(n * 8);
        self.count &= 7;
    }

    inline fn add(self: *BitWriter, entry: u64) void {
        self.value |= (entry & 0xffffffff) << @intCast(self.count);
        self.count += @intCast(entry >> 32);
    }

    fn symbol(self: *BitWriter, tree: *const EncodeTree, s: usize) EncodeError!void {
        try self.put(tree.codes[s], @intCast(tree.lens[s]));
    }

    fn alignByte(self: *BitWriter) EncodeError!void {
        const remainder = self.count & 7;
        if (remainder != 0) try self.put(0, @intCast(8 - remainder));
        try self.drain();
    }
};

const EncodeTree = struct {
    lens: [288]u4 = @splat(0),
    codes: [288]u16 = undefined,

    fn build(self: *EncodeTree, freq: []const u32, max_bits: u4) bool {
        var keys: [288]u64 = undefined;
        var n: usize = 0;
        @memset(self.lens[0..freq.len], 0);
        for (freq, 0..) |f, i| {
            keys[n] = @as(u64, f) << 9 | i;
            n += @intFromBool(f != 0);
        }
        if (n == 0) return false;
        if (n == 1) {
            self.lens[@intCast(keys[0] & 511)] = 1;
            var one: [16]u32 = @splat(0);
            one[1] = 1;
            self.assignCodes(freq.len, &one);
            return true;
        }
        sortKeys(keys[0..n]);
        var a: [288]u32 = undefined;
        for (keys[0..n], 0..) |k, i| a[i] = @intCast(k >> 9);
        a[0] += a[1];
        var root: usize = 0;
        var leaf: usize = 2;
        var next: usize = 1;
        while (next < n - 1) : (next += 1) {
            if (leaf >= n or a[root] < a[leaf]) {
                a[next] = a[root];
                a[root] = @intCast(next);
                root += 1;
            } else {
                a[next] = a[leaf];
                leaf += 1;
            }
            if (leaf >= n or (root < next and a[root] < a[leaf])) {
                a[next] += a[root];
                a[root] = @intCast(next);
                root += 1;
            } else {
                a[next] += a[leaf];
                leaf += 1;
            }
        }
        a[n - 2] = 0;
        var j: usize = n - 2;
        while (j > 0) {
            j -= 1;
            a[j] = a[a[j]] + 1;
        }
        var avail: usize = 1;
        var used: usize = 0;
        var depth: u32 = 0;
        var r: isize = @as(isize, @intCast(n)) - 2;
        var out: isize = @as(isize, @intCast(n)) - 1;
        while (avail > 0) {
            while (r >= 0 and a[@intCast(r)] == depth) {
                used += 1;
                r -= 1;
            }
            while (avail > used) {
                a[@intCast(out)] = depth;
                out -= 1;
                avail -= 1;
            }
            avail = 2 * used;
            depth += 1;
            used = 0;
        }
        var count: [33]u32 = @splat(0);
        for (a[0..n]) |l| count[l] += 1;
        var len: usize = a[0];
        while (len > max_bits) : (len -= 1) {
            while (count[len] > 0) {
                var k = len - 2;
                while (count[k] == 0) k -= 1;
                count[len] -= 2;
                count[len - 1] += 1;
                count[k + 1] += 2;
                count[k] -= 1;
            }
        }
        var s: usize = n;
        for (1..@as(usize, max_bits) + 1) |l| {
            for (0..count[l]) |_| {
                s -= 1;
                self.lens[@intCast(keys[s] & 511)] = @intCast(l);
            }
        }
        self.assignCodes(freq.len, count[0..16]);
        return true;
    }

    fn assignCodes(self: *EncodeTree, symbols: usize, count: *const [16]u32) void {
        var next: [16]u16 = undefined;
        var code: u32 = 0;
        next[0] = 0;
        for (1..16) |l| {
            code = (code + count[l - 1]) << 1;
            next[l] = @truncate(code);
        }
        for (self.lens[0..symbols], self.codes[0..symbols]) |len, *c| {
            c.* = bitReverse(next[len], len);
            next[len] +%= @intFromBool(len != 0);
        }
    }

    fn sortKeys(keys: []u64) void {
        var top: u64 = 0;
        for (keys) |k| top |= k;
        const freq_bits = 64 - @clz(top >> 9);
        if (freq_bits > 18) return std.sort.pdq(u64, keys, {}, std.sort.asc(u64));
        const passes = (freq_bits + 5) / 6;
        var other: [288]u64 = undefined;
        var from = keys;
        var to: []u64 = other[0..keys.len];
        inline for (0..3) |pass| {
            if (pass < passes) {
                const shift = 9 + 6 * pass;
                var start: [64]u16 = @splat(0);
                for (from) |k| start[@intCast((k >> shift) & 63)] += 1;
                var sum: u16 = 0;
                for (&start) |*c| {
                    const here = c.*;
                    c.* = sum;
                    sum += here;
                }
                for (from) |k| {
                    const b: usize = @intCast((k >> shift) & 63);
                    to[start[b]] = k;
                    start[b] += 1;
                }
                const swap = from;
                from = to;
                to = swap;
            }
        }
        if (from.ptr != keys.ptr) @memcpy(keys, from);
    }

    fn canonical(self: *EncodeTree, count: usize) bool {
        buildCodes(self.lens[0..count], self.codes[0..count], .symbols) catch return false;
        for (self.lens[0..count], self.codes[0..count]) |n, *code| code.* = bitReverse(code.*, n);
        return true;
    }
};

const CodeRuns = struct {
    symbols: [316]u8 = undefined,
    extras: [316]u8 = undefined,
    widths: [316]u5 = undefined,
    freq: [19]u32 = @splat(0),
    count: usize = 0,

    fn add(self: *CodeRuns, s: u8, e: u8, w: u5) void {
        self.symbols[self.count] = s;
        self.extras[self.count] = e;
        self.widths[self.count] = w;
        self.freq[s] += 1;
        self.count += 1;
    }

    fn encode(self: *CodeRuns, lengths: []const u4) void {
        var p: usize = 0;
        while (p < lengths.len) {
            const value = lengths[p];
            var end = p + 1;
            while (end < lengths.len and lengths[end] == value) : (end += 1) {}
            var left = end - p;
            if (value != 0) {
                self.add(value, 0, 0);
                left -= 1;
            }
            while (left != 0) {
                if (value == 0 and left >= 11) {
                    const n = @min(left, 138);
                    self.add(18, @intCast(n - 11), 7);
                    left -= n;
                } else if (value == 0 and left >= 3) {
                    const n = @min(left, 10);
                    self.add(17, @intCast(n - 3), 3);
                    left -= n;
                } else if (value != 0 and left >= 3) {
                    const n = @min(left, 6);
                    self.add(16, @intCast(n - 3), 2);
                    left -= n;
                } else {
                    self.add(value, 0, 0);
                    left -= 1;
                }
            }
            p = end;
        }
    }
};

const LEN_CODE: [256]u8 = blk: {
    @setEvalBranchQuota(10000);
    var result: [256]u8 = undefined;
    for (&result, 0..) |*c, i| {
        var k: usize = 0;
        while (k + 1 < LEN_BASE.len and LEN_BASE[k + 1] <= i + 3) : (k += 1) {}
        c.* = @intCast(k);
    }
    break :blk result;
};
const FIXED_LIT: EncodeTree = blk: {
    @setEvalBranchQuota(10000);
    var tree: EncodeTree = .{};
    tree.lens = FIXED_LIT_LENS;
    if (!tree.canonical(288)) @compileError("invalid fixed Huffman tree");
    break :blk tree;
};
const FIXED_DIST: EncodeTree = blk: {
    @setEvalBranchQuota(10000);
    var tree: EncodeTree = .{};
    @memcpy(tree.lens[0..32], &FIXED_DIST_LENS);
    if (!tree.canonical(32)) @compileError("invalid fixed Huffman tree");
    break :blk tree;
};

pub const Preset = enum(u4) { fast = 1, even = 5, dense = 9 };

const ICF_NONE: u32 = 30;
const ICF_LITERAL: u32 = 31;
const ICF_CAP = WINDOW + 4;
const ICF_DIRECT = 256;

const FAST_HASH = 32768;
const SPARSE_CLEAR = 2048;

const LOG2_FRACTION: [256]f64 = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]f64 = undefined;
    for (&t, 0..) |*e, i| e.* = @log2(1.0 + @as(f64, @floatFromInt(i)) / 256.0);
    break :blk t;
};

fn log2Table(x: u32) f64 {
    if (x == 0) return 0;
    const e = std.math.log2_int(u32, x);
    const m: u32 = if (e >= 8) (x >> @intCast(e - 8)) & 0xff else (x << @intCast(8 - e)) & 0xff;
    return @as(f64, @floatFromInt(e)) + LOG2_FRACTION[m];
}

fn fastHash(v: u32) usize {
    return (v *% 0x1e35a7bd) >> 17;
}

const EncodeError = std.Io.Writer.Error;

pub const Encoder = struct {
    window: [3 * WINDOW]u8 = undefined,
    head: [ENCODE_HASH]u16 = undefined,
    previous: [WINDOW]u16 = undefined,
    lit_freq: [286]u32 = undefined,
    dist_freq: [30]u32 = undefined,
    icf: [ICF_CAP]u32 = undefined,
    icf_count: usize = undefined,
    out: *std.Io.Writer = undefined,
    bit_value: u64 = 0,
    bit_count: u32 = 0,
    preset: Preset = .even,
    history: usize = 0,
    size: u64 = 0,
    skip_search: bool = false,
    pending: bool = false,
    clear_due: bool = false,
    first_lit: [286]u32 = undefined,
    first_dist: [30]u32 = undefined,
    first_tokens: usize = 0,

    pub fn encodeBlock(self: *Encoder, comptime Check: type, input: []const u8, writer: *std.Io.Writer, check: *Check, preset: Preset) EncodeError!void {
        std.debug.assert(input.len <= 2 * WINDOW);
        return self.encodeSlice(Check, input, writer, check, preset, true);
    }

    pub fn encodeSlice(self: *Encoder, comptime Check: type, input: []const u8, writer: *std.Io.Writer, check: *Check, preset: Preset, comptime block: bool) EncodeError!void {
        self.begin(writer, preset, block);
        var at: usize = 0;
        while (true) {
            const n = @min(input.len - at, WINDOW + 1);
            @memcpy(self.window[self.history..][0..n], input[at..][0..n]);
            const last = n <= WINDOW;
            try self.codeWindow(Check, check, if (last) n else WINDOW, if (last) 0 else 1, last, last, block);
            if (last) break;
            at += WINDOW;
        }
        try self.finish();
    }

    pub fn begin(self: *Encoder, writer: *std.Io.Writer, preset: Preset, comptime block: bool) void {
        self.clear_due = true;
        self.out = writer;
        self.bit_value = 0;
        self.bit_count = 0;
        self.preset = preset;
        self.history = 0;
        self.size = 0;
        self.skip_search = block;
        self.pending = false;
    }

    pub fn windowSpace(self: *Encoder) []u8 {
        return self.window[self.history..][0 .. 2 * WINDOW];
    }

    pub fn codeWindow(self: *Encoder, comptime Check: type, check: *Check, n: usize, carried: usize, last: bool, final: bool, comptime block: bool) EncodeError!void {
        std.debug.assert(n <= WINDOW and (last or n == WINDOW) and carried <= WINDOW and (last or !final));
        var bits: BitWriter = .{ .writer = self.out, .value = self.bit_value, .count = self.bit_count };
        defer {
            self.bit_value = bits.value;
            self.bit_count = bits.count;
        }
        const preset = self.preset;
        const history = self.history;
        const end = history + n;
        if (self.clear_due) @call(.never_inline, clear, .{ self, n, last, preset, block });
        check.update(self.window[history..end]);
        self.size +%= n;
        if (history != 0) {
            if (preset == .fast) {
                var p = history - 8;
                while (p < history and p + 4 <= end) : (p += 1) {
                    const h = fastHash(std.mem.readInt(u32, self.window[p..][0..4], .little));
                    if (block) self.previous[h] = self.head[h];
                    self.head[h] = @intCast(p);
                }
            } else {
                var p = history - 2;
                while (p < history and p + 3 <= end) : (p += 1) self.insert(p, if (preset == .even) self.hash(p, end, 5) else self.hash(p, end, 4));
            }
        }
        if (preset == .fast and !block) {
            self.parseFast(history, end, !self.pending);
            if (!last and !self.pending) {
                self.pending = true;
            } else {
                _ = try self.emit(&bits, self.window[if (self.pending) 0 else history..end], final);
                self.pending = false;
            }
        } else if (preset == .fast) {
            self.parseFastBlock(history, end, !self.pending);
            if (!last and !self.pending) {
                self.first_lit = self.lit_freq;
                self.first_dist = self.dist_freq;
                self.first_tokens = self.icf_count;
                self.pending = true;
            } else if (self.pending) {
                _ = try self.emitPair(&bits, end, final, &self.first_lit, &self.first_dist, self.first_tokens);
                self.pending = false;
            } else {
                _ = try self.emit(&bits, self.window[history..end], final);
            }
        } else {
            if (preset == .even) self.parse(history, end, preset, self.skip_search, !self.pending, 5, false, block) else self.parse(history, end, preset, self.skip_search, !self.pending, 4, true, block);
            if (!last and !self.pending) {
                self.first_lit = self.lit_freq;
                self.first_dist = self.dist_freq;
                self.first_tokens = self.icf_count;
                self.pending = true;
            } else if (self.pending) {
                self.skip_search = try self.emitPair(&bits, end, final, &self.first_lit, &self.first_dist, self.first_tokens);
                self.pending = false;
            } else {
                self.skip_search = try self.emit(&bits, self.window[history..end], final);
            }
        }
        if (last) return;
        if (history != 0) {
            @memcpy(self.window[0..WINDOW], self.window[WINDOW..][0..WINDOW]);
            rebase(self.headsFor(preset));
            if (preset != .fast) rebase(&self.previous) else if (block) rebase(self.previous[0..FAST_HASH]);
            @memcpy(self.window[WINDOW..][0..carried], self.window[2 * WINDOW ..][0..carried]);
        }
        self.history = WINDOW;
    }

    pub fn finish(self: *Encoder) EncodeError!void {
        var bits: BitWriter = .{ .writer = self.out, .value = self.bit_value, .count = self.bit_count };
        try bits.alignByte();
        self.bit_value = 0;
        self.bit_count = 0;
    }

    pub fn fullFlush(self: *Encoder) EncodeError!void {
        var bits: BitWriter = .{ .writer = self.out, .value = self.bit_value, .count = self.bit_count };
        try bits.put(0, 3);
        try bits.alignByte();
        try bits.put(0, 16);
        try bits.put(0xffff, 16);
        try bits.drain();
        const size = self.size;
        self.begin(self.out, self.preset, false);
        self.size = size;
    }

    fn clear(self: *Encoder, n: usize, last: bool, preset: Preset, comptime block: bool) void {
        std.debug.assert(self.history == 0);
        self.clear_due = false;
        if (last and n <= SPARSE_CLEAR) self.clearHashed(n, preset, block) else self.clearTables(preset, block);
    }

    fn clearTables(self: *Encoder, preset: Preset, comptime block: bool) void {
        copy.zero(std.mem.sliceAsBytes(self.headsFor(preset)));
        if (block and preset == .fast) copy.zero(std.mem.asBytes(self.previous[0..FAST_HASH]));
    }

    fn clearHashed(self: *Encoder, end: usize, preset: Preset, comptime block: bool) void {
        var p: usize = 0;
        switch (preset) {
            .fast => while (p + 4 <= end) : (p += 1) {
                const h = fastHash(std.mem.readInt(u32, self.window[p..][0..4], .little));
                self.head[h] = 0;
                if (block) self.previous[h] = 0;
            },
            .even => while (p + 3 <= end) : (p += 1) {
                self.head[self.hash(p, end, 5)] = 0;
            },
            .dense => while (p + 3 <= end) : (p += 1) {
                self.head[self.hash(p, end, 4)] = 0;
            },
        }
    }

    fn headsFor(self: *Encoder, preset: Preset) []u16 {
        return if (preset == .fast) self.head[0..FAST_HASH] else self.head[0..];
    }

    fn hash(self: *const Encoder, p: usize, end: usize, comptime key: u4) usize {
        if (key == 5) {
            const v = if (p + 8 <= end) std.mem.readInt(u64, self.window[p..][0..8], .little) & 0xff_ffff_ffff else blk: {
                var bytes: [8]u8 = @splat(0);
                const n = @min(5, end - p);
                @memcpy(bytes[0..n], self.window[p..][0..n]);
                break :blk std.mem.readInt(u64, &bytes, .little);
            };
            return @intCast((v *% 0x9e3779b97f4a7c15) >> 48);
        }
        const v = if (p + 4 <= end)
            std.mem.readInt(u32, self.window[p..][0..4], .little)
        else
            @as(u32, self.window[p]) | (@as(u32, self.window[p + 1]) << 8) | (@as(u32, self.window[p + 2]) << 16);
        return (v *% 0x1e35a7bd) >> 16;
    }

    fn insert(self: *Encoder, p: usize, h: usize) void {
        self.previous[p & (WINDOW - 1)] = self.head[h];
        self.head[h] = @intCast(p + 1);
    }

    const Match = struct { len: usize = 2, dist: usize = 0 };

    fn find(self: *const Encoder, p: usize, end: usize, budget: usize, nice: usize, h: usize) Match {
        var best: Match = .{};
        if (p + 3 > end) return best;
        const limit = @min(258, end - p);
        const lower = p -| WINDOW;
        var entry = self.head[h];
        var attempts = budget;
        while (entry != 0 and attempts != 0) : (attempts -= 1) {
            const q: usize = entry - 1;
            if (q < lower or q >= p) break;
            const head_same = std.mem.readInt(u16, self.window[q..][0..2], .little) == std.mem.readInt(u16, self.window[p..][0..2], .little);
            const end_same = if (best.len >= 3)
                std.mem.readInt(u32, self.window[q + best.len - 3 ..][0..4], .little) == std.mem.readInt(u32, self.window[p + best.len - 3 ..][0..4], .little)
            else
                self.window[q + best.len] == self.window[p + best.len];
            if (head_same and end_same) {
                const len = matchLength(self.window[p..][0..limit], self.window[q..][0..limit]);
                if (len > best.len) {
                    best = .{ .len = len, .dist = p - q };
                    if (len >= nice or len == limit) break;
                }
            }
            const next = self.previous[q & (WINDOW - 1)];
            if (next >= entry) break;
            entry = next;
        }
        return best;
    }

    noinline fn findLonger(self: *const Encoder, p: usize, end: usize, budget: usize, nice: usize, h: usize, beat: usize) Match {
        var best: Match = .{ .len = beat };
        if (p + 3 > end) return best;
        const limit = @min(258, end - p);
        if (beat >= limit) return best;
        const lower = p -| WINDOW;
        var entry = self.head[h];
        var attempts = budget;
        while (entry != 0 and attempts != 0) : (attempts -= 1) {
            const q: usize = entry - 1;
            if (q < lower or q >= p) break;
            if (std.mem.readInt(u32, self.window[q + best.len - 3 ..][0..4], .little) == std.mem.readInt(u32, self.window[p + best.len - 3 ..][0..4], .little) and
                std.mem.readInt(u16, self.window[q..][0..2], .little) == std.mem.readInt(u16, self.window[p..][0..2], .little))
            {
                const len = matchLength(self.window[p..][0..limit], self.window[q..][0..limit]);
                if (len > best.len) {
                    best = .{ .len = len, .dist = p - q };
                    if (len >= nice or len == limit) break;
                }
            }
            const next = self.previous[q & (WINDOW - 1)];
            if (next >= entry) break;
            entry = next;
        }
        return best;
    }

    fn minLenFor(comptime dense: bool, lit_freq: *const [286]u32) usize {
        const len = minMatchFor(lit_freq);
        return if (dense) len else 3;
    }

    fn minMatchFor(lit_freq: *const [286]u32) usize {
        var distinct: usize = 0;
        for (lit_freq[0..256]) |f| distinct += @intFromBool(f != 0);
        if (distinct == 0) return 3;
        const table = [_]struct { below: usize, len: usize }{ .{ .below = 6, .len = 9 }, .{ .below = 8, .len = 8 }, .{ .below = 10, .len = 7 }, .{ .below = 16, .len = 6 }, .{ .below = 45, .len = 5 }, .{ .below = 80, .len = 4 } };
        for (table) |row| if (distinct < row.below) return row.len;
        return 3;
    }

    fn entropyBits(counts: *const [256]u32, n: usize) f64 {
        if (n == 0) return 0;
        const total: f64 = @floatFromInt(n);
        var bits: f64 = 0;
        for (counts) |c| {
            if (c == 0) continue;
            const f: f64 = @floatFromInt(c);
            bits -= f * @log2(f / total);
        }
        return bits / total;
    }

    fn hasEarlyMatch(self: *const Encoder, start: usize, end: usize, comptime key: u4) bool {
        const lower = start -| WINDOW;
        const stop = @min(end, start + 1024);
        var p = start;
        while (p + 4 <= stop) : (p += 1) {
            const h = self.hash(p, end, key);
            const entry = self.head[h];
            if (entry == 0) continue;
            const q: usize = entry - 1;
            if (q < lower or q >= p) continue;
            if (std.mem.readInt(u32, self.window[p..][0..4], .little) ==
                std.mem.readInt(u32, self.window[q..][0..4], .little)) return true;
        }
        return false;
    }

    fn parseFast(self: *Encoder, start: usize, end: usize, fresh: bool) void {
        if (fresh) {
            @memset(&self.lit_freq, 0);
            @memset(&self.dist_freq, 0);
            self.lit_freq[256] = 1;
            self.icf_count = 0;
        }
        var n = self.icf_count;
        var p = start;
        var misses: usize = 0;
        while (p + 9 <= end) {
            const v0 = std.mem.readInt(u64, self.window[p..][0..8], .little);
            const v1 = std.mem.readInt(u64, self.window[p + 1 ..][0..8], .little);
            const h0 = fastHash(@truncate(v0));
            const h1 = fastHash(@truncate(v1));
            const e0: usize = self.head[h0];
            self.head[h0] = @intCast(p);
            const e1: usize = self.head[h1];
            self.head[h1] = @intCast(p + 1);
            const d0 = ((p -% e0 -% 1) & (WINDOW - 1)) + 1;
            const d1 = ((p -% e1) & (WINDOW - 1)) + 1;
            const x0 = v0 ^ std.mem.readInt(u64, self.window[p - @min(d0, p) ..][0..8], .little);
            const x1 = v1 ^ std.mem.readInt(u64, self.window[p + 1 - @min(d1, p + 1) ..][0..8], .little);
            const lit0: u8 = @truncate(v0);
            var m = p;
            var x = x0;
            var d = d0;
            if (@as(u32, @truncate(x0)) != 0 or d0 > p) {
                if (@as(u32, @truncate(x1)) != 0 or d1 > p + 1) {
                    n = self.literalPairs(n, p, 2);
                    misses += 1;
                    p += 2;
                    const extra = @min(misses >> 4, end - p) & ~@as(usize, 1);
                    n = self.literalPairs(n, p, extra);
                    p += extra;
                    continue;
                }
                self.icf[n] = @as(u32, lit0) | ICF_NONE << 10;
                n += 1;
                self.lit_freq[lit0] += 1;
                m = p + 1;
                x = x1;
                d = d1;
            }
            const limit = @min(258, end - m);
            const len: usize = if (x != 0) @ctz(x) / 8 else 8 + matchLength(self.window[m + 8 ..][0 .. limit - 8], self.window[m - d + 8 ..][0 .. limit - 8]);
            const dc = distCode(d);
            self.icf[n] = @as(u32, @intCast(254 + len)) | @as(u32, @intCast(dc)) << 10 | @as(u32, @intCast(d - DIST_BASE[dc])) << 19;
            n += 1;
            self.lit_freq[257 + @as(usize, LEN_CODE[len - 3])] += 1;
            self.dist_freq[dc] += 1;
            misses = 0;
            var q = p + 2;
            while (q <= m + 2) : (q += 1) self.head[fastHash(std.mem.readInt(u32, self.window[q..][0..4], .little))] = @intCast(q);
            p = m + len;
        }
        const tail = (end -| p) & ~@as(usize, 1);
        n = self.literalPairs(n, p, tail);
        p += tail;
        if (p < end) {
            self.icf[n] = @as(u32, self.window[p]) | ICF_NONE << 10;
            n += 1;
            self.lit_freq[self.window[p]] += 1;
        }
        std.debug.assert(n <= ICF_CAP);
        self.icf_count = n;
    }

    fn parseFastBlock(self: *Encoder, start: usize, end: usize, fresh: bool) void {
        if (fresh) {
            @memset(&self.lit_freq, 0);
            @memset(&self.dist_freq, 0);
            self.lit_freq[256] = 1;
            self.icf_count = 0;
        }
        var n = self.icf_count;
        var p = start;
        var held: ?u8 = null;
        var misses: usize = 0;
        while (p + 8 <= end) {
            const v = std.mem.readInt(u64, self.window[p..][0..8], .little);
            const h = fastHash(@truncate(v));
            const e0: usize = self.head[h];
            const e1: usize = self.previous[h];
            self.previous[h] = @intCast(e0);
            self.head[h] = @intCast(p);
            const d0 = ((p -% e0 -% 1) & (WINDOW - 1)) + 1;
            const d1 = ((p -% e1 -% 1) & (WINDOW - 1)) + 1;
            const x0 = v ^ std.mem.readInt(u64, self.window[p - @min(d0, p) ..][0..8], .little);
            const x1 = v ^ std.mem.readInt(u64, self.window[p - @min(d1, p) ..][0..8], .little);
            const l0: usize = if (d0 > p) 0 else @ctz(x0) / 8;
            const l1: usize = if (d1 > p) 0 else @ctz(x1) / 8;
            const use1 = l1 > l0;
            const x = if (use1) x1 else x0;
            var d = if (use1) d1 else d0;
            const l = @max(l0, l1);
            if (l < 4) {
                const byte: u8 = @truncate(v);
                self.lit_freq[byte] += 1;
                if (held) |first| {
                    self.icf[n] = @as(u32, first) | (ICF_LITERAL + @as(u32, byte)) << 10;
                    n += 1;
                    held = null;
                } else held = byte;
                misses += 1;
                p += 1;
                if (misses >= 16) {
                    const extra = @min(misses >> 4, end - p);
                    for (self.window[p..][0..extra]) |b| {
                        self.lit_freq[b] += 1;
                        if (held) |first| {
                            self.icf[n] = @as(u32, first) | (ICF_LITERAL + @as(u32, b)) << 10;
                            n += 1;
                            held = null;
                        } else held = b;
                    }
                    p += extra;
                }
                continue;
            }
            if (held) |first| {
                self.icf[n] = @as(u32, first) | ICF_NONE << 10;
                n += 1;
                held = null;
            }
            const limit = @min(258, end - p);
            var len: usize = l;
            if (x == 0) {
                len = 8 + matchLength(self.window[p + 8 ..][0 .. limit - 8], self.window[p - d + 8 ..][0 .. limit - 8]);
                if (l0 == 8 and l1 == 8 and d1 != d and len < limit) {
                    const other = 8 + matchLength(self.window[p + 8 ..][0 .. limit - 8], self.window[p - d1 + 8 ..][0 .. limit - 8]);
                    if (other > len) {
                        len = other;
                        d = d1;
                    }
                }
            }
            const dc = distCode(d);
            self.icf[n] = @as(u32, @intCast(254 + len)) | @as(u32, @intCast(dc)) << 10 | @as(u32, @intCast(d - DIST_BASE[dc])) << 19;
            n += 1;
            self.lit_freq[257 + @as(usize, LEN_CODE[len - 3])] += 1;
            self.dist_freq[dc] += 1;
            misses = 0;
            var q = p + 1;
            const insert_end = p + @min(len, 12);
            while (q < insert_end and q + 4 <= end) : (q += 1) {
                const hq = fastHash(std.mem.readInt(u32, self.window[q..][0..4], .little));
                self.previous[hq] = self.head[hq];
                self.head[hq] = @intCast(q);
            }
            p += len;
        }
        while (p < end) : (p += 1) {
            const byte = self.window[p];
            self.lit_freq[byte] += 1;
            if (held) |first| {
                self.icf[n] = @as(u32, first) | (ICF_LITERAL + @as(u32, byte)) << 10;
                n += 1;
                held = null;
            } else held = byte;
        }
        if (held) |byte| {
            self.icf[n] = @as(u32, byte) | ICF_NONE << 10;
            n += 1;
        }
        std.debug.assert(n <= ICF_CAP);
        self.icf_count = n;
    }

    inline fn literalPairs(self: *Encoder, n: usize, p: usize, count: usize) usize {
        var k: usize = 0;
        while (k < count) : (k += 2) {
            const a = self.window[p + k];
            const b = self.window[p + k + 1];
            self.icf[n + k / 2] = @as(u32, a) | (ICF_LITERAL + @as(u32, b)) << 10;
            self.lit_freq[a] += 1;
            self.lit_freq[b] += 1;
        }
        return n + count / 2;
    }

    fn parse(self: *Encoder, start: usize, end: usize, preset: Preset, skip_search: bool, fresh: bool, comptime key: u4, comptime dense: bool, comptime block: bool) void {
        if (fresh) {
            @memset(&self.lit_freq, 0);
            @memset(&self.dist_freq, 0);
            self.lit_freq[256] = 1;
            self.icf_count = 0;
        }
        std.debug.assert(preset != .fast);
        const budget: usize = if (dense) 100 else if (block) 32 else 12;
        const nice: usize = if (dense) 130 else if (block) 258 else 96;
        var p = start;
        var n = self.icf_count;
        var held: ?u8 = null;
        if (skip_search and !self.hasEarlyMatch(start, end, key)) search_off: {
            var counts: [4][256]u32 = @splat(@splat(0));
            var q = start;
            while (q + 4 <= end) : (q += 4) {
                counts[0][self.window[q]] += 1;
                counts[1][self.window[q + 1]] += 1;
                counts[2][self.window[q + 2]] += 1;
                counts[3][self.window[q + 3]] += 1;
            }
            while (q < end) : (q += 1) counts[0][self.window[q]] += 1;
            var total: [256]u32 = undefined;
            for (&total, 0..) |*t, b| t.* = counts[0][b] + counts[1][b] + counts[2][b] + counts[3][b];
            if (entropyBits(&total, end - start) < 7.9) break :search_off;
            q = start;
            while (q + 3 <= end) : (q += 4) self.insert(q, self.hash(q, end, key));
            for (0..256) |b| self.lit_freq[b] += total[b];
            q = start;
            while (q + 8 <= end) : (q += 8) {
                inline for (0..4) |k| {
                    self.icf[n + k] = @as(u32, self.window[q + 2 * k]) | (ICF_LITERAL + @as(u32, self.window[q + 2 * k + 1])) << 10;
                }
                n += 4;
            }
            while (q + 2 <= end) : (q += 2) {
                self.icf[n] = @as(u32, self.window[q]) | (ICF_LITERAL + @as(u32, self.window[q + 1])) << 10;
                n += 1;
            }
            if (q < end) {
                self.icf[n] = @as(u32, self.window[q]) | ICF_NONE << 10;
                n += 1;
            }
            self.icf_count = n;
            return;
        }
        if (dense) {
            const lazy_budget: usize = if (dense) 50 else if (block) 16 else 8;
            var min_len: usize = minLenFor(dense, &self.lit_freq);
            var next_check = p + 4096;
            var h: usize = if (p + 4 <= end) self.hash(p, end, key) else 0;
            while (p < end) {
                if (p + 4 > end) {
                    n = self.pushLiteral(n, &held, self.window[p]);
                    p += 1;
                    continue;
                }
                if (p >= next_check) {
                    min_len = minLenFor(dense, &self.lit_freq);
                    next_check = p + 4096;
                }
                var cur = self.searchInsert(p, end, budget, nice, &h, min_len - 1, key);
                if (cur.len < min_len) {
                    n = self.pushLiteral(n, &held, self.window[p]);
                    p += 1;
                    continue;
                }
                p += 1;
                while (true) {
                    if (cur.len >= (if (dense) nice else if (block) 32 else 16) or p + 4 > end) {
                        n = self.pushMatch(n, &held, cur);
                        self.insertRun(p, end, cur.len - 1, cur.dist, &h, key);
                        p += cur.len - 1;
                        break;
                    }
                    const next = self.searchInsert(p, end, lazy_budget, nice, &h, if (dense) cur.len - 1 else cur.len, key);
                    p += 1;
                    if (if (dense) next.len >= cur.len and 4 * (next.len - cur.len) + @as(usize, std.math.log2_int(usize, cur.dist)) > 2 + @as(usize, std.math.log2_int(usize, @max(next.dist, 1))) else next.len > cur.len) {
                        n = self.pushLiteral(n, &held, self.window[p - 2]);
                        cur = next;
                        continue;
                    }
                    n = self.pushMatch(n, &held, cur);
                    self.insertRun(p, end, cur.len - 2, cur.dist, &h, key);
                    p += cur.len - 2;
                    break;
                }
            }
        } else {
            var pending: Match = .{};
            var pending_hash: usize = 0;
            var pending_pos: usize = 0;
            var literal_until: usize = 0;
            const lazy_below: usize = if (block) 32 else 16;
            var ahead_pos: usize = std.math.maxInt(usize);
            var ahead_hash: usize = 0;
            var min_len: usize = if (key == 4) minMatchFor(&self.lit_freq) else 3;
            var next_check = p + 4096;
            while (p < end) {
                if (key == 4 and p >= next_check) {
                    min_len = minMatchFor(&self.lit_freq);
                    next_check = p + 4096;
                }
                var m: Match = undefined;
                var m_hash: usize = undefined;
                if (pending.len >= 3 and pending_pos == p) {
                    m = pending;
                    m_hash = pending_hash;
                } else if (p < literal_until) {
                    if (p + 3 <= end) m_hash = self.hash(p, end, key) else m_hash = 0;
                    m = .{};
                } else if (p + 3 <= end) {
                    m_hash = if (ahead_pos == p) ahead_hash else self.hash(p, end, key);
                    if (p + 4 <= end) {
                        ahead_pos = p + 1;
                        ahead_hash = self.hash(p + 1, end, key);
                        @prefetch(&self.head[ahead_hash], .{});
                    }
                    m = self.find(p, end, budget, nice, m_hash);
                } else {
                    m = .{};
                    m_hash = 0;
                }
                if (pending_pos == p) pending = .{};
                if (key == 4 and m.len < min_len) m.len = 2;
                if (p + 3 <= end) self.insert(p, m_hash);
                if (m.len >= 3 and m.len < lazy_below and p + 3 < end) {
                    pending_hash = self.hash(p + 1, end, key);
                    const next = self.findLonger(p + 1, end, if (dense) 50 else if (block) 16 else @min(budget, 8), nice, pending_hash, if (dense) m.len - 1 else m.len);
                    const better = if (dense)
                        next.len >= m.len and 4 * (next.len - m.len) + @as(usize, std.math.log2_int(usize, m.dist)) > 2 + @as(usize, std.math.log2_int(usize, @max(next.dist, 1)))
                    else
                        next.len > m.len;
                    if (better) {
                        pending = next;
                        pending_pos = p + 1;
                        m.len = 2;
                    } else if (!dense and preset == .dense and p + 4 < end) {
                        const hash2 = self.hash(p + 2, end, key);
                        const next2 = self.findLonger(p + 2, end, 16, nice, hash2, m.len + 1);
                        if (next2.len > m.len + 1) {
                            pending = next2;
                            pending_hash = hash2;
                            pending_pos = p + 2;
                            literal_until = p + 2;
                            m.len = 2;
                        }
                    }
                }
                if (m.len >= 3) {
                    if (held) |byte| {
                        self.icf[n] = @as(u32, byte) | ICF_NONE << 10;
                        n += 1;
                        held = null;
                    }
                    const dc = distCode(m.dist);
                    self.icf[n] = @as(u32, @intCast(254 + m.len)) | @as(u32, @intCast(dc)) << 10 | @as(u32, @intCast(m.dist - DIST_BASE[dc])) << 19;
                    n += 1;
                    self.lit_freq[257 + @as(usize, LEN_CODE[m.len - 3])] += 1;
                    self.dist_freq[dc] += 1;
                    const stop = p + m.len;
                    p += 1;
                    if (m.dist + 6 < m.len) {
                        const first_end = p + 3;
                        while (p < first_end) : (p += 1) self.insert(p, self.hash(p, end, key));
                        p = stop - (m.dist + 3);
                    }
                    while (p < stop) : (p += 1) {
                        if (p + 3 <= end) self.insert(p, self.hash(p, end, key));
                    }
                } else {
                    const byte = self.window[p];
                    self.lit_freq[byte] += 1;
                    if (held) |first| {
                        self.icf[n] = @as(u32, first) | (ICF_LITERAL + @as(u32, byte)) << 10;
                        n += 1;
                        held = null;
                    } else held = byte;
                    p += 1;
                }
            }
        }
        if (held) |byte| {
            self.icf[n] = @as(u32, byte) | ICF_NONE << 10;
            n += 1;
        }
        std.debug.assert(n <= ICF_CAP);
        self.icf_count = n;
    }

    inline fn pushLiteral(self: *Encoder, n: usize, held: *?u8, byte: u8) usize {
        self.lit_freq[byte] += 1;
        if (held.*) |first| {
            self.icf[n] = @as(u32, first) | (ICF_LITERAL + @as(u32, byte)) << 10;
            held.* = null;
            return n + 1;
        }
        held.* = byte;
        return n;
    }

    inline fn pushMatch(self: *Encoder, n_in: usize, held: *?u8, m: Match) usize {
        var n = n_in;
        if (held.*) |byte| {
            self.icf[n] = @as(u32, byte) | ICF_NONE << 10;
            n += 1;
            held.* = null;
        }
        const dc = distCode(m.dist);
        self.icf[n] = @as(u32, @intCast(254 + m.len)) | @as(u32, @intCast(dc)) << 10 | @as(u32, @intCast(m.dist - DIST_BASE[dc])) << 19;
        self.lit_freq[257 + @as(usize, LEN_CODE[m.len - 3])] += 1;
        self.dist_freq[dc] += 1;
        return n + 1;
    }

    inline fn insertRun(self: *Encoder, p_in: usize, end: usize, count: usize, dist: usize, h: *usize, comptime key: u4) void {
        var p = p_in;
        const stop = p + count;
        if (dist + 6 < count + 1) {
            const first_end = @min(p + 3, stop);
            while (p < first_end and p + 4 <= end) : (p += 1) self.insert(p, self.hash(p, end, key));
            p = @max(p, stop -| (dist + 3));
        }
        while (p < stop and p + 4 <= end) : (p += 1) self.insert(p, self.hash(p, end, key));
        if (stop + 4 <= end) h.* = self.hash(stop, end, 4);
    }

    inline fn searchInsert(self: *Encoder, p: usize, end: usize, budget: usize, nice: usize, h: *usize, beat: usize, comptime key: u4) Match {
        const slot = h.*;
        var entry: usize = self.head[slot];
        self.previous[p & (WINDOW - 1)] = @intCast(entry);
        self.head[slot] = @intCast(p + 1);
        if (p + 5 <= end) {
            h.* = self.hash(p + 1, end, key);
            @prefetch(&self.head[h.*], .{});
        }
        var best: Match = .{ .len = beat };
        const limit = @min(258, end - p);
        if (beat >= limit) return best;
        const lower = p -| WINDOW;
        var attempts = budget;
        const seq4 = std.mem.readInt(u32, self.window[p..][0..4], .little);
        const first_mask: u32 = if (best.len < 3) 0xff_ffff else 0xffff_ffff;
        const first_len: usize = if (best.len < 3) 3 else 4;
        if (best.len < 4) {
            while (true) {
                if (entry == 0 or attempts == 0) return best;
                const q = entry - 1;
                if (q < lower or q >= p) return best;
                attempts -= 1;
                const next: usize = self.previous[q & (WINDOW - 1)];
                if ((std.mem.readInt(u32, self.window[q..][0..4], .little) ^ seq4) & first_mask == 0) {
                    best = .{ .len = first_len + matchLength(self.window[p + first_len ..][0 .. limit - first_len], self.window[q + first_len ..][0 .. limit - first_len]), .dist = p - q };
                    if (best.len >= nice or best.len == limit) return best;
                    if (next >= entry) return best;
                    entry = next;
                    break;
                }
                if (next >= entry) return best;
                entry = next;
            }
        }
        while (entry != 0 and attempts != 0) : (attempts -= 1) {
            const q = entry - 1;
            if (q < lower or q >= p) break;
            const at = best.len - 3;
            if (std.mem.readInt(u32, self.window[q + at ..][0..4], .little) == std.mem.readInt(u32, self.window[p + at ..][0..4], .little) and
                std.mem.readInt(u32, self.window[q..][0..4], .little) == seq4)
            {
                const len = 4 + matchLength(self.window[p + 4 ..][0 .. limit - 4], self.window[q + 4 ..][0 .. limit - 4]);
                if (len > best.len) {
                    best = .{ .len = len, .dist = p - q };
                    if (len >= nice or len == limit) break;
                }
            }
            const next: usize = self.previous[q & (WINDOW - 1)];
            if (next >= entry) break;
            entry = next;
        }
        return best;
    }

    fn cost(lit_freq: *const [286]u32, dist_freq: *const [30]u32, lit: *const EncodeTree, dist: *const EncodeTree) u64 {
        var n: u64 = 0;
        for (lit_freq, 0..) |f, i| n += @as(u64, f) * (lit.lens[i] + @as(u8, if (i >= 257) LEN_EXTRA[i - 257] else 0));
        for (dist_freq, 0..) |f, i| n += @as(u64, f) * (dist.lens[i] + @as(u8, DIST_EXTRA[i]));
        return n;
    }

    fn costs(lit_freq: *const [286]u32, dist_freq: *const [30]u32, lit: *const EncodeTree, dist: *const EncodeTree) [2]u64 {
        var dynamic: u64 = 0;
        var fixed: u64 = 0;
        var extra: u64 = 0;
        for (lit_freq[0..257], lit.lens[0..257], FIXED_LIT.lens[0..257]) |f, d, x| {
            dynamic += @as(u64, f) * d;
            fixed += @as(u64, f) * x;
        }
        for (lit_freq[257..], lit.lens[257..286], FIXED_LIT.lens[257..286], LEN_EXTRA) |f, d, x, e| {
            dynamic += @as(u64, f) * d;
            fixed += @as(u64, f) * x;
            extra += @as(u64, f) * e;
        }
        for (dist_freq, dist.lens[0..30], FIXED_DIST.lens[0..30], DIST_EXTRA[0..30]) |f, d, x, e| {
            dynamic += @as(u64, f) * d;
            fixed += @as(u64, f) * x;
            extra += @as(u64, f) * e;
        }
        return .{ dynamic + extra, fixed + extra };
    }

    const Plan = struct {
        lit: EncodeTree = .{},
        dist: EncodeTree = .{},
        code: EncodeTree = .{},
        run: CodeRuns = .{},
        nl: usize = 286,
        nd: usize = 30,
        nc: usize = 19,
        dynamic: u64 = std.math.maxInt(u64),
        fixed: u64 = 0,

        fn init(plan: *Plan, lit_freq: *const [286]u32, dist_freq_in: *const [30]u32) void {
            plan.nl = 286;
            plan.nd = 30;
            plan.nc = 19;
            plan.dynamic = std.math.maxInt(u64);
            plan.run.count = 0;
            plan.run.freq = @splat(0);
            var dist_freq = dist_freq_in.*;
            var sum: u32 = 0;
            for (dist_freq) |f| sum += f;
            if (sum == 0) dist_freq[0] = 1;
            if (plan.lit.build(lit_freq, 15) and plan.dist.build(&dist_freq, 15)) {
                while (plan.nl > 257 and plan.lit.lens[plan.nl - 1] == 0) plan.nl -= 1;
                while (plan.nd > 1 and plan.dist.lens[plan.nd - 1] == 0) plan.nd -= 1;
                var lengths: [316]u4 = undefined;
                @memcpy(lengths[0..plan.nl], plan.lit.lens[0..plan.nl]);
                @memcpy(lengths[plan.nl..][0..plan.nd], plan.dist.lens[0..plan.nd]);
                plan.run.encode(lengths[0 .. plan.nl + plan.nd]);
                if (plan.code.build(&plan.run.freq, 7)) {
                    while (plan.nc > 4 and plan.code.lens[CLEN_ORDER[plan.nc - 1]] == 0) plan.nc -= 1;
                    const both = costs(lit_freq, dist_freq_in, &plan.lit, &plan.dist);
                    plan.dynamic = 3 + 5 + 5 + 4 + 3 * plan.nc + both[0];
                    for (plan.run.symbols[0..plan.run.count], plan.run.widths[0..plan.run.count]) |sym, w| plan.dynamic += plan.code.lens[sym] + @as(u8, w);
                    plan.fixed = 3 + both[1];
                    return;
                }
            }
            plan.fixed = 3 + cost(lit_freq, dist_freq_in, &FIXED_LIT, &FIXED_DIST);
        }

        fn bits(plan: *const Plan) u64 {
            return @min(plan.dynamic, plan.fixed);
        }
    };

    fn emit(self: *const Encoder, bits: *BitWriter, raw: []const u8, last: bool) EncodeError!bool {
        var plan: Plan = undefined;
        plan.init(&self.lit_freq, &self.dist_freq);
        return self.emitPlanned(bits, &plan, raw, self.icf[0..self.icf_count], last);
    }

    fn emitPair(self: *const Encoder, bits: *BitWriter, end: usize, last: bool, first_lit: *const [286]u32, first_dist: *const [30]u32, first_tokens: usize) EncodeError!bool {
        var second_lit: [286]u32 = undefined;
        for (&second_lit, self.lit_freq, first_lit) |*d, all, first| d.* = all - first;
        second_lit[256] = 1;
        var second_dist: [30]u32 = undefined;
        for (&second_dist, self.dist_freq, first_dist) |*d, all, first| d.* = all - first;
        const estimate = struct {
            fn of(lit_freq: *const [286]u32, dist_freq: *const [30]u32, len: usize) f64 {
                var total: f64 = 0;
                for (lit_freq) |f| total += @floatFromInt(f);
                var dist_total: f64 = 0;
                for (dist_freq) |f| dist_total += @floatFromInt(f);
                var b: f64 = 17 * 8;
                const lt = log2Table(@intFromFloat(total));
                const dt = log2Table(@intFromFloat(dist_total));
                for (lit_freq, 0..) |f, i| {
                    if (f == 0) continue;
                    const x: f64 = @floatFromInt(f);
                    b += x * (lt - log2Table(f) + @as(f64, if (i >= 257) @floatFromInt(LEN_EXTRA[i - 257]) else 0)) + 4;
                }
                for (dist_freq, 0..) |f, i| {
                    if (f == 0) continue;
                    const x: f64 = @floatFromInt(f);
                    b += x * (dt - log2Table(f) + @as(f64, @floatFromInt(DIST_EXTRA[i]))) + 4;
                }
                return @min(b, 40 + 8 * @as(f64, @floatFromInt(len)));
            }
        }.of;
        if (estimate(&self.lit_freq, &self.dist_freq, end) <= estimate(first_lit, first_dist, WINDOW) + estimate(&second_lit, &second_dist, end - WINDOW)) {
            var merged: Plan = undefined;
            merged.init(&self.lit_freq, &self.dist_freq);
            return self.emitPlanned(bits, &merged, self.window[0..end], self.icf[0..self.icf_count], last);
        }
        var first: Plan = undefined;
        first.init(first_lit, first_dist);
        var second: Plan = undefined;
        second.init(&second_lit, &second_dist);
        _ = try self.emitPlanned(bits, &first, self.window[0..WINDOW], self.icf[0..first_tokens], false);
        return self.emitPlanned(bits, &second, self.window[WINDOW..end], self.icf[first_tokens..self.icf_count], last);
    }

    fn emitPlanned(self: *const Encoder, bits: *BitWriter, plan: *const Plan, raw: []const u8, tokens: []const u32, last: bool) EncodeError!bool {
        _ = self;
        const stored = 3 + ((8 - ((@as(usize, bits.count) + 3) & 7)) & 7) + 32 + raw.len * 8;
        if (stored < plan.fixed and stored <= plan.dynamic) {
            var rest = raw;
            while (true) {
                const chunk = rest[0..@min(rest.len, 65535)];
                try bits.put(@intFromBool(last and chunk.len == rest.len), 3);
                try bits.alignByte();
                var header: [4]u8 = undefined;
                const len: u16 = @intCast(chunk.len);
                std.mem.writeInt(u16, header[0..2], len, .little);
                std.mem.writeInt(u16, header[2..4], ~len, .little);
                try bits.writer.writeAll(&header);
                try bits.writer.writeAll(chunk);
                rest = rest[chunk.len..];
                if (rest.len == 0) break;
            }
            return true;
        }
        if (plan.dynamic < plan.fixed) {
            try bits.put(4 | @as(u32, @intFromBool(last)), 3);
            try bits.put(@intCast(plan.nl - 257), 5);
            try bits.put(@intCast(plan.nd - 1), 5);
            try bits.put(@intCast(plan.nc - 4), 4);
            for (CLEN_ORDER[0..plan.nc]) |sym| try bits.put(plan.code.lens[sym], 3);
            for (plan.run.symbols[0..plan.run.count], plan.run.widths[0..plan.run.count], plan.run.extras[0..plan.run.count]) |sym, w, e| {
                try bits.symbol(&plan.code, sym);
                try bits.put(e, w);
            }
            try emitIcf(tokens, bits, &plan.lit, &plan.dist);
        } else {
            try bits.put(2 | @as(u32, @intFromBool(last)), 3);
            try emitIcf(tokens, bits, &FIXED_LIT, &FIXED_DIST);
        }
        try bits.drain();
        return false;
    }

    fn emitIcf(tokens: []const u32, bits: *BitWriter, lit: *const EncodeTree, dist: *const EncodeTree) EncodeError!void {
        var tables: IcfTables = undefined;
        if (tokens.len <= ICF_DIRECT) return writeIcf(true, tokens, bits, lit, dist, &tables);
        for (tables.first[0..256], 0..) |*e, s| e.* = lit.codes[s] | (@as(u64, lit.lens[s]) << 32);
        tables.first[256] = 0;
        for (tables.first[257..], 3..) |*e, len| {
            const l = LEN_CODE[len - 3];
            const code_len: u6 = lit.lens[257 + @as(usize, l)];
            const extra = @as(u64, len) - LEN_BASE[l];
            e.* = (lit.codes[257 + @as(usize, l)] | (extra << code_len)) | (@as(u64, code_len + LEN_EXTRA[l]) << 32);
        }
        for (tables.second[0..30], 0..) |*e, c| e.* = dist.codes[c] | (@as(u64, dist.lens[c]) << 32) | (@as(u64, DIST_EXTRA[c]) << 40);
        tables.second[ICF_NONE] = 0;
        @memcpy(tables.second[ICF_LITERAL..], tables.first[0..256]);
        return writeIcf(false, tokens, bits, lit, dist, &tables);
    }

    const IcfTables = struct { first: [513]u64, second: [ICF_LITERAL + 256]u64 };

    fn writeIcf(comptime direct: bool, tokens: []const u32, bits: *BitWriter, lit: *const EncodeTree, dist: *const EncodeTree, tables: *const IcfTables) EncodeError!void {
        const first = &tables.first;
        const second = &tables.second;
        try bits.drain();
        const w = bits.writer;
        var i: usize = 0;
        while (true) {
            const buf = w.buffer;
            var pos = w.end;
            var value = bits.value;
            var count: u32 = bits.count;
            std.debug.assert(count <= 7);
            while (i + 2 <= tokens.len and buf.len - pos >= 16) : (i += 2) {
                const c0 = if (direct) icfDirect(tokens[i], lit, dist) else icfCode(tokens[i], first, second);
                const c1 = if (direct) icfDirect(tokens[i + 1], lit, dist) else icfCode(tokens[i + 1], first, second);
                if (c0.len + c1.len <= 56) {
                    value |= (c0.bits | (c1.bits << @intCast(c0.len))) << @intCast(count);
                    count += c0.len + c1.len;
                } else {
                    value |= c0.bits << @intCast(count);
                    count += c0.len;
                    std.mem.writeInt(u64, buf[pos..][0..8], value, .little);
                    pos += count >> 3;
                    value >>= @intCast(count & 56);
                    count &= 7;
                    value |= c1.bits << @intCast(count);
                    count += c1.len;
                }
                std.mem.writeInt(u64, buf[pos..][0..8], value, .little);
                pos += count >> 3;
                value >>= @intCast(count & 56);
                count &= 7;
            }
            while (i < tokens.len and buf.len - pos >= 8) : (i += 1) {
                const code = if (direct) icfDirect(tokens[i], lit, dist) else icfCode(tokens[i], first, second);
                value |= code.bits << @intCast(count);
                count += code.len;
                std.mem.writeInt(u64, buf[pos..][0..8], value, .little);
                pos += count >> 3;
                value >>= @intCast(count & 56);
                count &= 7;
            }
            w.end = pos;
            bits.value = value;
            bits.count = count;
            if (i == tokens.len) break;
            const code = if (direct) icfDirect(tokens[i], lit, dist) else icfCode(tokens[i], first, second);
            i += 1;
            try bits.put(@as(u16, @truncate(code.bits)), @intCast(@min(code.len, 16)));
            if (code.len > 16) try bits.put(@as(u16, @truncate(code.bits >> 16)), @intCast(@min(code.len - 16, 16)));
            if (code.len > 32) try bits.put(@as(u16, @truncate(code.bits >> 32)), @intCast(code.len - 32));
            try bits.drain();
        }
        try bits.symbol(lit, 256);
    }

    const IcfCode = struct { bits: u64, len: u32 };

    inline fn icfDirect(t: u32, lit: *const EncodeTree, dist: *const EncodeTree) IcfCode {
        const i = t & 0x3ff;
        var a_bits: u64 = 0;
        var a_len: u6 = 0;
        if (i < 256) {
            a_bits = lit.codes[i];
            a_len = lit.lens[i];
        } else if (i > 256) {
            const len = i - 254;
            const l = LEN_CODE[len - 3];
            const code_len: u6 = lit.lens[257 + @as(usize, l)];
            a_bits = lit.codes[257 + @as(usize, l)] | (@as(u64, len - LEN_BASE[l]) << code_len);
            a_len = code_len + LEN_EXTRA[l];
        }
        const j = (t >> 10) & 0x1ff;
        var b_bits: u64 = 0;
        var b_len: u6 = 0;
        var b_extra: u32 = 0;
        if (j < ICF_NONE) {
            b_bits = dist.codes[j];
            b_len = dist.lens[j];
            b_extra = DIST_EXTRA[j];
        } else if (j > ICF_NONE) {
            b_bits = lit.codes[j - ICF_LITERAL];
            b_len = lit.lens[j - ICF_LITERAL];
        }
        b_bits |= @as(u64, t >> 19) << b_len;
        return .{ .bits = a_bits | (b_bits << a_len), .len = @as(u32, a_len) + b_len + b_extra };
    }

    inline fn icfCode(t: u32, first: *const [513]u64, second: *const [ICF_LITERAL + 256]u64) IcfCode {
        const a = first[t & 0x3ff];
        const b = second[(t >> 10) & 0x1ff];
        const a_len: u6 = @intCast(a >> 32);
        const b_len: u6 = @intCast((b >> 32) & 0xff);
        const b_bits = (b & 0xffffffff) | (@as(u64, t >> 19) << b_len);
        return .{ .bits = (a & 0xffffffff) | (b_bits << a_len), .len = @as(u32, a_len) + b_len + @as(u32, @intCast(b >> 40)) };
    }
};

comptime {
    std.debug.assert(@sizeOf(Encoder) == 428584);
}

const TestCheck = struct {
    pub fn update(_: *TestCheck, _: []const u8) void {}
};

test "[edge] - [deflate encoder]: over-depth encoding trees are shortened to complete limited codes" {
    var fib: [25]u32 = @splat(1);
    for (2..fib.len) |i| fib[i] = fib[i - 1] + fib[i - 2];
    for ([_]struct { symbols: usize, limit: u4 }{ .{ .symbols = 25, .limit = 15 }, .{ .symbols = 19, .limit = 7 } }) |case| {
        var tree: EncodeTree = .{};
        const freq = fib[0..case.symbols];
        try std.testing.expect(tree.build(freq, case.limit));
        var kraft: u32 = 0;
        for (freq, 0..) |f, i| {
            const len = tree.lens[i];
            try std.testing.expect(len >= 1 and len <= case.limit);
            kraft += @as(u32, 1) << @as(u5, case.limit - len);
            for (freq, 0..) |g, k| {
                if (f > g) try std.testing.expect(len <= tree.lens[k]);
            }
        }
        try std.testing.expectEqual(@as(u32, 1) << @as(u5, case.limit), kraft);
        for (tree.lens[case.symbols..]) |len| try std.testing.expectEqual(@as(u4, 0), len);
    }
    var tree: EncodeTree = .{};
    var freq: [25]u32 = @splat(0);
    freq[9] = 1;
    try std.testing.expect(tree.build(&freq, 15));
    try std.testing.expectEqual(@as(u4, 1), tree.lens[9]);
    try std.testing.expectEqual(@as(u16, 0), tree.codes[9]);
}

test "[property] - [deflate encoder]: BGZF block output does not depend on stale table entries" {
    var input: [65280]u8 = undefined;
    var state: u32 = 0x85ebca6b;
    for (&input) |*byte| {
        state = state *% 1664525 +% 1013904223;
        byte.* = "AC"[state >> 31];
    }
    const clean = try std.testing.allocator.create(Encoder);
    defer std.testing.allocator.destroy(clean);
    const stale = try std.testing.allocator.create(Encoder);
    defer std.testing.allocator.destroy(stale);
    var expected: [65536 + 64]u8 = undefined;
    var actual: [65536 + 64]u8 = undefined;
    const NoCheck = struct {
        fn update(_: *@This(), _: []const u8) void {}
    };
    for ([_]Preset{ .fast, .even, .dense }) |preset| {
        @memset(&clean.head, 0);
        @memset(&clean.previous, 0);
        for (&stale.head, 0..) |*slot, i| slot.* = @truncate(i *% 2654435761 +% 7);
        for (&stale.previous, 0..) |*slot, i| slot.* = @truncate(i *% 40503 +% 29);
        for ([_]usize{ input.len, 20000, 4096, 4097, 300, 3, 0 }) |len| {
            var want_writer = std.Io.Writer.fixed(&expected);
            var want_check: NoCheck = .{};
            try clean.encodeBlock(NoCheck, input[0..len], &want_writer, &want_check, preset);
            var got_writer = std.Io.Writer.fixed(&actual);
            var got_check: NoCheck = .{};
            try stale.encodeBlock(NoCheck, input[0..len], &got_writer, &got_check, preset);
            try std.testing.expectEqualSlices(u8, want_writer.buffered(), got_writer.buffered());
        }
    }
}

test "[edge] - [deflate encoder]: position rebasing preserves sentinels and every vector tail" {
    const values = [_]u16{ 0, 1, 32767, 32768, 32769, 65534, 65535 };
    var positions: [65]u16 = undefined;
    for (0..positions.len + 1) |n| {
        for (&positions, 0..) |*p, i| p.* = values[i % values.len];
        rebase(positions[0..n]);
        for (positions, 0..) |p, i| {
            const original = values[i % values.len];
            const expected = if (i >= n) original else if (original <= 32768) 0 else original - 32768;
            try std.testing.expectEqual(expected, p);
        }
    }
}

test "[property] - [deflate encoder]: output does not depend on stale chain entries" {
    var input: [3 * WINDOW + 1234]u8 = undefined;
    var state: u32 = 0x9e3779b9;
    for (&input, 0..) |*byte, i| {
        state = state *% 1664525 +% 1013904223;
        byte.* = if (i % 97 < 60) "ACGTNACGGT"[(state >> 24) % 10] else @truncate(state >> 16);
    }
    const clean = try std.testing.allocator.create(Encoder);
    defer std.testing.allocator.destroy(clean);
    const stale = try std.testing.allocator.create(Encoder);
    defer std.testing.allocator.destroy(stale);
    var expected: [4 * WINDOW]u8 = undefined;
    var actual: [4 * WINDOW]u8 = undefined;
    const NoCheck = struct {
        fn update(_: *@This(), _: []const u8) void {}
    };
    for ([_]Preset{ .fast, .even, .dense }) |preset| {
        @memset(&clean.head, 0);
        @memset(&clean.previous, 0);
        for (&stale.head, 0..) |*slot, i| slot.* = @truncate(i *% 2654435761 +% 99);
        for (&stale.previous, 0..) |*slot, i| slot.* = @truncate(i *% 40503 +% 17);
        for ([_]usize{ input.len, WINDOW / 3, 4096, 300, 3, 0 }) |len| {
            var want_writer = std.Io.Writer.fixed(&expected);
            var want_check: NoCheck = .{};
            try clean.encodeSlice(NoCheck, input[0..len], &want_writer, &want_check, preset, false);
            var got_writer = std.Io.Writer.fixed(&actual);
            var got_check: NoCheck = .{};
            try stale.encodeSlice(NoCheck, input[0..len], &got_writer, &got_check, preset, false);
            try std.testing.expectEqualSlices(u8, want_writer.buffered(), got_writer.buffered());
        }
    }
}

test "[property] - [deflate encoder]: bit output matches scalar packing at writer limits" {
    for (0..8) |tail| {
        const count = 129 + tail;
        var expected: [256]u8 = @splat(0);
        var bit: usize = 0;
        for (0..count) |i| {
            const width: u5 = @intCast(i % 17);
            const value = (@as(u32, 0xb17acced) *% @as(u32, @intCast(i + 1))) & ((@as(u32, 1) << width) - 1);
            for (0..width) |j| {
                expected[bit / 8] |= @as(u8, @intCast((value >> @intCast(j)) & 1)) << @intCast(bit % 8);
                bit += 1;
            }
        }
        const bytes = (bit + 7) / 8;
        for (0..10) |extra| {
            const capacity = bytes - 1 + extra;
            var storage: [288]u8 = @splat(0xa5);
            var writer = std.Io.Writer.fixed(storage[8..][0..capacity]);
            var bits: BitWriter = .{ .writer = &writer };
            var failed = false;
            for (0..count) |i| {
                const width: u5 = @intCast(i % 17);
                const value = (@as(u32, 0xb17acced) *% @as(u32, @intCast(i + 1))) & ((@as(u32, 1) << width) - 1);
                bits.put(value, width) catch {
                    failed = true;
                    break;
                };
            }
            if (!failed) bits.alignByte() catch {
                failed = true;
            };
            try std.testing.expectEqual(capacity < bytes, failed);
            try std.testing.expectEqualSlices(u8, expected[0..writer.end], writer.buffered());
            if (!failed) try std.testing.expectEqual(bytes, writer.end);
            try std.testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0xa5))), storage[0..8]);
            for (storage[8 + capacity ..]) |value| try std.testing.expectEqual(@as(u8, 0xa5), value);
        }
    }
}

test "[property] - [deflate encoder]: tree key sorting matches the comparison sort" {
    var random = std.Random.DefaultPrng.init(2809);
    var keys: [288]u64 = undefined;
    var expected: [288]u64 = undefined;
    for (0..400) |round| {
        const n = 1 + random.random().uintLessThan(usize, 288);
        const top: u64 = switch (round % 4) {
            0 => 4,
            1 => 300,
            2 => (1 << 18) - 1,
            else => 1 << 20,
        };
        for (keys[0..n], 0..) |*k, symbol| k.* = random.random().uintAtMost(u64, top) << 9 | symbol;
        random.random().shuffle(u64, keys[0..n]);
        std.sort.pdq(u64, keys[0..n], {}, struct {
            fn bySymbol(_: void, x: u64, y: u64) bool {
                return x & 511 < y & 511;
            }
        }.bySymbol);
        @memcpy(expected[0..n], keys[0..n]);
        std.sort.pdq(u64, expected[0..n], {}, std.sort.asc(u64));
        EncodeTree.sortKeys(keys[0..n]);
        try std.testing.expectEqualSlices(u64, expected[0..n], keys[0..n]);
    }
}
