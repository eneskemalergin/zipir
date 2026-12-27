//! zstd frame and block decoding (RFC 8878, section 3), following libzstd 1.5.7 (BSD; notice in `NOTICE`). A block
//! decodes into `out[pos..]` with the history `History.ext` followed by `out[History.lowest..pos]`; a ring decoder puts
//! the bytes before its wrap point in `ext`, and a match reaching them takes the exact path. Literals are first placed
//! at the end of the block's room (`pos` plus the block maximum, or `out.len`), so the write position never passes the
//! next unread one, and the fast copies run while a sequence and `SLACK` bytes of over-copy fit before it. Up to
//! `BESIDE_MAX` literals stay in `Tables.lits` instead, which leaves room for the last sequences of a short block too;
//! a block that fails that way runs again the first way, to find the error that comes first. `out` past the returned
//! position is unspecified. A block's damage is reported before an output limit it also passes: once the output has no
//! room, literals are checked without being stored and sequences without being run, and `OutputLimitExceeded` comes
//! last. Copies store through volatile vectors, because a compiler turns plain loops of them into wider ones behind a
//! check for overlap, and nearly every copy is short.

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
const WINDOW_LOG_MAX = 31;
pub const SLACK = 32;
const LONG = 512;
const BESIDE_MAX = 8192 - SLACK;

