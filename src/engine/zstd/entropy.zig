//! zstd entropy decoding (RFC 8878, sections 4.1 and 4.2), following libzstd 1.5.7 (BSD; notice in `NOTICE`): the
//! backward bit reader, FSE table descriptions and tables, and Huffman literal tables and streams. A stream is valid
//! only when it ends with every bit read, which `BackwardBits.ended` checks; bits read past the start are zero, so a
//! damaged stream yields bounded garbage and then fails that check. A two-symbol cell met at the last symbol counts
//! only its first code, whose length is the size of the run of cells that start with that symbol. Every table is
//! built in caller storage and every count, log, and weight read from input is checked against the format's limits
//! first (`error.Corrupt`). `verify1` and `verify4` accept exactly the literal streams `decode1` and `decode4`
//! accept, without storing a symbol. Four streams decode side by side, each in one word: its unread bits, then a one
//! that marks how many were used. A damaged stream may run into the bytes before its own, which lie in the same
//! section, and then fails the same check.

const std = @import("std");
const copy = @import("../../kernel/copy.zig");
const zstd = std.compress.zstd;

pub const Error = error{Corrupt};

pub const BackwardBits = struct {
    bytes: []const u8,
    ptr: usize,
    container: u64,
    consumed: u32,

    pub const Status = enum { unfinished, end_of_buffer, completed, overflow };

    pub fn init(bytes: []const u8) Error!BackwardBits {
        if (bytes.len == 0) return error.Corrupt;
        const last = bytes[bytes.len - 1];
        if (last == 0) return error.Corrupt;
        const marker: u32 = 1 + @as(u32, @clz(last));
        if (bytes.len >= 8) {
            const ptr = bytes.len - 8;
            return .{ .bytes = bytes, .ptr = ptr, .container = std.mem.readInt(u64, bytes[ptr..][0..8], .little), .consumed = marker };
        }
        var container: u64 = 0;
        for (bytes, 0..) |b, i| container |= @as(u64, b) << @intCast(8 * i);
        return .{ .bytes = bytes, .ptr = 0, .container = container, .consumed = marker + @as(u32, @intCast(8 - bytes.len)) * 8 };
    }

    pub inline fn look(self: *const BackwardBits, n: u6) u64 {
        return ((self.container << @as(u6, @truncate(self.consumed))) >> 1) >> (63 - n);
    }

    pub inline fn skip(self: *BackwardBits, n: u32) void {
        self.consumed += n;
    }

    pub inline fn readFast(self: *BackwardBits, n: u32) u64 {
        const v = (self.container << @as(u6, @truncate(self.consumed))) >> @as(u6, @truncate(64 - n));
        self.consumed += n;
        return v;
    }

    pub inline fn read(self: *BackwardBits, n: u6) u64 {
        const v = self.look(n);
        self.consumed += n;
        return v;
    }

    pub inline fn reload(self: *BackwardBits) Status {
        if (self.consumed > 64) return .overflow;
        if (self.ptr >= 8) {
            self.ptr -= self.consumed >> 3;
            self.consumed &= 7;
            self.container = std.mem.readInt(u64, self.bytes[self.ptr..][0..8], .little);
            return .unfinished;
        }
        return self.reloadNearStart();
    }

    fn reloadNearStart(self: *BackwardBits) Status {
        if (self.ptr == 0) return if (self.consumed < 64) .end_of_buffer else .completed;
        var n: usize = self.consumed >> 3;
        var status: Status = .unfinished;
        if (n > self.ptr) {
            n = self.ptr;
            status = .end_of_buffer;
        }
        self.ptr -= n;
        self.consumed -= @intCast(n * 8);
        self.container = std.mem.readInt(u64, self.bytes[self.ptr..][0..8], .little);
        return status;
    }

    pub fn ended(self: *const BackwardBits) bool {
        return self.ptr == 0 and self.consumed == 64;
    }
};

pub const FSE_MIN_LOG = 5;

pub fn readNCount(norm: []i16, max_symbol: *u32, table_log: *u32, max_log: u5, src: []const u8) Error!usize {
    copy.zero(std.mem.sliceAsBytes(norm));
    if (src.len < 8) {
        var padded: [8]u8 = @splat(0);
        @memcpy(padded[0..src.len], src);
        const n = try readNCountBody(norm, max_symbol, table_log, max_log, &padded);
        if (n > src.len) return error.Corrupt;
        return n;
    }
    return readNCountBody(norm, max_symbol, table_log, max_log, src);
}

