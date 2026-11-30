//! zstd frame and block decoding (RFC 8878, section 3), following libzstd 1.5.7 (BSD; notice in `NOTICE`). A block
//! decodes into `out[pos..]` with the history `History.ext` followed by `out[History.lowest..pos]`; a ring decoder
//! puts the bytes before its wrap point in `ext`, and a match reaching them takes the exact path. Literals are first
//! placed at the end of the block's room (`pos` plus the block maximum, or `out.len`), so they are copied once and
//! the write position never passes the next unread literal. The fast loop runs while one sequence and `SLACK` bytes
//! of over-copy fit before that literal; the rest takes the exact path. `out` past the returned position is
//! unspecified. A block's damage is reported before an output limit it also passes: once the output has no room,
//! literals are checked without being stored and sequences without being run, and `OutputLimitExceeded` comes last.

const std = @import("std");
const entropy = @import("entropy.zig");
const copy = @import("../../kernel/copy.zig");

const Seq = entropy.Seq;

pub const Error = error{
    Truncated,
    BadHeader,
    WindowTooLarge,
    DictionaryUnsupported,
    BadBlock,
    BadLiterals,
    BadHuffman,
    BadSequences,
    BadOffset,
    ContentSizeMismatch,
    ChecksumMismatch,
    TrailingData,
    OutputLimitExceeded,
};

pub const MAGIC: u32 = 0xFD2FB528;
pub const SKIPPABLE_MASK: u32 = 0xFFFF_FFF0;
pub const SKIPPABLE: u32 = 0x184D_2A50;
pub const BLOCK_MAX = 1 << 17;
pub const WINDOW_LOG_MAX = 31;
pub const SLACK = 32;

pub const Tables = struct {
    ll: [1 << entropy.LL_MAX_LOG]Seq = undefined,
    ml: [1 << entropy.ML_MAX_LOG]Seq = undefined,
    of: [1 << entropy.OF_MAX_LOG]Seq = undefined,
    huf: entropy.Huffman = undefined,
};

const Source = enum { predefined, own };

pub const Entropy = struct {
    rep: [3]u32 = .{ 1, 4, 8 },
    huf: ?entropy.HufTable = null,
    seq_ready: bool = false,
    ll: Source = .predefined,
    ml: Source = .predefined,
    of: Source = .predefined,
    ll_log: u5 = entropy.PREDEFINED_LOG.ll,
    ml_log: u5 = entropy.PREDEFINED_LOG.ml,
    of_log: u5 = entropy.PREDEFINED_LOG.of,
};

pub const Frame = struct {
    header_len: usize,
    window: u64,
    content: ?u64,
    checksum: bool,
    block_max: u32,
};

pub fn frameHeader(src: []const u8) Error!Frame {
    if (src.len < 5) return error.Truncated;
    const fhd = src[4];
    if (fhd & 0x08 != 0) return error.BadHeader;
    const single = fhd & 0x20 != 0;
    const did_len: usize = ([4]u8{ 0, 1, 2, 4 })[fhd & 3];
    const fcs_code = fhd >> 6;
    const fcs_len: usize = if (fcs_code == 0) @intFromBool(single) else @as(usize, 1) << @intCast(fcs_code);
    const len = 5 + @as(usize, @intFromBool(!single)) + did_len + fcs_len;
    if (src.len < len) return error.Truncated;
    var at: usize = 5;
    var window: u64 = 0;
    if (!single) {
        const wd = src[at];
        at += 1;
        const log: u6 = @intCast(10 + (wd >> 3));
        if (log > WINDOW_LOG_MAX) return error.WindowTooLarge;
        window = @as(u64, 1) << log;
        window += (window >> 3) * (wd & 7);
    }
    var dict: u32 = 0;
    for (0..did_len) |i| dict |= @as(u32, src[at + i]) << @intCast(8 * i);
    at += did_len;
    if (dict != 0) return error.DictionaryUnsupported;
    var content: ?u64 = null;
    if (fcs_len != 0) {
        var v: u64 = 0;
        for (0..fcs_len) |i| v |= @as(u64, src[at + i]) << @intCast(8 * i);
        if (fcs_len == 2) v += 256;
        content = v;
    }
    if (single) window = content.?;
    return .{ .header_len = len, .window = window, .content = content, .checksum = fhd & 0x04 != 0, .block_max = @intCast(@min(window, BLOCK_MAX)) };
}