pub const Tables = struct {
    ll: [1 << entropy.LL_MAX_LOG]Seq = undefined,
    ml: [1 << entropy.ML_MAX_LOG]Seq = undefined,
    of: [1 << entropy.OF_MAX_LOG]Seq = undefined,
    huf: entropy.Huffman = undefined,
    lits: [BESIDE_MAX + SLACK]u8 = undefined,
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

const DICTIONARY_LEN = [4]u8{ 0, 1, 2, 4 };

pub fn headerLen(fhd: u8) usize {
    return 5 + @as(usize, @intFromBool(fhd & 0x20 == 0)) + DICTIONARY_LEN[fhd & 3] + contentLen(fhd);
}

fn contentLen(fhd: u8) usize {
    return if (fhd >> 6 == 0) @intFromBool(fhd & 0x20 != 0) else @as(usize, 1) << @intCast(fhd >> 6);
}

pub fn frameHeader(src: []const u8) Error!Frame {
    if (src.len < 5) return error.Truncated;
    const fhd = src[4];
    if (fhd & 0x08 != 0) return error.BadHeader;
    const single = fhd & 0x20 != 0;
    const did_len = DICTIONARY_LEN[fhd & 3];
    const fcs_len = contentLen(fhd);
    const len = headerLen(fhd);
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

pub const History = struct {
    lowest: usize,
    ext: []const u8 = &.{},

    inline fn reaches(self: History, back: u64, len: usize) bool {
        return back >= len and back <= self.ext.len;
    }
};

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
                if (src.len - ip < block.size) return cutBlock(tables, &state, src[ip..], block.size, frame.block_max);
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

fn decodeBlock(tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, block_max: u32) Error!usize {
    const head = src[0..@min(src.len, 5)];
    const section = try literalsLength(head, src.len);
    const placed = try decodeLiterals(tables, state, head, src[0..section], out, pos, history, block_max);
    return decodeSequences(tables, state, src[section..], out, pos, history, placed);
}

const Placed = struct { lit: usize, end: usize, full_lit: usize, room_error: Error, beside: bool = false };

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

pub noinline fn decodeLiterals(tables: *Tables, state: *Entropy, head: []const u8, section: []const u8, out: []u8, pos: usize, history: History, block_max: u32) Error!Placed {
    const lits = try literalsHeader(head, head.len);
    if (lits.size > block_max) return error.BadLiterals;
    const full = pos + block_max <= out.len;
    const end = if (full) pos + block_max else out.len;
    const room_error: Error = if (full) error.BadBlock else error.OutputLimitExceeded;
    if (lits.size > end - pos) return room_error;
    const lit = end - lits.size;
    const body = section[lits.header..];
    const beside = history.ext.len == 0 and lits.size <= BESIDE_MAX;
    const target = if (beside) tables.lits[0..lits.size] else out[lit..end];
    switch (lits.kind) {
        0 => @memcpy(target, body),
        1 => copy.dist1Broadcast32(target, body[0]),
        else => {
            const stream = try literalStream(tables, state, lits, body);
            const table = state.huf.?;
            if (lits.four) {
                entropy.decode4(&tables.huf, table, target, stream) catch return error.BadHuffman;
            } else {
                entropy.decode1(&tables.huf, table, target, stream) catch return error.BadHuffman;
            }
        },
    }
    return .{ .lit = lit, .end = end, .full_lit = pos + block_max - lits.size, .room_error = room_error, .beside = beside };
}

fn literalStream(tables: *Tables, state: *Entropy, lits: Literals, body: []const u8) Error![]const u8 {
    if (lits.four and lits.size < 6) return error.BadLiterals;
    if (lits.kind == 3) return if (state.huf == null) error.BadHuffman else body;
    var weights: [256]u8 = undefined;
    var count: u32 = undefined;
    const w = entropy.readWeights(&weights, &count, body) catch return error.BadHuffman;
    state.huf = entropy.buildHuffman(&tables.huf, &weights, count, w, lits.four and entropy.preferX2(lits.size, lits.compressed));
    return body[w.header..];
}

pub noinline fn decodeSequences(tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, placed: Placed) Error!usize {
    if (placed.beside) {
        const rep = state.rep;
        return sequences(.beside, tables, state, src, out, pos, history, placed) catch {
            @branchHint(.cold);
            state.rep = rep;
            @memcpy(out[placed.lit..placed.end], tables.lits[0 .. placed.end - placed.lit]);
            return sequences(.ahead, tables, state, src, out, pos, history, placed);
        };
    }
    if (history.ext.len == 0) return sequences(.ahead, tables, state, src, out, pos, history, placed);
    return sequences(.ahead_ext, tables, state, src, out, pos, history, placed);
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
            var norm: [64]i16 = undefined;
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
        .predefined => entropy.predefinedTable(kind).ptr,
    };
}

fn ownTables(tables: *Tables, state: *Entropy) void {
    inline for (comptime std.enums.values(entropy.Kind)) |kind| {
        const source = &@field(state, @tagName(kind));
        if (source.* == .predefined) {
            const given = entropy.predefinedTable(kind);
            @memcpy(@field(tables, @tagName(kind))[0..given.len], given);
            source.* = .own;
        }
    }
}

noinline fn sequenceSlowly(out: []u8, op: usize, lp: usize, ll: usize, ml: usize, offset: u64, history: History, placed: Placed, overflow: *bool) Error!void {
    if (overflow.*) return checkVirtual(op, lp, ll, ml, offset, history, placed);
    execExact(out, op, lp, ll, ml, offset, history, placed.end, placed.room_error) catch |e| {
        if (e != error.OutputLimitExceeded) return e;
        overflow.* = true;
        try checkVirtual(op, lp, ll, ml, offset, history, placed);
    };
}

noinline fn sequenceBeside(out: []u8, op: usize, lits: []const u8, ll: usize, ml: usize, offset: u64, lowest: usize) Error!void {
    const match_at = op + ll;
    if (ll > lits.len or match_at + ml > out.len or offset -% 1 >= match_at - lowest) return error.BadSequences;
    const to = out.ptr + match_at;
    const back: usize = @intCast(offset);
    copyExact(out.ptr + op, lits.ptr, ll);
    if (ml > 32) return copyPeriodic(to, back, ml);
    if (back >= 8) return copyExact(to, to - back, ml);
    for (0..ml) |i| storeByte(to + i, (to + i - back)[0]);
}

const Mode = enum { ahead, ahead_ext, beside, virtual };

inline fn bytesAt(address: u64) [*]u8 {
    return @ptrFromInt(@as(usize, @intCast(address)));
}

fn sequences(comptime mode: Mode, tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, placed: Placed) Error!usize {
    const beside = mode == .beside;
    const base: u64 = if (out.len == 0) 1 else @intFromPtr(out.ptr);
    const lowest = base + history.lowest;
    const lit_start: u64 = if (beside) @intFromPtr(&tables.lits) else base + placed.lit;
    const lit_end = lit_start + (placed.end - placed.lit);
    var op = base + pos;
    var lp = lit_start;
    var overflow = mode == .virtual;
    var nseq: u32 = undefined;
    const header = try sequencesHeader(tables, state, src, &nseq);
    if (nseq != 0) {
        state.seq_ready = true;
        var bits = entropy.BackwardBits.init(src[header..]) catch return error.BadSequences;
        if (!beside) ownTables(tables, state);
        const ll_table = if (beside) tablePtr(.ll, tables, state.ll) else &tables.ll;
        const ml_table = if (beside) tablePtr(.ml, tables, state.ml) else &tables.ml;
        const of_table = if (beside) tablePtr(.of, tables, state.of) else &tables.of;
        var ll_state: usize = @intCast(bits.read(state.ll_log));
        _ = bits.reload();
        var of_state: usize = @intCast(bits.read(state.of_log));
        _ = bits.reload();
        var ml_state: usize = @intCast(bits.read(state.ml_log));
        _ = bits.reload();
        var rep0: u64 = state.rep[0];
        var rep1: u64 = state.rep[1];
        var rep2: u64 = state.rep[2];
        const fast_lit_end = if (beside) lit_end else @min(lit_end, base + (out.len -| 16));
        const fast_end = base + (@min(out.len, placed.end + SLACK) -| SLACK);
        const from = bits.bytes.ptr;
        var n = nseq;
        while (true) {
            const l: u64 = @bitCast(ll_table[ll_state]);
            const m: u64 = @bitCast(ml_table[ml_state]);
            const f: u64 = @bitCast(of_table[of_state]);
            const sum = l + m + f;
            const total = (sum & 0xff) + (sum >> 8 & 0xff);
            var ll: usize = @intCast(l >> 32);
            var ml: usize = @intCast(m >> 32);
            var offset: u64 = f >> 32;
            n -= 1;
            if (n != 0 and bits.ptr >= 7 and total <= 56) {
                const word = bits.container << @truncate(bits.consumed) >> 1 >> @truncate(63 - total);
                const used = bits.consumed + @as(u32, @intCast(total));
                bits.ptr -= used >> 3;
                bits.consumed = used & 7;
                bits.container = std.mem.readInt(u64, from[bits.ptr..][0..8], .little);
                const past_of = word >> @truncate(f);
                of_state = (f >> 16 & 0xffff) + (word ^ past_of << @truncate(f));
                const past_ml = past_of >> @truncate(m);
                ml_state = (m >> 16 & 0xffff) + (past_of ^ past_ml << @truncate(m));
                const past_ll = past_ml >> @truncate(l);
                ll_state = (l >> 16 & 0xffff) + (past_ml ^ past_ll << @truncate(l));
                const with_ml = past_ll >> @truncate(l >> 8);
                ll += @intCast(past_ll ^ with_ml << @truncate(l >> 8));
                const with_of = with_ml >> @truncate(m >> 8);
                ml += @intCast(with_ml ^ with_of << @truncate(m >> 8));
                offset += with_of;
            } else {
                const of_bits: u32 = @intCast(f >> 8 & 0xff);
                const ml_bits: u32 = @intCast(m >> 8 & 0xff);
                const ll_bits: u32 = @intCast(l >> 8 & 0xff);
                if (of_bits != 0) offset += bits.readFast(of_bits);
                if (ml_bits != 0) ml += @intCast(bits.readFast(ml_bits));
                if (of_bits + ml_bits + ll_bits >= 31) _ = bits.reload();
                if (ll_bits != 0) ll += @intCast(bits.readFast(ll_bits));
                if (n != 0) {
                    var z = bits.container << @truncate(bits.consumed);
                    ll_state = @intCast((l >> 16 & 0xffff) + (z >> 1 >> @truncate(63 - (l & 0xff))));
                    z <<= @truncate(l);
                    ml_state = @intCast((m >> 16 & 0xffff) + (z >> 1 >> @truncate(63 - (m & 0xff))));
                    z <<= @truncate(m);
                    of_state = @intCast((f >> 16 & 0xffff) + (z >> 1 >> @truncate(63 - (f & 0xff))));
                    bits.consumed += @intCast((l & 0xff) + (m & 0xff) + (f & 0xff));
                    _ = bits.reload();
                }
            }
            if (f & 0xfe00 != 0) {
                rep2 = rep1;
                rep1 = rep0;
                rep0 = offset;
            } else if (f & 0x100 == 0) {
                const ll0 = ll == 0;
                offset = if (ll0) rep1 else rep0;
                rep1 = if (ll0) rep0 else rep1;
                rep0 = offset;
            } else {
                const index = offset - 1 + @intFromBool(ll == 0);
                offset = switch (index) {
                    1 => rep1,
                    2 => rep2,
                    else => rep0 -% 1,
                };
                if (index != 1) rep2 = rep1;
                rep1 = rep0;
                rep0 = offset;
            }
            const match_at = op + ll;
            const fits = if (beside) match_at + ml <= fast_end else op + ml + SLACK <= lp;
            if (lp + ll <= fast_lit_end and fits and offset -% 1 < match_at - lowest) {
                copyFrom(bytesAt(op), bytesAt(lp), ll);
                copyMatch(bytesAt(match_at), @intCast(offset), ml);
            } else if (mode == .ahead_ext and lp + ll <= fast_lit_end and fits and history.reaches(offset -% (match_at - lowest), ml)) {
                copyFrom(bytesAt(op), bytesAt(lp), ll);
                copyFrom(bytesAt(match_at), history.ext.ptr + history.ext.len - @as(usize, @intCast(offset - (match_at - lowest))), ml);
            } else if (beside) {
                try sequenceBeside(out[0..placed.end], @intCast(op - base), bytesAt(lp)[0..@intCast(lit_end - lp)], ll, ml, offset, history.lowest);
            } else {
                try sequenceSlowly(out, @intCast(op - base), @intCast(lp - base), ll, ml, offset, history, placed, &overflow);
            }
            op = match_at + ml;
            lp += ll;
            if (n == 0) break;
        }
        state.rep = .{ @truncate(rep0), @truncate(rep1), @truncate(rep2) };
        if (!bits.ended()) return error.BadSequences;
        if (overflow) return error.OutputLimitExceeded;
    }
    if (mode == .virtual) return error.OutputLimitExceeded;
    const done: usize = @intCast(op - base);
    const rest = bytesAt(lp)[0..@intCast(lit_end - lp)];
    if (beside) {
        if (done + rest.len > placed.end) return error.BadSequences;
        @memcpy(out[done..][0..rest.len], rest);
    } else if (op != lp) @memmove(out[done..][0..rest.len], rest);
    return done + rest.len;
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
        copyPeriodic(out.ptr + at + done, near + done, ml - done);
        return;
    }
    copyPeriodic(out.ptr + at, @intCast(offset), ml);
}