fn readNCountBody(norm: []i16, max_symbol: *u32, table_log: *u32, max_log: u5, src: []const u8) Error!usize {
    const end = src.len;
    const max_sv1 = max_symbol.* + 1;
    var ip: usize = 0;
    var bits: u32 = std.mem.readInt(u32, src[0..4], .little);
    var nb_bits: u5 = @intCast((bits & 0xF) + FSE_MIN_LOG);
    if (nb_bits > max_log) return error.Corrupt;
    bits >>= 4;
    var bit_count: u32 = 4;
    table_log.* = nb_bits;
    var remaining: i32 = (@as(i32, 1) << nb_bits) + 1;
    var threshold: i32 = @as(i32, 1) << nb_bits;
    nb_bits += 1;
    var charnum: u32 = 0;
    var previous0 = false;
    while (true) {
        if (previous0) {
            var repeats: u32 = @ctz(~bits | 0x8000_0000) >> 1;
            while (repeats >= 12) {
                charnum += 3 * 12;
                if (ip + 7 <= end) {
                    ip += 3;
                } else {
                    bit_count +%= @intCast(8 * (ip + 7 - end));
                    bit_count &= 31;
                    ip = end - 4;
                }
                bits = std.mem.readInt(u32, src[ip..][0..4], .little) >> @intCast(bit_count);
                repeats = @ctz(~bits | 0x8000_0000) >> 1;
            }
            charnum += 3 * repeats;
            bits >>= @intCast(2 * repeats);
            bit_count += 2 * repeats;
            charnum += bits & 3;
            bit_count += 2;
            if (charnum >= max_sv1) break;
            advance(src, &ip, &bit_count);
            bits = std.mem.readInt(u32, src[ip..][0..4], .little) >> @intCast(bit_count);
        }
        const max: i32 = (2 * threshold - 1) - remaining;
        var count: i32 = undefined;
        if (@as(i32, @intCast(bits & @as(u32, @intCast(threshold - 1)))) < max) {
            count = @intCast(bits & @as(u32, @intCast(threshold - 1)));
            bit_count += nb_bits - 1;
        } else {
            count = @intCast(bits & @as(u32, @intCast(2 * threshold - 1)));
            if (count >= threshold) count -= max;
            bit_count += nb_bits;
        }
        count -= 1;
        if (count >= 0) remaining -= count else remaining += count;
        norm[charnum] = @intCast(count);
        charnum += 1;
        previous0 = count == 0;
        if (remaining < threshold) {
            if (remaining <= 1) break;
            nb_bits = @intCast(32 - @clz(@as(u32, @intCast(remaining))));
            threshold = @as(i32, 1) << (nb_bits - 1);
        }
        if (charnum >= max_sv1) break;
        advance(src, &ip, &bit_count);
        bits = std.mem.readInt(u32, src[ip..][0..4], .little) >> @intCast(bit_count);
    }
    if (remaining != 1) return error.Corrupt;
    if (charnum > max_sv1) return error.Corrupt;
    if (bit_count > 32) return error.Corrupt;
    max_symbol.* = charnum - 1;
    ip += (bit_count + 7) >> 3;
    return ip;
}

inline fn advance(src: []const u8, ip: *usize, bit_count: *u32) void {
    const end = src.len;
    if (ip.* + 7 <= end or ip.* + (bit_count.* >> 3) + 4 <= end) {
        ip.* += bit_count.* >> 3;
        bit_count.* &= 7;
    } else {
        bit_count.* -%= @intCast(8 * (end - 4 - ip.*));
        bit_count.* &= 31;
        ip.* = end - 4;
    }
}

inline fn tableStep(size: u32) u32 {
    return (size >> 1) + (size >> 3) + 3;
}

pub fn spreadSymbols(symbols: []u8, norm: []const i16, max_symbol: u32, table_log: u5, next: []u16) void {
    const size: u32 = @as(u32, 1) << table_log;
    var high: u32 = size - 1;
    for (0..max_symbol + 1) |s| {
        if (norm[s] == -1) {
            symbols[high] = @intCast(s);
            high -%= 1;
            next[s] = 1;
        } else {
            next[s] = @intCast(norm[s]);
        }
    }
    const mask = size - 1;
    const step = tableStep(size);
    if (high == mask) return spreadInOrder(symbols, norm[0 .. max_symbol + 1], size, step);
    var pos: u32 = 0;
    for (0..max_symbol + 1) |s| {
        var i: i32 = 0;
        while (i < norm[s]) : (i += 1) {
            symbols[pos] = @intCast(s);
            pos = (pos + step) & mask;
            while (pos > high) pos = (pos + step) & mask;
        }
    }
}

fn spreadInOrder(symbols: []u8, norm: []const i16, size: u32, step: u32) void {
    var row: [(1 << LL_MAX_LOG) + 8]u8 = undefined;
    var word: u64 = 0;
    var at: usize = 0;
    for (norm) |count| {
        const n: usize = @intCast(count);
        row[at..][0..8].* = @bitCast(word);
        var i: usize = 8;
        while (i < n) : (i += 8) row[at + i ..][0..8].* = @bitCast(word);
        at += n;
        word +%= 0x0101_0101_0101_0101;
    }
    const mask = size - 1;
    var pos: u32 = 0;
    var k: usize = 0;
    while (k < size) : (k += 2) {
        symbols[pos] = row[k];
        symbols[(pos + step) & mask] = row[k + 1];
        pos = (pos + 2 * step) & mask;
    }
}

pub const FseCell = packed struct(u32) { symbol: u8, bits: u8, state: u16 };

pub const WEIGHT_MAX_LOG = 6;

pub fn buildFse(table: []FseCell, norm: []const i16, max_symbol: u32, table_log: u5) void {
    const size: u32 = @as(u32, 1) << table_log;
    var symbols: [1 << WEIGHT_MAX_LOG]u8 = undefined;
    var next: [256]u16 = undefined;
    spreadSymbols(&symbols, norm, max_symbol, table_log, &next);
    for (0..size) |u| {
        const s = symbols[u];
        const x: u32 = next[s];
        next[s] += 1;
        const nb: u5 = @intCast(table_log - (31 - @clz(x)));
        table[u] = .{ .symbol = s, .bits = nb, .state = @intCast((x << nb) - size) };
    }
}