pub const History = struct { lowest: usize, ext: []const u8 = &.{}, ext_wide: bool = false };

pub const BlockHeader = struct { last: bool, kind: u2, size: u32 };

pub fn blockHeader(bytes: *const [3]u8) BlockHeader {
    const h = std.mem.readInt(u24, bytes, .little);
    return .{ .last = h & 1 != 0, .kind = @intCast((h >> 1) & 3), .size = @intCast(h >> 3) };
}

pub fn decodeSlice(tables: *Tables, input: []const u8, output: []u8) Error!usize {
    if (input.len == 0) return error.Truncated;
    var ip: usize = 0;
    var op: usize = 0;
    var frames: usize = 0;
    while (ip < input.len) : (frames += 1) {
        const rest = input[ip..];
        if (rest.len < 4) return if (frames > 0) error.TrailingData else error.Truncated;
        const magic = std.mem.readInt(u32, rest[0..4], .little);
        if (magic == MAGIC) {
            var used: usize = undefined;
            op = try decodeFrame(tables, rest, &used, output, op);
            ip += used;
        } else if (magic & SKIPPABLE_MASK == SKIPPABLE) {
            if (rest.len < 8) return error.Truncated;
            const size = std.mem.readInt(u32, rest[4..8], .little);
            if (size > rest.len - 8) return error.Truncated;
            ip += 8 + @as(usize, size);
        } else {
            return if (frames > 0) error.TrailingData else error.BadHeader;
        }
    }
    return op;
}

fn decodeFrame(tables: *Tables, src: []const u8, used: *usize, out: []u8, start: usize) Error!usize {
    const frame = try frameHeader(src);
    var ip = frame.header_len;
    var pos = start;
    var state: Entropy = .{};
    var hash = std.hash.XxHash64.init(0);
    while (true) {
        if (src.len - ip < 3) return error.Truncated;
        const block = blockHeader(src[ip..][0..3]);
        ip += 3;
        if (block.size > frame.block_max) return error.BadBlock;
        const before = pos;
        switch (block.kind) {
            0 => {
                if (src.len - ip < block.size) return error.Truncated;
                if (out.len - pos < block.size) return error.OutputLimitExceeded;
                @memcpy(out[pos..][0..block.size], src[ip..][0..block.size]);
                pos += block.size;
                ip += block.size;
            },
            1 => {
                if (src.len - ip < 1) return error.Truncated;
                if (out.len - pos < block.size) return error.OutputLimitExceeded;
                copy.dist1Broadcast32(out[pos..][0..block.size], src[ip]);
                pos += block.size;
                ip += 1;
            },
            2 => {
                if (src.len - ip < block.size) return error.Truncated;
                pos = decodeBlock(tables, &state, src[ip..][0..block.size], out, pos, .{ .lowest = start }, frame.block_max) catch |e| {
                    if (e != error.OutputLimitExceeded) return e;
                    return verifyBlock(tables, &state, src[ip..][0..block.size], out, pos, .{ .lowest = start }, frame.block_max);
                };
                ip += block.size;
            },
            3 => return error.BadBlock,
        }
        if (frame.checksum) hash.update(out[before..pos]);
        if (block.last) break;
    }
    if (frame.content) |c| if (c != pos - start) return error.ContentSizeMismatch;
    if (frame.checksum) {
        if (src.len - ip < 4) return error.Truncated;
        if (@as(u32, @truncate(hash.final())) != std.mem.readInt(u32, src[ip..][0..4], .little)) return error.ChecksumMismatch;
        ip += 4;
    }
    used.* = ip;
    return pos;
}

const Literals = struct { kind: u2, size: usize, compressed: usize, header: usize, four: bool };