noinline fn copyPeriodic(dst: [*]u8, offset: usize, len: usize) void {
    var done: usize = 0;
    while (done < len) {
        const n = @min(done + offset, len - done);
        @memcpy(dst[done..][0..n], (dst - offset)[0..n]);
        done += n;
    }
}

inline fn copy16(dst: [*]u8, src: [*]const u8) void {
    const v: @Vector(16, u8) = src[0..16].*;
    dst[0..16].* = v;
}

inline fn storeByte(dst: [*]u8, byte: u8) void {
    @as(*volatile u8, @ptrCast(dst)).* = byte;
}

inline fn copyExact(dst: [*]u8, src: [*]const u8, len: usize) void {
    var i: usize = 0;
    while (i + 8 <= len) : (i += 8) @as(*align(1) volatile u64, @ptrCast(dst + i)).* = @bitCast((src + i)[0..8].*);
    while (i < len) : (i += 1) storeByte(dst + i, src[i]);
}

inline fn copyFrom(dst: [*]u8, src: [*]const u8, len: usize) void {
    copy16(dst, src);
    var i: usize = 16;
    while (i < len) : (i += 16) {
        const to: *align(1) volatile @Vector(16, u8) = @ptrCast(dst + i);
        to.* = (src + i)[0..16].*;
    }
}