pub const Seq = packed struct(u64) {
    nb_bits: u8,
    extra_bits: u8,
    next_state: u16,
    base: u32,
};

pub const LL_MAX = 35;
pub const ML_MAX = 52;
pub const OF_MAX = 31;
pub const LL_MAX_LOG = 9;
pub const ML_MAX_LOG = 9;
pub const OF_MAX_LOG = 8;

pub const Kind = enum {
    ll,
    ml,
    of,

    pub fn maxSymbol(kind: Kind) u32 {
        return switch (kind) {
            .ll => LL_MAX,
            .ml => ML_MAX,
            .of => OF_MAX,
        };
    }

    pub fn maxLog(kind: Kind) u5 {
        return switch (kind) {
            .ll => LL_MAX_LOG,
            .ml => ML_MAX_LOG,
            .of => OF_MAX_LOG,
        };
    }

    pub fn base(kind: Kind, symbol: u32) u32 {
        return switch (kind) {
            .ll => zstd.literals_length_code_table[symbol][0],
            .ml => zstd.match_length_code_table[symbol][0],
            .of => (@as(u32, 1) << @intCast(symbol)) - @as(u32, if (symbol > 1) 3 else 0),
        };
    }

    pub fn extra(kind: Kind, symbol: u32) u8 {
        return switch (kind) {
            .ll => zstd.literals_length_code_table[symbol][1],
            .ml => zstd.match_length_code_table[symbol][1],
            .of => @intCast(symbol),
        };
    }
};

fn seqWords(comptime kind: Kind) [ML_MAX + 1]u64 {
    var words: [ML_MAX + 1]u64 = @splat(0);
    for (0..kind.maxSymbol() + 1) |s| {
        const symbol: u32 = @intCast(s);
        words[s] = @bitCast(Seq{ .nb_bits = 0, .extra_bits = kind.extra(symbol), .next_state = 0, .base = kind.base(symbol) });
    }
    return words;
}

pub noinline fn buildSeq(comptime kind: Kind, table: []Seq, norm: []const i16, max_symbol: u32, table_log: u5) void {
    std.debug.assert(table_log >= 3);
    const size: u32 = @as(u32, 1) << table_log;
    var symbols: [1 << LL_MAX_LOG]u8 = undefined;
    var next: [ML_MAX + 1]u16 = undefined;
    spreadSymbols(&symbols, norm, max_symbol, table_log, &next);
    const words = comptime seqWords(kind);
    var u: u32 = 0;
    while (u < size) : (u += 8) {
        inline for (0..8) |k| {
            const s = symbols[u + k];
            const x: u32 = next[s];
            next[s] += 1;
            const nb: u5 = @intCast(table_log - (31 - @clz(x)));
            const next_state: u64 = (x << nb) - size;
            table[u + k] = @bitCast(words[s] | next_state << @bitOffsetOf(Seq, "next_state") | nb);
        }
    }
}

pub fn buildSeqRle(comptime kind: Kind, table: []Seq, symbol: u32) void {
    table[0] = .{ .next_state = 0, .extra_bits = kind.extra(symbol), .nb_bits = 0, .base = kind.base(symbol) };
}

fn predefined(comptime kind: Kind) [1 << kind.maxLog()]Seq {
    @setEvalBranchQuota(100_000);
    var table: [1 << kind.maxLog()]Seq = undefined;
    switch (kind) {
        .ll => buildSeq(.ll, &table, &zstd.literals_length_default_distribution, LL_MAX, zstd.default_accuracy_log.literal),
        .ml => buildSeq(.ml, &table, &zstd.match_lengths_default_distribution, ML_MAX, zstd.default_accuracy_log.match),
        .of => buildSeq(.of, &table, &zstd.offset_codes_default_distribution, 28, zstd.default_accuracy_log.offset),
    }
    return table;
}

pub const PREDEFINED_LL = predefined(.ll);
pub const PREDEFINED_ML = predefined(.ml);
pub const PREDEFINED_OF = predefined(.of);

pub fn predefinedTable(comptime kind: Kind) []const Seq {
    return switch (kind) {
        .ll => PREDEFINED_LL[0 .. 1 << PREDEFINED_LOG.ll],
        .ml => PREDEFINED_ML[0 .. 1 << PREDEFINED_LOG.ml],
        .of => PREDEFINED_OF[0 .. 1 << PREDEFINED_LOG.of],
    };
}

pub const PREDEFINED_LOG = struct {
    pub const ll = zstd.default_accuracy_log.literal;
    pub const ml = zstd.default_accuracy_log.match;
    pub const of = zstd.default_accuracy_log.offset;
};

pub const HUF_MAX_LOG = 12;
pub const HUF_FAST_LOG = 11;

pub const HufCell = packed struct(u16) { symbol: u8, bits: u8 };

pub const Weights = struct {
    header: usize,
    table_log: u5,
    rank: [HUF_MAX_LOG + 1]u32,
};