fn literalsHeader(src: []const u8, block_len: usize) Error!Literals {
    const b0 = src[0];
    const kind: u2 = @intCast(b0 & 3);
    const format: u2 = @intCast((b0 >> 2) & 3);
    if (kind < 2) {
        return switch (format) {
            0, 2 => .{ .kind = kind, .size = b0 >> 3, .compressed = 0, .header = 1, .four = false },
            1 => .{ .kind = kind, .size = (b0 >> 4) + (@as(usize, src[1]) << 4), .compressed = 0, .header = 2, .four = false },
            3 => blk: {
                if (block_len < 3) return error.BadLiterals;
                break :blk .{ .kind = kind, .size = (b0 >> 4) + (@as(usize, src[1]) << 4) + (@as(usize, src[2]) << 12), .compressed = 0, .header = 3, .four = false };
            },
        };
    }
    if (block_len < 5) return error.BadLiterals;
    const word = std.mem.readInt(u40, src[0..5], .little);
    return switch (format) {
        0, 1 => .{ .kind = kind, .size = @intCast((word >> 4) & 0x3FF), .compressed = @intCast((word >> 14) & 0x3FF), .header = 3, .four = format == 1 },
        2 => .{ .kind = kind, .size = @intCast((word >> 4) & 0x3FFF), .compressed = @intCast((word >> 18) & 0x3FFF), .header = 4, .four = true },
        3 => .{ .kind = kind, .size = @intCast((word >> 4) & 0x3FFFF), .compressed = @intCast((word >> 22) & 0x3FFFF), .header = 5, .four = true },
    };
}

pub fn decodeBlock(tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, block_max: u32) Error!usize {
    const head = src[0..@min(src.len, 5)];
    const section = try literalsLength(head, src.len);
    const placed = try decodeLiterals(tables, state, head, src[0..section], out, pos, block_max);
    return decodeSequences(tables, state, src[section..], out, pos, history, placed);
}

pub const Placed = struct { lit: usize, end: usize, full_lit: usize, room_error: Error };

pub fn literalsLength(head: []const u8, block_len: usize) Error!usize {
    if (block_len < 2) return error.BadBlock;
    const lits = try literalsHeader(head, block_len);
    const body: usize = switch (lits.kind) {
        0 => lits.size,
        1 => 1,
        else => lits.compressed,
    };
    if (body > block_len - lits.header) return error.BadLiterals;
    return lits.header + body;
}

pub fn decodeLiterals(tables: *Tables, state: *Entropy, head: []const u8, section: []const u8, out: []u8, pos: usize, block_max: u32) Error!Placed {
    const lits = try literalsHeader(head, head.len);
    if (lits.size > block_max) return error.BadLiterals;
    const full = pos + block_max <= out.len;
    const end = if (full) pos + block_max else out.len;
    const room_error: Error = if (full) error.BadBlock else error.OutputLimitExceeded;
    if (lits.size > end - pos) return room_error;
    const lit = end - lits.size;
    const body = section[lits.header..];
    switch (lits.kind) {
        0 => @memcpy(out[lit..end], body),
        1 => copy.dist1Broadcast32(out[lit..end], body[0]),
        else => {
            if (lits.four and lits.size < 6) return error.BadLiterals;
            var stream = body;
            if (lits.kind == 2) {
                if (body.len == 0) return error.BadHuffman;
                var weights: [256]u8 = undefined;
                var count: u32 = undefined;
                const w = entropy.readWeights(&weights, &count, body) catch return error.BadHuffman;
                if (w.header >= body.len) return error.BadHuffman;
                state.huf = if (lits.four and entropy.preferX2(lits.size, lits.compressed))
                    entropy.buildX2(&tables.huf, &weights, count, w.table_log, &w.rank)
                else
                    entropy.buildX1(&tables.huf, &weights, count, w.table_log, &w.rank);
                stream = body[w.header..];
            }
            const table = state.huf orelse return error.BadHuffman;
            const target = out[lit..end];
            if (lits.four) {
                entropy.decode4(&tables.huf, table, target, stream) catch return error.BadHuffman;
            } else {
                entropy.decode1(&tables.huf, table, target, stream) catch return error.BadHuffman;
            }
        },
    }
    return .{ .lit = lit, .end = end, .full_lit = pos + block_max - lits.size, .room_error = room_error };
}

pub fn decodeSequences(tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, placed: Placed) Error!usize {
    if (history.ext.len == 0) return sequences(false, false, tables, state, src, out, pos, history, placed);
    return sequences(true, false, tables, state, src, out, pos, history, placed);
}