inline fn copyWide(dst: [*]u8, src: [*]const u8, len: usize) bool {
    copy16(dst, src);
    if (len <= 16) return true;
    if (len > LONG) return false;
    var i: usize = 16;
    while (true) {
        const to: *align(1) volatile [2]@Vector(16, u8) = @ptrCast(dst + i);
        to[0] = (src + i)[0..16].*;
        to[1] = (src + i)[16..32].*;
        i += 32;
        if (i >= len) return true;
    }
}

inline fn copyPattern(comptime offset: usize, dst: [*]u8, len: usize) bool {
    comptime var mask: [16]i32 = undefined;
    comptime for (0..16) |j| {
        mask[j] = j % offset;
    };
    const head: @Vector(16, u8) = (dst - offset)[0..16].*;
    const pattern = @shuffle(u8, head, undefined, mask);
    const step = 16 - 16 % offset;
    dst[0..16].* = pattern;
    if (len <= 16) return true;
    if (len > LONG) return false;
    var i: usize = step;
    while (i < len) : (i += step) {
        const to: *align(1) volatile @Vector(16, u8) = @ptrCast(dst + i);
        to.* = pattern;
    }
    return true;
}

inline fn copyMatch(dst: [*]u8, offset: usize, len: usize) void {
    const done = if (offset >= 16) copyWide(dst, dst - offset, len) else switch (offset) {
        inline 1...15 => |o| copyPattern(o, dst, len),
        else => unreachable,
    };
    if (!done) copyPeriodic(dst, offset, len);
}