pub fn readWeights(weights: *[256]u8, count: *u32, src: []const u8) Error!Weights {
    if (src.len == 0) return error.Corrupt;
    var size: usize = src[0];
    var out_len: usize = undefined;
    if (size >= 128) {
        out_len = size - 127;
        size = (out_len + 1) / 2;
        if (size + 1 > src.len) return error.Corrupt;
        if (out_len >= 256) return error.Corrupt;
        var n: usize = 0;
        while (n < out_len) : (n += 2) {
            weights[n] = src[1 + n / 2] >> 4;
            weights[n + 1] = src[1 + n / 2] & 15;
        }
    } else {
        if (size + 1 > src.len) return error.Corrupt;
        out_len = try decodeWeights(weights[0..255], src[1..][0..size]);
    }
    var lanes: [4][16]u32 = @splat(@splat(0));
    var high: u8 = 0;
    var n: usize = 0;
    while (n + 4 <= out_len) : (n += 4) {
        inline for (0..4) |lane| {
            const w = weights[n + lane];
            high = @max(high, w);
            lanes[lane][w & 15] += 1;
        }
    }
    while (n < out_len) : (n += 1) {
        const w = weights[n];
        high = @max(high, w);
        lanes[0][w & 15] += 1;
    }
    if (high > HUF_MAX_LOG) return error.Corrupt;
    var rank: [HUF_MAX_LOG + 1]u32 = undefined;
    var total: u32 = 0;
    for (&rank, 0..) |*r, w| {
        r.* = lanes[0][w] + lanes[1][w] + lanes[2][w] + lanes[3][w];
        total += r.* * ((@as(u32, 1) << @intCast(w)) >> 1);
    }
    if (total == 0) return error.Corrupt;
    const table_log: u32 = 32 - @clz(total);
    if (table_log > HUF_MAX_LOG) return error.Corrupt;
    const rest = (@as(u32, 1) << @intCast(table_log)) - total;
    const rest_log: u32 = 31 - @clz(rest);
    if (@as(u32, 1) << @intCast(rest_log) != rest) return error.Corrupt;
    const last: u8 = @intCast(rest_log + 1);
    weights[out_len] = last;
    rank[last] += 1;
    if (rank[1] < 2 or rank[1] & 1 != 0) return error.Corrupt;
    count.* = @intCast(out_len + 1);
    return .{ .header = size + 1, .table_log = @intCast(table_log), .rank = rank };
}

fn decodeWeights(out: []u8, src: []const u8) Error!usize {
    var norm: [256]i16 = undefined;
    var max_symbol: u32 = 255;
    var log: u32 = undefined;
    const header = readNCount(&norm, &max_symbol, &log, WEIGHT_MAX_LOG, src) catch return error.Corrupt;
    var table: [1 << WEIGHT_MAX_LOG]FseCell = undefined;
    buildFse(&table, &norm, max_symbol, @intCast(log));
    var bits = try BackwardBits.init(src[header..]);
    const shift: u6 = @intCast(log);
    var s1: u32 = @intCast(bits.read(shift));
    var s2: u32 = @intCast(bits.read(shift));
    if (bits.reload() == .overflow) return error.Corrupt;
    var op: usize = 0;
    const omax = out.len;
    while (bits.reload() == .unfinished and op + 3 < omax) : (op += 4) {
        out[op] = decodeFseSymbol(&table, &s1, &bits);
        out[op + 1] = decodeFseSymbol(&table, &s2, &bits);
        out[op + 2] = decodeFseSymbol(&table, &s1, &bits);
        out[op + 3] = decodeFseSymbol(&table, &s2, &bits);
    }
    while (true) {
        if (op + 2 > omax) return error.Corrupt;
        out[op] = decodeFseSymbol(&table, &s1, &bits);
        op += 1;
        if (bits.reload() == .overflow) {
            out[op] = decodeFseSymbol(&table, &s2, &bits);
            op += 1;
            break;
        }
        if (op + 2 > omax) return error.Corrupt;
        out[op] = decodeFseSymbol(&table, &s2, &bits);
        op += 1;
        if (bits.reload() == .overflow) {
            out[op] = decodeFseSymbol(&table, &s1, &bits);
            op += 1;
            break;
        }
    }
    return op;
}

inline fn decodeFseSymbol(table: []const FseCell, state: *u32, bits: *BackwardBits) u8 {
    const cell = table[state.*];
    state.* = cell.state + @as(u32, @intCast(bits.read(@intCast(cell.bits))));
    return cell.symbol;
}

pub const X2Cell = packed struct(u32) { seq: u16, bits: u8, len: u8 };

pub const Huffman = extern union {
    x1: [1 << HUF_MAX_LOG]HufCell,
    x2: [1 << HUF_FAST_LOG]X2Cell,
};

pub const HufKind = enum { x1, x2 };

pub const HufTable = struct { kind: HufKind, log: u5 };

const ALGO_TIME = [16][2][2]u32{
    .{ .{ 0, 0 }, .{ 1, 1 } },           .{ .{ 0, 0 }, .{ 1, 1 } },           .{ .{ 150, 216 }, .{ 381, 119 } },
    .{ .{ 170, 205 }, .{ 514, 112 } },   .{ .{ 177, 199 }, .{ 539, 110 } },   .{ .{ 197, 194 }, .{ 644, 107 } },
    .{ .{ 221, 192 }, .{ 735, 107 } },   .{ .{ 256, 189 }, .{ 881, 106 } },   .{ .{ 359, 188 }, .{ 1167, 109 } },
    .{ .{ 582, 187 }, .{ 1570, 114 } },  .{ .{ 688, 187 }, .{ 1712, 122 } },  .{ .{ 825, 186 }, .{ 1965, 136 } },
    .{ .{ 976, 185 }, .{ 2131, 150 } },  .{ .{ 1180, 186 }, .{ 2070, 175 } }, .{ .{ 1377, 185 }, .{ 1731, 202 } },
    .{ .{ 1412, 185 }, .{ 1695, 202 } },
};