fn sequencesHeader(tables: *Tables, state: *Entropy, src: []const u8, nseq: *u32) Error!usize {
    if (src.len < 1) return error.BadSequences;
    var ip: usize = 1;
    var n: u32 = src[0];
    if (n > 0x7F) {
        if (n == 0xFF) {
            if (src.len < 3) return error.BadSequences;
            n = @as(u32, std.mem.readInt(u16, src[1..3], .little)) + 0x7F00;
            ip = 3;
        } else {
            if (src.len < 2) return error.BadSequences;
            n = ((n - 0x80) << 8) + src[1];
            ip = 2;
        }
    }
    nseq.* = n;
    if (n == 0) {
        if (ip != src.len) return error.BadSequences;
        return ip;
    }
    if (ip >= src.len) return error.BadSequences;
    const modes = src[ip];
    ip += 1;
    if (modes & 3 != 0) return error.BadSequences;
    ip += try seqTable(.ll, tables, state, @intCast(modes >> 6), src[ip..]);
    ip += try seqTable(.of, tables, state, @intCast((modes >> 4) & 3), src[ip..]);
    ip += try seqTable(.ml, tables, state, @intCast((modes >> 2) & 3), src[ip..]);
    return ip;
}

fn seqTable(comptime kind: entropy.Kind, tables: *Tables, state: *Entropy, mode: u2, src: []const u8) Error!usize {
    const own = &@field(tables, @tagName(kind));
    const which = &@field(state, @tagName(kind));
    const log = &@field(state, @tagName(kind) ++ "_log");
    switch (mode) {
        0 => {
            which.* = .predefined;
            log.* = @field(entropy.PREDEFINED_LOG, @tagName(kind));
            return 0;
        },
        1 => {
            if (src.len < 1) return error.BadSequences;
            if (src[0] > kind.maxSymbol()) return error.BadSequences;
            entropy.buildSeqRle(kind, own, src[0]);
            which.* = .own;
            log.* = 0;
            return 1;
        },
        2 => {
            var norm: [entropy.ML_MAX + 1]i16 = undefined;
            var max_symbol: u32 = kind.maxSymbol();
            var table_log: u32 = undefined;
            const n = entropy.readNCount(&norm, &max_symbol, &table_log, kind.maxLog(), src) catch return error.BadSequences;
            entropy.buildSeq(kind, own, &norm, max_symbol, @intCast(table_log));
            which.* = .own;
            log.* = @intCast(table_log);
            return n;
        },
        3 => {
            if (!state.seq_ready) return error.BadSequences;
            return 0;
        },
    }
}

fn tablePtr(comptime kind: entropy.Kind, tables: *const Tables, source: Source) [*]const Seq {
    return switch (source) {
        .own => &@field(tables, @tagName(kind)),
        .predefined => switch (kind) {
            .ll => &entropy.PREDEFINED_LL,
            .ml => &entropy.PREDEFINED_ML,
            .of => &entropy.PREDEFINED_OF,
        },
    };
}