noinline fn cutBlock(tables: *Tables, state: *Entropy, src: []const u8, size: usize, block_max: u32) Error {
    @branchHint(.cold);
    const head_len = @min(size, 5);
    if (src.len < head_len) return error.Truncated;
    const head = src[0..head_len];
    const section = literalsLength(head, size) catch |e| return e;
    if (src.len < section) return error.Truncated;
    const lits = literalsHeader(head, head_len) catch |e| return e;
    if (lits.size > block_max) return error.BadLiterals;
    if (lits.kind < 2) return error.Truncated;
    const stream = literalStream(tables, state, lits, src[lits.header..section]) catch |e| return e;
    verifyLiterals(tables, state, lits, stream) catch |e| return e;
    return error.Truncated;
}

fn verifyLiterals(tables: *Tables, state: *const Entropy, lits: Literals, stream: []const u8) Error!void {
    const table = state.huf.?;
    const checked = if (lits.four) entropy.verify4(&tables.huf, table, lits.size, stream) else entropy.verify1(&tables.huf, table, lits.size, stream);
    checked catch return error.BadHuffman;
}

noinline fn verifyBlock(tables: *Tables, state: *Entropy, src: []const u8, out: []u8, pos: usize, history: History, block_max: u32) Error!usize {
    @branchHint(.cold);
    const head = src[0..@min(src.len, 5)];
    const section = try literalsLength(head, src.len);
    const lits = try literalsHeader(head, head.len);
    if (lits.size <= out.len - pos) return error.OutputLimitExceeded;
    const body = src[lits.header..section];
    if (lits.kind >= 2) {
        try verifyLiterals(tables, state, lits, try literalStream(tables, state, lits, body));
    }
    const placed: Placed = .{ .lit = out.len, .end = out.len + lits.size, .full_lit = pos + block_max - lits.size, .room_error = error.OutputLimitExceeded };
    return sequences(.virtual, tables, state, src[section..], out, pos, history, placed);
}