pub fn preferX2(size: usize, compressed: usize) bool {
    const q: usize = if (compressed >= size) 15 else compressed * 16 / size;
    const d256: u32 = @intCast(size >> 8);
    const t0 = ALGO_TIME[q][0][0] + ALGO_TIME[q][0][1] * d256;
    var t1 = ALGO_TIME[q][1][0] + ALGO_TIME[q][1][1] * d256;
    t1 += t1 >> 5;
    return t1 < t0;
}

pub fn buildHuffman(table: *Huffman, weights: *const [256]u8, count: u32, w: Weights, pairs: bool) HufTable {
    if (pairs and w.table_log <= HUF_FAST_LOG) return buildX2(table, weights, count, w.table_log, &w.rank);
    return buildX1(table, weights, count, w.table_log, &w.rank);
}

noinline fn buildX1(table: *Huffman, weights: *const [256]u8, count: u32, table_log: u5, rank: *const [HUF_MAX_LOG + 1]u32) HufTable {
    var start: [HUF_MAX_LOG + 2]u32 = @splat(0);
    var next: u32 = 0;
    var first: [HUF_MAX_LOG + 2]u32 = @splat(0);
    var placed: u32 = 0;
    for (1..@as(usize, table_log) + 1) |w| {
        start[w] = next;
        next += rank[w] << @intCast(w - 1);
        first[w] = placed;
        placed += rank[w];
    }
    var sorted: [256]u8 = undefined;
    var fill = first;
    fill[0] = placed;
    for (weights[0..count], 0..) |w, sym| {
        sorted[fill[w]] = @intCast(sym);
        fill[w] += 1;
    }
    const cells: [*]u16 = @ptrCast(&table.x1);
    for (1..@as(usize, table_log) + 1) |w| {
        const syms = sorted[first[w]..][0..rank[w]];
        const bits: u16 = @as(u16, table_log + 1 - @as(u16, @intCast(w))) << 8;
        var at: usize = start[w];
        switch (w - 1) {
            0 => for (syms) |sym| {
                cells[at] = bits | sym;
                at += 1;
            },
            1 => for (syms) |sym| {
                const v: u32 = bits | sym;
                @as(*align(2) u32, @ptrCast(cells + at)).* = v * 0x0001_0001;
                at += 2;
            },
            2 => for (syms) |sym| {
                const v: u64 = bits | sym;
                @as(*align(2) u64, @ptrCast(cells + at)).* = v * 0x0001_0001_0001_0001;
                at += 4;
            },
            else => |shift| {
                const len = @as(usize, 1) << @intCast(shift);
                for (syms) |sym| {
                    const wide: @Vector(8, u16) = @splat(bits | sym);
                    var i: usize = 0;
                    while (i < len) : (i += 8) @as(*align(2) [8]u16, @ptrCast(cells + at + i)).* = wide;
                    at += len;
                }
            },
        }
    }
    return .{ .kind = .x1, .log = table_log };
}

fn fillX2(cells: []X2Cell, cell: X2Cell) void {
    const raw: u32 = @bitCast(cell);
    if (cells.len < 8) {
        for (cells) |*c| c.* = cell;
        return;
    }
    const wide: @Vector(8, u32) = @splat(raw);
    var i: usize = 0;
    while (i < cells.len) : (i += 8) @as(*align(1) [8]u32, @ptrCast(cells[i..].ptr)).* = wide;
}

inline fn x2Cell(symbol: u32, bits: u32, base: u32, level: u8) X2Cell {
    return .{ .seq = @intCast(if (level == 1) symbol else base + (symbol << 8)), .bits = @intCast(bits), .len = level };
}

fn buildX2(table: *Huffman, weights: *const [256]u8, count: u32, table_log: u5, rank: *const [HUF_MAX_LOG + 1]u32) HufTable {
    const target: u32 = HUF_FAST_LOG;
    var max_w: u32 = table_log;
    while (rank[max_w] == 0) max_w -= 1;
    var start0: [HUF_MAX_LOG + 3]u32 = @splat(0);
    const rank_start = start0[1..];
    var next: u32 = 0;
    for (1..max_w + 1) |w| {
        rank_start[w] = next;
        next += rank[w];
    }
    rank_start[0] = next;
    rank_start[max_w + 1] = next;
    var sorted: [256]u8 = undefined;
    for (weights[0..count], 0..) |w, sym| {
        sorted[rank_start[w]] = @intCast(sym);
        rank_start[w] += 1;
    }
    rank_start[0] = 0;
    var start = start0;
    for (1..max_w + 2) |w| start[w] = rank_start[w - 1];
    var rank_val: [HUF_MAX_LOG][HUF_MAX_LOG + 1]u32 = undefined;
    const rescale: i32 = @as(i32, @intCast(target)) - @as(i32, table_log) - 1;
    var next_val: u32 = 0;
    for (1..max_w + 1) |w| {
        rank_val[0][w] = next_val;
        const shift: i32 = @as(i32, @intCast(w)) + rescale;
        next_val += rank[w] << @intCast(shift);
    }
    const min_bits = table_log + 1 - max_w;
    var consumed: u32 = min_bits;
    while (consumed < target - min_bits + 1) : (consumed += 1) {
        for (1..max_w + 1) |w| rank_val[consumed][w] = rank_val[0][w] >> @intCast(consumed);
    }
    const baseline: u32 = @as(u32, table_log) + 1;
    const scale_log: i32 = @as(i32, @intCast(baseline)) - @as(i32, @intCast(target));
    const cells = &table.x2;
    for (1..max_w + 1) |w| {
        const begin = start[w];
        const end = start[w + 1];
        const nb: u32 = baseline - @as(u32, @intCast(w));
        if (target - nb >= baseline - max_w) {
            var at = rank_val[0][w];
            const len = @as(u32, 1) << @intCast(target - nb);
            const min_weight: u32 = @intCast(@max(@as(i32, @intCast(nb)) + scale_log, 1));
            for (sorted[begin..end]) |first| {
                fillLevel2(cells[at..][0..len], target, nb, &rank_val[nb], min_weight, max_w + 1, &sorted, &start, baseline, first);
                at += len;
            }
        } else {
            fillForWeight(cells[rank_val[0][w]..], sorted[begin..end], nb, target, 0, 1);
        }
    }
    return .{ .kind = .x2, .log = HUF_FAST_LOG };
}