fn sequences(comptime has_ext: bool, comptime virtual: bool, tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, placed: Placed) Error!usize {
    const lowest = history.lowest;
    const lit_start = placed.lit;
    const lit_end = placed.end;
    var overflow = virtual;
    var nseq: u32 = undefined;
    const header = try sequencesHeader(tables, state, src, &nseq);
    var op = pos;
    var lp = lit_start;
    if (nseq != 0) {
        state.seq_ready = true;
        var bits = entropy.BackwardBits.init(src[header..]) catch return error.BadSequences;
        const ll_table = tablePtr(.ll, tables, state.ll);
        const ml_table = tablePtr(.ml, tables, state.ml);
        const of_table = tablePtr(.of, tables, state.of);
        var ll_state: usize = @intCast(bits.read(state.ll_log));
        _ = bits.reload();
        var of_state: usize = @intCast(bits.read(state.of_log));
        _ = bits.reload();
        var ml_state: usize = @intCast(bits.read(state.ml_log));
        _ = bits.reload();
        var rep0: u64 = state.rep[0];
        var rep1: u64 = state.rep[1];
        var rep2: u64 = state.rep[2];
        const wide_lit_end = if (out.len >= 16) out.len - 16 else 0;
        const fast_lit_end = @min(lit_end, wide_lit_end);
        const o = out.ptr;
        var n = nseq;
        while (true) {
            const llc = ll_table[ll_state];
            const mlc = ml_table[ml_state];
            const ofc = of_table[of_state];
            const of_bits: u32 = ofc.extra_bits;
            const ml_bits: u32 = mlc.extra_bits;
            const ll_bits: u32 = llc.extra_bits;
            var offset: u64 = undefined;
            var ml: usize = mlc.base;
            var ll: usize = llc.base;
            if (of_bits > 1) {
                offset = ofc.base + bits.readFast(of_bits) - 3;
                rep2 = rep1;
                rep1 = rep0;
                rep0 = offset;
                if (ml_bits > 0) ml += @intCast(bits.readFast(ml_bits));
                if (of_bits + ml_bits + ll_bits >= 31) _ = bits.reload();
                if (ll_bits > 0) ll += @intCast(bits.readFast(ll_bits));
            } else if (of_bits == 0) {
                if (ml_bits > 0) ml += @intCast(bits.readFast(ml_bits));
                if (ml_bits + ll_bits >= 31) _ = bits.reload();
                if (ll_bits > 0) ll += @intCast(bits.readFast(ll_bits));
                const ll0 = ll == 0;
                offset = if (ll0) rep1 else rep0;
                rep1 = if (ll0) rep0 else rep1;
                rep0 = offset;
            } else {
                const of_value: u64 = ofc.base + bits.readFast(1);
                if (ml_bits > 0) ml += @intCast(bits.readFast(ml_bits));
                if (of_bits + ml_bits + ll_bits >= 31) _ = bits.reload();
                if (ll_bits > 0) ll += @intCast(bits.readFast(ll_bits));
                const index: u64 = of_value - 1 + @intFromBool(ll == 0);
                if (index == 0) {
                    offset = rep0;
                } else {
                    offset = switch (index) {
                        1 => rep1,
                        2 => rep2,
                        else => rep0 -% 1,
                    };
                    if (offset == 0) offset = std.math.maxInt(u64);
                    if (index != 1) rep2 = rep1;
                    rep1 = rep0;
                    rep0 = offset;
                }
            }
            n -= 1;
            if (n != 0) {
                var z = bits.container << @as(u6, @truncate(bits.consumed));
                const nl: u32 = llc.nb_bits;
                const nm: u32 = mlc.nb_bits;
                const no: u32 = ofc.nb_bits;
                ll_state = llc.next_state + @as(usize, @intCast((z >> 1) >> @as(u6, @intCast(63 - nl))));
                z <<= @as(u6, @intCast(nl));
                ml_state = mlc.next_state + @as(usize, @intCast((z >> 1) >> @as(u6, @intCast(63 - nm))));
                z <<= @as(u6, @intCast(nm));
                of_state = ofc.next_state + @as(usize, @intCast((z >> 1) >> @as(u6, @intCast(63 - no))));
                bits.consumed += nl + nm + no;
                _ = bits.reload();
            }
            const match_at = op + ll;
            if (lp + ll <= fast_lit_end and op + ml + SLACK <= lp and offset -% 1 < match_at - lowest) {
                copyLiterals(o + op, o + lp, ll);
                copyMatch(o + match_at, @intCast(offset), ml);
            } else if (has_ext and history.ext_wide and lp + ll <= lit_end and op + ml + SLACK <= lp and lp + ll <= wide_lit_end and
                offset > match_at - lowest and offset - (match_at - lowest) <= history.ext.len and
                offset - (match_at - lowest) >= ml)
            {
                copyLiterals(o + op, o + lp, ll);
                const from = history.ext.ptr + history.ext.len - @as(usize, @intCast(offset - (match_at - lowest)));
                var i: usize = 0;
                while (i < ml) : (i += 16) copy16(o + match_at + i, from + i);
            } else if (overflow) {
                try checkVirtual(op, lp, ll, ml, offset, history, placed);
            } else {
                execExact(out, op, lp, ll, ml, offset, history, lit_end, placed.room_error) catch |e| {
                    if (e != error.OutputLimitExceeded) return e;
                    overflow = true;
                    try checkVirtual(op, lp, ll, ml, offset, history, placed);
                };
            }
            op = match_at + ml;
            lp += ll;
            if (n == 0) break;
        }
        state.rep = .{ @truncate(rep0), @truncate(rep1), @truncate(rep2) };
        if (!bits.ended()) return error.BadSequences;
        if (overflow) return error.OutputLimitExceeded;
    }
    if (virtual) return error.OutputLimitExceeded;
    const rest = lit_end - lp;
    if (op != lp) @memmove(out[op..][0..rest], out[lp..][0..rest]);
    return op + rest;
}

fn checkVirtual(op: usize, lp: usize, ll: usize, ml: usize, offset: u64, history: History, placed: Placed) Error!void {
    @branchHint(.cold);
    if (ll > placed.end - lp) return error.BadSequences;
    const full_lp = placed.full_lit + (lp - placed.lit);
    if (op > full_lp or ml > full_lp - op) return error.BadBlock;
    if (offset == 0 or offset > op + ll - history.lowest + history.ext.len) return error.BadOffset;
}