fn fillForWeight(cells: []X2Cell, symbols: []const u8, bits: u32, target: u32, base: u32, level: u8) void {
    const len = @as(usize, 1) << @intCast(target - bits);
    var at: usize = 0;
    for (symbols) |sym| {
        fillX2(cells[at..][0..len], x2Cell(sym, bits, base, level));
        at += len;
    }
}

fn fillLevel2(cells: []X2Cell, target: u32, consumed: u32, rank_val: *const [HUF_MAX_LOG + 1]u32, min_weight: u32, max_weight1: u32, sorted: *const [256]u8, start: *const [HUF_MAX_LOG + 3]u32, baseline: u32, first: u8) void {
    if (min_weight > 1) fillX2(cells[0..rank_val[min_weight]], x2Cell(first, consumed, 0, 1));
    var w = min_weight;
    while (w < max_weight1) : (w += 1) {
        const nb = baseline - w;
        fillForWeight(cells[rank_val[w]..], sorted[start[w]..start[w + 1]], nb + consumed, target, first, 2);
    }
}

pub fn decode1(table: *const Huffman, t: HufTable, out: []u8, src: []const u8) Error!void {
    var bits = try BackwardBits.init(src);
    switch (t.kind) {
        .x1 => streamX1(&table.x1, t.log, &bits, out),
        .x2 => _ = streamX2(&table.x2, &bits, out),
    }
    if (!bits.ended()) return error.Corrupt;
}

pub fn decode4(table: *const Huffman, t: HufTable, out: []u8, src: []const u8) Error!void {
    if (src.len < 10) return error.Corrupt;
    if (out.len < 6) return error.Corrupt;
    const l1: usize = std.mem.readInt(u16, src[0..2], .little);
    const l2: usize = std.mem.readInt(u16, src[2..4], .little);
    const l3: usize = std.mem.readInt(u16, src[4..6], .little);
    if (l1 + l2 + l3 + 6 > src.len) return error.Corrupt;
    const segment = (out.len + 3) / 4;
    if (3 * segment > out.len) return error.Corrupt;
    const starts: [4]usize = .{ 6, 6 + l1, 6 + l1 + l2, 6 + l1 + l2 + l3 };
    var bits: [4]BackwardBits = .{
        try BackwardBits.init(src[starts[0]..starts[1]]),
        try BackwardBits.init(src[starts[1]..starts[2]]),
        try BackwardBits.init(src[starts[2]..starts[3]]),
        try BackwardBits.init(src[starts[3]..]),
    };
    var op: [4]usize = .{ 0, segment, 2 * segment, 3 * segment };
    const ends: [4]usize = .{ segment, 2 * segment, 3 * segment, out.len };
    switch (t.kind) {
        .x1 => {
            if (t.log <= HUF_FAST_LOG) try fastLoop4(.x1, table, t.log, src, starts, &bits, out, &op, ends);
            for (0..4) |k| streamX1(&table.x1, t.log, &bits[k], out[op[k]..ends[k]]);
        },
        .x2 => {
            try fastLoop4(.x2, table, t.log, src, starts, &bits, out, &op, ends);
            for (0..4) |k| _ = streamX2(&table.x2, &bits[k], out[op[k]..ends[k]]);
        },
    }
    for (bits) |b| if (!b.ended()) return error.Corrupt;
}

fn fastLoop4(comptime kind: HufKind, table: *const Huffman, log: u5, src: []const u8, starts: [4]usize, bits: *[4]BackwardBits, out: []u8, op: *[4]usize, ends: [4]usize) Error!void {
    var unread: [4]u64 = undefined;
    var ptr: [4]usize = undefined;
    for (0..4) |k| {
        const len = bits[k].bytes.len;
        if (starts[k] + len < 8) return;
        ptr[k] = starts[k] + len - 8;
        const used = bits[k].consumed - 8 * @as(u32, @intCast(8 -| len));
        unread[k] = (std.mem.readInt(u64, src[ptr[k]..][0..8], .little) | 1) << @intCast(used);
    }
    const shift: u6 = @intCast(64 - @as(u7, log));
    var o = op.*;
    while (true) {
        var rounds = (ends[3] - o[3]) / if (kind == .x1) 5 else 10;
        if (kind == .x2) inline for (0..3) |k| {
            rounds = @min(rounds, (ends[k] - o[k]) / 10);
        };
        if (rounds == 0) break;
        const lowest = @min(@min(ptr[0], ptr[1]), @min(ptr[2], ptr[3]));
        if (lowest >= 7) {
            rounds = @min(rounds, lowest / 7);
            while (rounds != 0) : (rounds -= 1) _ = round4(kind, false, table, shift, src, &unread, &ptr, out, &o);
        } else {
            while (rounds != 0) : (rounds -= 1) if (!round4(kind, true, table, shift, src, &unread, &ptr, out, &o)) return error.Corrupt;
        }
    }
    for (0..4) |k| {
        const below = starts[k] -| ptr[k];
        bits[k].ptr = ptr[k] -| starts[k];
        bits[k].consumed = @ctz(unread[k]) + 8 * @as(u32, @intCast(below));
        bits[k].container = if (below < 8) std.mem.readInt(u64, src[ptr[k]..][0..8], .little) >> @intCast(8 * below) else 0;
    }
    op.* = o;
}

inline fn round4(comptime kind: HufKind, comptime near_start: bool, table: *const Huffman, shift: u6, src: []const u8, unread: *[4]u64, ptr: *[4]usize, out: []u8, o: *[4]usize) bool {
    inline for (0..5) |i| {
        inline for (0..4) |k| {
            if (kind == .x1) {
                const cell: u16 = @bitCast(table.x1[@intCast(unread[k] >> shift)]);
                out[o[k] + i] = @truncate(cell);
                unread[k] <<= @truncate(cell >> 8);
            } else {
                const cell = table.x2[@intCast(unread[k] >> (64 - HUF_FAST_LOG))];
                @as(*align(1) u16, @ptrCast(out[o[k]..].ptr)).* = cell.seq;
                unread[k] <<= @truncate(cell.bits);
                o[k] += cell.len;
            }
        }
    }
    var whole = true;
    inline for (0..4) |k| {
        if (kind == .x1) o[k] += 5;
        if (near_start and unread[k] == 0) whole = false;
        const used: usize = @ctz(unread[k]);
        const back = if (near_start) @min(used >> 3, ptr[k]) else used >> 3;
        ptr[k] -= back;
        unread[k] = (std.mem.readInt(u64, src[ptr[k]..][0..8], .little) | 1) << @truncate(used - 8 * back);
    }
    return whole;
}

fn streamX1(table: *const [1 << HUF_MAX_LOG]HufCell, log: u5, bits: *BackwardBits, out: []u8) void {
    var p: usize = 0;
    const shift: u6 = @intCast(log);
    if (out.len > 3) {
        while (bits.reload() == .unfinished and p < out.len - 3) : (p += 4) {
            inline for (0..4) |i| {
                const cell = table[@intCast(bits.look(shift))];
                bits.skip(cell.bits);
                out[p + i] = cell.symbol;
            }
        }
    } else {
        _ = bits.reload();
    }
    while (p < out.len) : (p += 1) {
        const cell = table[@intCast(bits.look(shift))];
        bits.skip(cell.bits);
        out[p] = cell.symbol;
    }
}

inline fn symbolX2(table: *const [1 << HUF_FAST_LOG]X2Cell, shift: u6, bits: *BackwardBits, out: []u8, p: usize) usize {
    const cell = table[@intCast(bits.look(shift))];
    @as(*align(1) u16, @ptrCast(out[p..].ptr)).* = cell.seq;
    bits.skip(cell.bits);
    return cell.len;
}

fn streamX2(table: *const [1 << HUF_FAST_LOG]X2Cell, bits: *BackwardBits, out: []u8) usize {
    var p: usize = 0;
    const end = out.len;
    const shift = HUF_FAST_LOG;
    if (end >= 8) {
        while (bits.reload() == .unfinished and p + 9 < end) {
            inline for (0..5) |_| p += symbolX2(table, shift, bits, out, p);
        }
    } else {
        _ = bits.reload();
    }
    if (end >= 2) {
        while (bits.reload() == .unfinished and p + 2 <= end) p += symbolX2(table, shift, bits, out, p);
        while (p + 2 <= end) p += symbolX2(table, shift, bits, out, p);
    }
    if (p < end) {
        out[p] = lastX2(table, shift, bits);
        p += 1;
    }
    return p;
}

fn lastX2(table: *const [1 << HUF_FAST_LOG]X2Cell, shift: u6, bits: *BackwardBits) u8 {
    const index: usize = @intCast(bits.look(shift));
    const cell = table[index];
    bits.skip(if (cell.len == 1) cell.bits else firstBits(table, shift, index));
    return @truncate(cell.seq);
}

fn firstBits(table: *const [1 << HUF_FAST_LOG]X2Cell, shift: u6, index: usize) u32 {
    const first: u8 = @truncate(table[index].seq);
    var bits: u32 = shift;
    while (bits > 1) : (bits -= 1) {
        const run = @as(usize, 2) << @intCast(shift - bits);
        const from = index & ~(run - 1);
        if (@as(u8, @truncate(table[from].seq)) != first or @as(u8, @truncate(table[from + run - 1].seq)) != first) break;
    }
    return bits;
}

pub fn verify1(table: *const Huffman, t: HufTable, count: usize, src: []const u8) Error!void {
    var bits = try BackwardBits.init(src);
    skipSymbols(table, t, &bits, count);
    if (!bits.ended()) return error.Corrupt;
}