fn execExact(out: []u8, op: usize, lp: usize, ll: usize, ml: usize, offset: u64, history: History, lit_end: usize, room_error: Error) Error!void {
    @branchHint(.cold);
    if (ll > lit_end - lp) return error.BadSequences;
    if (ml > lp - op) return room_error;
    @memmove(out[op..][0..ll], out[lp..][0..ll]);
    const at = op + ll;
    const near = at - history.lowest;
    if (offset == 0 or offset > near + history.ext.len) return error.BadOffset;
    var done: usize = 0;
    if (offset > near) {
        const back: usize = @intCast(offset - near);
        const n = @min(back, ml);
        @memcpy(out[at..][0..n], history.ext[history.ext.len - back ..][0..n]);
        done = n;
        if (done == ml) return;
        copyPeriodic(out, at + done, history.lowest, ml - done);
        return;
    }
    copyPeriodic(out, at, at - @as(usize, @intCast(offset)), ml);
}

fn copyPeriodic(out: []u8, at: usize, from: usize, len: usize) void {
    const period = at - from;
    var done: usize = 0;
    while (done < len) {
        const n = @min(done + period, len - done);
        @memcpy(out[at + done ..][0..n], out[from..][0..n]);
        done += n;
    }
}

inline fn copy16(dst: [*]u8, src: [*]const u8) void {
    const v: @Vector(16, u8) = src[0..16].*;
    dst[0..16].* = v;
}

inline fn copy8(dst: [*]u8, src: [*]const u8) void {
    const v: u64 = @bitCast(src[0..8].*);
    dst[0..8].* = @bitCast(v);
}

inline fn copyLiterals(dst: [*]u8, src: [*]const u8, len: usize) void {
    copy16(dst, src);
    var i: usize = 16;
    while (i < len) : (i += 16) copy16(dst + i, src + i);
}

fn patternMask(comptime offset: usize) @Vector(16, i32) {
    var mask: [16]i32 = undefined;
    for (0..16) |j| mask[j] = @intCast(j % offset);
    return mask;
}

inline fn copyMatch(dst: [*]u8, offset: usize, len: usize) void {
    if (offset >= 16) {
        const from: [*]const u8 = dst - offset;
        var i: usize = 0;
        while (i < len) : (i += 16) copy16(dst + i, from + i);
        return;
    }
    switch (offset) {
        inline 1...15 => |o| {
            const head: @Vector(16, u8) = (dst - o)[0..16].*;
            const pattern = @shuffle(u8, head, undefined, patternMask(o));
            const step = 16 - 16 % o;
            var i: usize = 0;
            while (i < len) : (i += step) (dst + i)[0..16].* = pattern;
        },
        else => unreachable,
    }
}

noinline fn verifyBlock(tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, block_max: u32) Error!usize {
    @branchHint(.cold);
    const head = src[0..@min(src.len, 5)];
    const section = try literalsLength(head, src.len);
    const lits = try literalsHeader(head, head.len);
    if (lits.size <= out.len - pos) return error.OutputLimitExceeded;
    const body = src[lits.header..section];
    if (lits.kind >= 2) {
        if (lits.four and lits.size < 6) return error.BadLiterals;
        var stream = body;
        if (lits.kind == 2) {
            if (body.len == 0) return error.BadHuffman;
            var weights: [256]u8 = undefined;
            var count: u32 = undefined;
            const w = entropy.readWeights(&weights, &count, body) catch return error.BadHuffman;
            if (w.header >= body.len) return error.BadHuffman;
            state.huf = if (lits.four and entropy.preferX2(lits.size, lits.compressed))
                entropy.buildX2(&tables.huf, &weights, count, w.table_log, &w.rank)
            else
                entropy.buildX1(&tables.huf, &weights, count, w.table_log, &w.rank);
            stream = body[w.header..];
        }
        const table = state.huf orelse return error.BadHuffman;
        const checked = if (lits.four) entropy.verify4(&tables.huf, table, lits.size, stream) else entropy.verify1(&tables.huf, table, lits.size, stream);
        checked catch return error.BadHuffman;
    }
    const placed: Placed = .{ .lit = out.len, .end = out.len + lits.size, .full_lit = pos + block_max - lits.size, .room_error = error.OutputLimitExceeded };
    return sequences(false, true, tables, state, src[section..], out, pos, history, placed);
}