pub fn verify4(table: *const Huffman, t: HufTable, count: usize, src: []const u8) Error!void {
    if (src.len < 10) return error.Corrupt;
    if (count < 6) return error.Corrupt;
    const l1: usize = std.mem.readInt(u16, src[0..2], .little);
    const l2: usize = std.mem.readInt(u16, src[2..4], .little);
    const l3: usize = std.mem.readInt(u16, src[4..6], .little);
    if (l1 + l2 + l3 + 6 > src.len) return error.Corrupt;
    const segment = (count + 3) / 4;
    if (3 * segment > count) return error.Corrupt;
    var bits: [4]BackwardBits = .{
        try BackwardBits.init(src[6..][0..l1]),
        try BackwardBits.init(src[6 + l1 ..][0..l2]),
        try BackwardBits.init(src[6 + l1 + l2 ..][0..l3]),
        try BackwardBits.init(src[6 + l1 + l2 + l3 ..]),
    };
    const counts: [4]usize = .{ segment, segment, segment, count - 3 * segment };
    for (&bits, counts) |*b, n| skipSymbols(table, t, b, n);
    for (bits) |b| if (!b.ended()) return error.Corrupt;
}

fn skipSymbols(table: *const Huffman, t: HufTable, bits: *BackwardBits, count: usize) void {
    const shift: u6 = @intCast(t.log);
    var left = count;
    switch (t.kind) {
        .x1 => while (left > 0) : (left -= 1) {
            _ = bits.reload();
            bits.skip(table.x1[@intCast(bits.look(shift))].bits);
        },
        .x2 => {
            while (left >= 2) {
                _ = bits.reload();
                const cell = table.x2[@intCast(bits.look(shift))];
                bits.skip(cell.bits);
                left -= cell.len;
            }
            if (left == 1) {
                _ = bits.reload();
                _ = lastX2(&table.x2, shift, bits);
            }
        },
    }
}

test "[unit] - [zstd fse]: predefined tables match the RFC 8878 appendix cells" {
    try std.testing.expectEqual(@as(u32, 0), PREDEFINED_LL[0].base);
    try std.testing.expectEqual(@as(u8, 4), PREDEFINED_LL[0].nb_bits);
    try std.testing.expectEqual(@as(u16, 0), PREDEFINED_LL[0].next_state);
    try std.testing.expectEqual(@as(u16, 16), PREDEFINED_LL[1].next_state);
    try std.testing.expectEqual(@as(u32, 3), PREDEFINED_ML[0].base);
    try std.testing.expectEqual(@as(u8, 6), PREDEFINED_ML[0].nb_bits);
    try std.testing.expectEqual(@as(u32, 1), PREDEFINED_OF[0].base);
    try std.testing.expectEqual(@as(u8, 0), PREDEFINED_OF[0].extra_bits);
    try std.testing.expectEqual(@as(u8, 5), PREDEFINED_OF[0].nb_bits);
}

test "[property] - [zstd huffman]: tables of one and two symbols accept the same streams with the same bytes" {
    var random = std.Random.DefaultPrng.init(0x4055);
    const rng = random.random();
    var accepted: usize = 0;
    for (0..60) |_| {
        var lengths: [24]u8 = undefined;
        const count = rng.intRangeAtMost(u32, 2, lengths.len);
        const log = rng.intRangeAtMost(u5, @intCast(std.math.log2_int_ceil(u32, count)), HUF_FAST_LOG);
        @memset(&lengths, 0);
        var used: usize = 1;
        while (used < count) : (used += 1) {
            var at = rng.uintLessThan(usize, used);
            while (lengths[at] == log) at = (at + 1) % used;
            lengths[at] += 1;
            lengths[used] = lengths[at];
        }
        var weights: [256]u8 = @splat(0);
        var rank: [HUF_MAX_LOG + 1]u32 = @splat(0);
        const longest = std.mem.max(u8, lengths[0..count]);
        for (weights[0..count], lengths[0..count]) |*w, length| {
            w.* = longest + 1 - length;
            rank[w.*] += 1;
        }
        var one: Huffman = undefined;
        var two: Huffman = undefined;
        const t1 = buildX1(&one, &weights, count, @intCast(longest), &rank);
        const t2 = buildX2(&two, &weights, count, @intCast(longest), &rank);
        for (0..60) |_| {
            var src: [12]u8 = undefined;
            const stream = src[0..rng.intRangeAtMost(usize, 1, src.len)];
            rng.bytes(stream);
            var end: usize = 0;
            var bits = BackwardBits.init(stream) catch continue;
            while (bits.reload() != .overflow and !bits.ended()) : (end += 1) {
                bits.skip(one.x1[@intCast(bits.look(@intCast(t1.log)))].bits);
            }
            for ([_]usize{ end -| 2, end -| 1, end, end + 1, end + 2 }) |size| {
                if (size == 0) continue;
                var a: [100]u8 = undefined;
                var b: [100]u8 = undefined;
                const single = decode1(&one, t1, a[0..size], stream);
                try std.testing.expectEqual(single, decode1(&two, t2, b[0..size], stream));
                try std.testing.expectEqual(single, verify1(&one, t1, size, stream));
                try std.testing.expectEqual(single, verify1(&two, t2, size, stream));
                if (single) {
                    try std.testing.expectEqualSlices(u8, a[0..size], b[0..size]);
                    accepted += 1;
                } else |_| {}
            }
        }
    }
    try std.testing.expect(accepted > 500);
}
