//! DEFLATE decoding (RFC 1951) into bounded output storage that pauses when full. The owner gives a `Session` its
//! tables and its storage, reads `storage[0..out_pos]`, then `rebase` keeps the unread bytes and 32 KiB of history
//! (`rebaseKeeping` any amount, such as none between independent BGZF blocks); bits, block state, and a match cut short
//! by full storage carry over to the next `run`, and new bytes are in the check when `run` returns. `runPast(seen)`,
//! once it has output past `seen`, returns `wait` rather than ask for more input: the `BitReader` goes back to its last
//! `mark`. Table entries, the table builder, and the decode loops follow libdeflate's decoder (MIT; its notice is in
//! `NOTICE`): an 11-bit literal/length root and an 8-bit distance root with subtables. Root entries of a dynamic table
//! may hold two symbols, the first a literal; output and errors stay the same. `pairsPay` gives a block such pairs when
//! its packed bytes, times the share of look-ups that would find one (a literal and a length count half), reach
//! `PAIRS_BUILD` bytes plus a `PAIRS_UPKEEP`th of the block. The packed bytes are `stream_size` where the owner knows
//! it, else the input at hand or an eighth of what the stream has decoded.

const std = @import("std");
const copy = @import("../kernel/copy.zig");
const loop = @import("../kernel/huff_loop.zig");
const codes = @import("codes.zig");
const encode = @import("encode.zig");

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

pub const DataError = error{ Truncated, BadHuffman, BadSymbol, BadDistance, BadStored, BadBlock, OutputLimitExceeded };

pub const DecodeError = DataError || error{ReadFailed};

const Kind = enum(u4) { invalid = 0, lit, eob, len, dist, long };

const Entry = packed struct(u32) {
    nbits: u8,
    kind: Kind,
    extra: u4 = 0,
    payload: u16,
};

const LIT_TABLEBITS = loop.LIT_TABLEBITS;
const DIST_TABLEBITS = loop.DIST_TABLEBITS;
const LIT_ENOUGH = 2342;
const DIST_ENOUGH = 402;

const LITERAL = loop.LITERAL;
const EXCEPTIONAL = loop.EXCEPTIONAL;
const SUBTABLE = loop.SUBTABLE;
const END_OF_BLOCK = loop.END_OF_BLOCK;
const RESERVED: u32 = 0x1000;
const UNUSED: u32 = EXCEPTIONAL | RESERVED;
const PAIR = loop.PAIR;

const LIT_RESULTS: [288]u32 = blk: {
    var r: [288]u32 = undefined;
    for (0..256) |s| r[s] = LITERAL | (@as(u32, s) << 16);
    r[256] = EXCEPTIONAL | END_OF_BLOCK;
    for (0..29) |k| r[257 + k] = (@as(u32, LEN_BASE[k]) << 16) | LEN_EXTRA[k];
    r[286] = UNUSED;
    r[287] = UNUSED;
    break :blk r;
};

const PAIRED_RESULTS: [288]u32 = blk: {
    var r = LIT_RESULTS;
    for (r[257..286]) |*result| result.* -= loop.MIN_LENGTH << 16;
    break :blk r;
};

const DIST_RESULTS: [32]u32 = blk: {
    var r: [32]u32 = undefined;
    for (0..30) |k| r[k] = (@as(u32, DIST_BASE[k]) << 16) | DIST_EXTRA[k];
    r[30] = UNUSED;
    r[31] = UNUSED;
    break :blk r;
};

const Huff = struct { lit: [*]const u32, dist: [*]const u32, lit_mask: u64 };

const FixedTables = struct {
    lit: [1 << 9]u32,
    dist: [1 << DIST_TABLEBITS]u32,
};

const FIXED_TABLES: FixedTables = fixedTables();

fn fixedTables() FixedTables {
    @setEvalBranchQuota(1000000);
    var tables: FixedTables = undefined;
    const lit_bits = buildTable(&tables.lit, &FIXED_LIT_LENS, &LIT_RESULTS, 9, true) catch |err|
        @compileError(@errorName(err));
    std.debug.assert(lit_bits == 9);
    _ = buildTable(&tables.dist, &FIXED_DIST_LENS, &DIST_RESULTS, DIST_TABLEBITS, false) catch |err|
        @compileError(@errorName(err));
    return tables;
}

const FIXED_HUFF: Huff = .{ .lit = &FIXED_TABLES.lit, .dist = &FIXED_TABLES.dist, .lit_mask = (1 << 9) - 1 };

pub const BitReader = struct {
    reader: *std.Io.Reader,
    src: []const u8 = &.{},
    i: usize = 0,
    bits: u64 = 0,
    nbits: u32 = 0,
    tossed: u64 = 0,
    hold: bool = false,
    held: bool = false,

    fn memcpy8Le(src: []const u8) u64 {
        var tmp: [8]u8 align(8) = undefined;
        @memcpy(&tmp, src[0..8]);
        return std.mem.readInt(u64, &tmp, .little);
    }

    pub fn refill(self: *BitReader, minimum: usize) !bool {
        if (self.hold and self.unread() < minimum) {
            self.held = true;
            return false;
        }
        self.putBack();
        self.reader.toss(self.i);
        self.tossed += self.i;
        self.i = 0;
        self.src = self.reader.peekGreedy(minimum) catch |err| switch (err) {
            error.EndOfStream => self.reader.buffer[self.reader.seek..self.reader.end],
            error.ReadFailed => return error.ReadFailed,
        };
        return self.src.len >= minimum;
    }

    pub fn release(self: *BitReader) void {
        self.putBack();
        self.reader.toss(self.i);
        self.tossed += self.i;
        self.i = 0;
        self.src = &.{};
    }

    pub fn consumed(self: *const BitReader) u64 {
        return self.tossed + self.i - self.nbits / 8;
    }

    pub inline fn mark(self: *BitReader, hold: bool) BitReader {
        self.hold = hold;
        return if (hold) self.* else undefined;
    }

    pub fn back(self: *BitReader, to: BitReader) bool {
        if (!self.held) return false;
        self.reader.seek -= @intCast(self.tossed - to.tossed);
        self.* = to;
        return true;
    }

    fn unread(self: *const BitReader) usize {
        return self.src.len - self.i + self.nbits / 8;
    }

    fn more(self: *BitReader) !bool {
        return self.refill(self.unread() + 1);
    }

    fn need(self: *BitReader, n: u32) !void {
        while (self.nbits < n) {
            self.load();
            if (self.nbits < n and !try self.more()) return error.Truncated;
        }
    }

    fn load(self: *BitReader) void {
        if (self.src.len - self.i >= 8 and self.nbits <= 56) {
            const take: u32 = (64 - self.nbits) / 8;
            const word = memcpy8Le(self.src[self.i..]);
            const mask = if (take == 8) ~@as(u64, 0) else (@as(u64, 1) << @intCast(take * 8)) - 1;
            self.bits |= (word & mask) << @intCast(self.nbits);
            self.nbits += take * 8;
            self.i += take;
            return;
        }
        while (self.nbits <= 56 and self.i < self.src.len) : (self.i += 1) {
            self.bits |= @as(u64, self.src[self.i]) << @intCast(self.nbits);
            self.nbits += 8;
        }
    }

    pub fn get(self: *BitReader, n: u32) !u32 {
        try self.need(n);
        const mask = (@as(u64, 1) << @intCast(n)) - 1;
        const v: u32 = @truncate(self.bits & mask);
        self.bits >>= @intCast(n);
        self.nbits -= n;
        return v;
    }

    fn consume(self: *BitReader, n: u32) void {
        self.bits >>= @intCast(n);
        self.nbits -= n;
    }

    pub fn alignByte(self: *BitReader) void {
        const drop = self.nbits % 8;
        if (drop == 0) return;
        self.bits >>= @intCast(drop);
        self.nbits -= drop;
    }

    fn putBack(self: *BitReader) void {
        const extra: usize = self.nbits / 8;
        std.debug.assert(extra <= self.i);
        self.i -= extra;
        self.nbits = self.nbits % 8;
        if (self.nbits == 0) {
            self.bits = 0;
        } else {
            self.bits &= (@as(u64, 1) << @intCast(self.nbits)) - 1;
        }
    }

    pub fn getBytes(self: *BitReader, n: usize) ![]const u8 {
        self.putBack();
        self.alignByte();
        if (n > self.src.len - self.i and !try self.refill(n)) return error.Truncated;
        const s = self.src[self.i .. self.i + n];
        self.i += n;
        return s;
    }
};

const BATCH = 131072;

pub const FAST_ROOM = loop.ROOM;

const FAST_READ = loop.READ;

const TAIL_RUN = 16;

const PAIRS_BUILD = 800;
const PAIRS_UPKEEP = 16;
const PAIRS_BLOCK = 16384;

const RUN_SLACK = 144;

const REVERSED: [1 << LIT_TABLEBITS]u16 = blk: {
    @setEvalBranchQuota(100000);
    var r: [1 << LIT_TABLEBITS]u16 = undefined;
    for (&r, 0..) |*e, i| e.* = @bitReverse(@as(u16, i)) >> (16 - LIT_TABLEBITS);
    break :blk r;
};

fn pairsPay(counts: *const [16]u32, lens: []const u4, input: usize) bool {
    const bytes: u64 = @min(input, PAIRS_BLOCK);
    const needed = PAIRS_BUILD + bytes / PAIRS_UPKEEP;
    if (bytes < needed) return false;
    var literals = counts.*;
    literals[lens[256]] -= 1;
    var lengths: [16]u32 = @splat(0);
    for (lens[257..]) |len| lengths[len] += 1;
    for (&literals, lengths) |*count, others| count.* -= others;
    var share: u64 = 0;
    var seconds: u64 = 0;
    for (1..LIT_TABLEBITS) |len| {
        const rest: u5 = @intCast(LIT_TABLEBITS - len);
        seconds += (2 * literals[len] + lengths[len]) << rest;
        share += (literals[rest] << @intCast(len)) * seconds;
    }
    return share * bytes >= needed << (2 * LIT_TABLEBITS + 1);
}

pub const Tables = struct {
    lit: [LIT_ENOUGH]u32,
    dist: [DIST_ENOUGH]u32,
    lit_bits: u32,
};

pub const Decoder = struct {
    tables: Tables = undefined,
    buffer: [WINDOW + BATCH]u8 = undefined,
};

comptime {
    std.debug.assert(@sizeOf(Decoder) == 174820);
}

pub const Stop = enum { end, full, wait };

const Block = enum { header, stored, fixed, dynamic, end };

pub fn Session(comptime Check: type) type {
    return SessionWith(Check, pairsPay);
}

fn SessionWith(comptime Check: type, comptime pays: fn (*const [16]u32, []const u4, usize) bool) type {
    return struct {
        const Self = @This();

        tables: *Tables,
        storage: []u8,
        br: *BitReader = undefined,
        check: *Check = undefined,
        out: []u8 = &.{},
        out_pos: usize = 0,
        base: u64 = 0,
        check_pos: usize = 0,
        stream_start: u64 = 0,
        max_output_bytes: u64,
        max_stream_bytes: u64 = std.math.maxInt(u64),
        block: Block = .end,
        final: bool = false,
        stream_size: u32 = 0,
        paired: bool = false,
        lit_lens: [128]u4 = undefined,
        stored_left: usize = 0,
        match_distance: usize = 0,
        match_left: usize = 0,

        pub fn begin(self: *Self, br: *BitReader, check: *Check) void {
            br.hold = false;
            self.br = br;
            self.check = check;
            self.stream_start = self.position();
            self.check_pos = self.out_pos;
            self.block = .header;
            self.final = false;
            self.match_left = 0;
            self.limit();
        }

        pub fn run(self: *Self) DecodeError!Stop {
            return self.runPast(std.math.maxInt(usize));
        }

        pub fn runPast(self: *Self, seen: usize) DecodeError!Stop {
            defer self.catchup();
            const stop = try self.decode(seen);
            if (stop != .end) self.br.putBack();
            return stop;
        }

        pub fn rebase(self: *Self, keep_from: usize) usize {
            return self.rebaseKeeping(keep_from, WINDOW);
        }

        pub fn rebaseKeeping(self: *Self, keep_from: usize, history: usize) usize {
            const from = @min(keep_from, self.out_pos -| history);
            if (from != 0) {
                const kept = self.out_pos - from;
                @memmove(self.storage[0..kept], self.storage[from..self.out_pos]);
                self.base += from;
                self.out_pos = kept;
                self.check_pos -= from;
            }
            self.limit();
            return from;
        }

        pub fn position(self: *const Self) u64 {
            return self.base + self.out_pos;
        }

        fn limit(self: *Self) void {
            const at = self.position();
            const allowed = @min(self.max_output_bytes - at, (self.stream_start +| self.max_stream_bytes) - at);
            const room = self.storage.len - self.out_pos;
            self.out = self.storage[0 .. self.out_pos + @as(usize, @intCast(@min(room, allowed)))];
        }

        fn full(self: *const Self) DecodeError!Stop {
            if (self.out.len < self.storage.len) return error.OutputLimitExceeded;
            return .full;
        }

        fn decode(self: *Self, seen: usize) DecodeError!Stop {
            const br = self.br;
            if (self.match_left != 0 and !self.copyMatch()) return self.full();
            while (true) switch (self.block) {
                .header => {
                    if (self.final) {
                        self.block = .end;
                        return .end;
                    }
                    const at = br.mark(self.out_pos > seen);
                    self.openBlock() catch |err| {
                        if (!br.back(at)) return err;
                        self.final = false;
                        return .wait;
                    };
                },
                .stored => {
                    while (self.stored_left != 0) {
                        if (br.i == br.src.len) {
                            const at = br.mark(self.out_pos > seen);
                            if (!try br.refill(1)) return if (br.back(at)) .wait else error.Truncated;
                        }
                        if (self.out_pos == self.out.len) return self.full();
                        const n = @min(self.stored_left, br.src.len - br.i, self.out.len - self.out_pos);
                        self.put(try br.getBytes(n));
                        self.stored_left -= n;
                    }
                    self.block = .header;
                },
                .fixed => switch (try decodeHuff(self, FIXED_HUFF, false, seen)) {
                    .end => self.block = .header,
                    .full => return self.full(),
                    .wait => return .wait,
                },
                .dynamic => {
                    const h: Huff = .{ .lit = &self.tables.lit, .dist = &self.tables.dist, .lit_mask = (@as(u64, 1) << @intCast(self.tables.lit_bits)) - 1 };
                    const stop = if (self.paired)
                        try @call(.never_inline, decodeHuff, .{ self, h, true, seen })
                    else
                        try decodeHuff(self, h, false, seen);
                    switch (stop) {
                        .end => self.block = .header,
                        .full => return self.full(),
                        .wait => return .wait,
                    }
                },
                .end => return .end,
            };
        }

        fn openBlock(self: *Self) DecodeError!void {
            const br = self.br;
            self.final = try br.get(1) != 0;
            switch (try br.get(2)) {
                0 => {
                    br.alignByte();
                    const len = try br.get(16);
                    const nlen = try br.get(16);
                    if (len != (~nlen & 0xffff)) return error.BadStored;
                    self.stored_left = len;
                    self.block = .stored;
                },
                1 => self.block = .fixed,
                2 => {
                    try self.readTables();
                    self.block = .dynamic;
                },
                else => return error.BadBlock,
            }
        }

        fn readTables(self: *Self) DecodeError!void {
            const br = self.br;
            const counts = try br.get(14);
            const hlit = (counts & 31) + 257;
            const hdist = ((counts >> 5) & 31) + 1;
            const hclen = (counts >> 10) + 4;
            if (hlit > 286 or hdist > 30) return error.BadHuffman;
            var clens: [19]u4 = @splat(0);
            try br.need(3 * hclen);
            var packed_lens = br.bits;
            for (CLEN_ORDER[0..hclen]) |symbol| {
                clens[symbol] = @intCast(packed_lens & 7);
                packed_lens >>= 3;
            }
            br.consume(3 * hclen);
            var clen_first: [1 << 7]Entry = undefined;
            try fillFirst(clen_first[0..], 7, clens[0..19]);
            var lens: [318 + RUN_SLACK]u4 = undefined;
            const total_lens: usize = hlit + hdist;
            try readDynLens(br, clen_first[0..], lens[0..total_lens]);
            if (lens[256] == 0) return error.BadHuffman;
            const decoded: usize = @intCast(@min(self.position() - self.stream_start, 8 * PAIRS_BLOCK));
            const input = if (self.stream_size != 0) self.stream_size else @max(br.src.len - br.i, decoded / 8);
            const lit = &self.tables.lit;
            const lit_lens = lens[0..hlit];
            const counted = countLens(lit_lens);
            self.paired = pays(&counted.all, lit_lens, input);
            if (self.paired) {
                self.lit_lens = lens[0..128].*;
                self.tables.lit_bits = try @call(.never_inline, fillTable, .{
                    lit, lit_lens, &counted, &PAIRED_RESULTS, LIT_TABLEBITS, true, true,
                });
            } else {
                self.tables.lit_bits = try fillTable(lit, lit_lens, &counted, &LIT_RESULTS, LIT_TABLEBITS, true, false);
            }
            _ = try buildTable(&self.tables.dist, lens[hlit..total_lens], &DIST_RESULTS, DIST_TABLEBITS, false);
        }

        fn catchup(self: *Self) void {
            if (self.check_pos >= self.out_pos) return;
            self.check.update(self.out[self.check_pos..self.out_pos]);
            self.check_pos = self.out_pos;
        }

        fn put(self: *Self, bytes: []const u8) void {
            const dest = self.out[self.out_pos..][0..bytes.len];
            if (comptime @hasDecl(Check, "copyUpdate")) {
                self.catchup();
                self.check.copyUpdate(bytes, dest);
                self.out_pos += bytes.len;
                self.check_pos = self.out_pos;
            } else {
                @memcpy(dest, bytes);
                self.out_pos += bytes.len;
            }
        }

        fn startMatch(self: *Self, distance: usize, length: usize) DecodeError!bool {
            if (distance == 0 or distance > WINDOW or distance > self.position() - self.stream_start) return error.BadDistance;
            self.match_distance = distance;
            self.match_left = length;
            return self.copyMatch();
        }

        fn copyMatch(self: *Self) bool {
            const n = @min(self.match_left, self.out.len - self.out_pos);
            if (self.match_distance == 1) {
                copy.dist1Broadcast32(self.out[self.out_pos..][0..n], self.out[self.out_pos - 1]);
            } else {
                copy.matchVec16(self.out, self.out_pos, self.match_distance, n);
            }
            self.out_pos += n;
            self.match_left -= n;
            return self.match_left == 0;
        }
    };
}

fn fillFirst(table: []Entry, width: u4, lens: []const u4) !void {
    const table_len: usize = @as(usize, 1) << width;
    if (table.len != table_len) return error.BadHuffman;
    @memset(table, .{ .nbits = 0, .kind = .invalid, .payload = 0 });
    var assigned: [288]u16 = undefined;
    try buildCodes(lens, assigned[0..lens.len], .codes);
    const mask: u16 = @intCast(table_len - 1);
    for (lens, 0..) |len, s| {
        if (len == 0) continue;
        const rev = bitReverse(assigned[s], len);
        if (len <= width) {
            const entry = Entry{ .nbits = len, .kind = .lit, .payload = @intCast(s) };
            const step: usize = @as(usize, 1) << len;
            var i: usize = rev;
            while (i < table_len) : (i += step) {
                const old = table[i];
                if (old.kind != .invalid and (old.kind != entry.kind or old.nbits != entry.nbits or old.payload != entry.payload)) {
                    return error.BadHuffman;
                }
                table[i] = entry;
            }
        } else {
            const idx: usize = rev & mask;
            const old = table[idx];
            if (old.kind != .invalid and old.kind != .long) return error.BadHuffman;
            table[idx] = .{ .nbits = width, .kind = .long, .payload = 0 };
        }
    }
}

fn Codes(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        list: [capacity]u32 = undefined,
        count: u16 = 0,
        starts: [LIT_TABLEBITS + 2]u16 = @splat(0),

        inline fn add(self: *Self, code: u32) void {
            self.list[self.count] = code;
            self.count += 1;
        }

        inline fn of(self: *const Self, len: u32) []const u32 {
            return self.list[self.starts[len]..self.starts[len + 1]];
        }
    };
}

const Pairs = struct {
    const CODE = (1 << LIT_TABLEBITS) - 1;

    literals: Codes(256) = .{},
    lengths: Codes(29) = .{},

    inline fn add(self: *Pairs, reversed: u32, result: u32) void {
        if (result & LITERAL != 0) {
            self.literals.add(reversed | (result & 0xff_0000));
        } else if (result & EXCEPTIONAL == 0) {
            self.lengths.add(reversed | ((result & 0xff) << LIT_TABLEBITS) | (result & 0xff_0000));
        }
    }

    fn write(self: *Pairs, table: []u32, bits: u32) void {
        self.literals.starts[bits + 1] = self.literals.count;
        self.lengths.starts[bits + 1] = self.lengths.count;
        for (1..bits) |first_len| {
            const at: u5 = @intCast(first_len);
            const literals = self.literals.of(bits - at);
            const lengths = self.lengths.of(bits - at);
            for (self.literals.of(at)) |first| {
                const code = first & 0xffff;
                const literal = first & 0xff_0000;
                const two = LITERAL | PAIR | (@as(u32, at) << 24) | literal | bits;
                for (literals) |second| table[code | (second & 0xffff) << at] = two | ((second >> 8) & 0xff00);
                if (literal >> 16 >= 128) continue;
                const with_length = (literal << 8) | SUBTABLE | (bits << 8) | bits;
                for (lengths) |second| {
                    const extra = (second & 0xffff) >> LIT_TABLEBITS;
                    table[code | (second & CODE) << at] = with_length + (second & 0xff_0000) + extra;
                }
            }
        }
    }
};

const Counts = struct { quarters: [4][16]u32, all: [16]u32 };

inline fn countLens(lens: []const u4) Counts {
    var quarters: [4][16]u32 = @splat(@splat(0));
    const quarter = lens.len / 4;
    for (0..quarter) |i| {
        inline for (0..4) |k| quarters[k][lens[k * quarter + i]] += 1;
    }
    for (lens[4 * quarter ..]) |len| quarters[3][len] += 1;
    var all: [16]u32 = undefined;
    for (&all, 0..) |*count, len| count.* = quarters[0][len] + quarters[1][len] + quarters[2][len] + quarters[3][len];
    return .{ .quarters = quarters, .all = all };
}

fn buildTable(
    table: []u32,
    lens: []const u4,
    results: []const u32,
    max_table_bits: u32,
    comptime shrink: bool,
) error{BadHuffman}!u32 {
    const counts = countLens(lens);
    return fillTable(table, lens, &counts, results, max_table_bits, shrink, false);
}

fn fillTable(
    table: []u32,
    lens: []const u4,
    counted: *const Counts,
    results: []const u32,
    max_table_bits: u32,
    comptime shrink: bool,
    comptime paired: bool,
) error{BadHuffman}!u32 {
    const counts = counted.all;
    const quarter = lens.len / 4;
    var max_len: u32 = 15;
    while (max_len > 1 and counts[max_len] == 0) max_len -= 1;
    const table_bits = if (shrink) @min(max_table_bits, max_len) else max_table_bits;
    var used: u32 = 0;
    var len: u32 = 1;
    while (len < max_len) : (len += 1) used = (used << 1) + counts[len];
    used = (used << 1) + counts[len];
    if (used > (@as(u32, 1) << @intCast(max_len))) return error.BadHuffman;
    var next: [4][16]u32 = undefined;
    var placed: u32 = 0;
    for (0..16) |l| {
        inline for (0..4) |k| {
            next[k][l] = placed;
            placed += counted.quarters[k][l];
        }
    }
    var sorted_buf: [288]u16 = undefined;
    for (0..quarter) |i| {
        inline for (0..4) |k| {
            const l = lens[k * quarter + i];
            sorted_buf[next[k][l]] = @intCast(k * quarter + i);
            next[k][l] += 1;
        }
    }
    for (lens[4 * quarter ..], 4 * quarter..) |l, symbol| {
        sorted_buf[next[3][l]] = @intCast(symbol);
        next[3][l] += 1;
    }
    var sorted: []const u16 = sorted_buf[counts[0]..];
    const size = @as(usize, 1) << @intCast(table_bits);
    if (used < (@as(u32, 1) << @intCast(max_len))) {
        if (used == 0) {
            @memset(table[0..size], UNUSED);
            return table_bits;
        }
        if (used != (@as(u32, 1) << @intCast(max_len - 1)) or counts[1] != 1) return error.BadHuffman;
        const entry = results[sorted[0]] + (1 << 8) + 1;
        var k: usize = 0;
        while (k < size) : (k += 2) {
            table[k] = entry;
            table[k + 1] = UNUSED;
        }
        return table_bits;
    }
    var code: u32 = 0;
    len = 1;
    var count = counts[len];
    while (count == 0) {
        len += 1;
        count = counts[len];
    }
    var end: u32 = @as(u32, 1) << @intCast(len);
    var pairs: if (paired) Pairs else void = if (paired) .{} else {};
    while (len <= table_bits) {
        const down: u4 = @intCast(LIT_TABLEBITS - len);
        for (sorted[0..count]) |symbol| {
            const result = results[symbol];
            const reversed = REVERSED[code] >> down;
            table[reversed] = result + (len << 8) + len;
            if (paired) pairs.add(reversed, result);
            code += 1;
        }
        sorted = sorted[count..];
        if (paired) pairs.write(table, len);
        if (code == end) {
            while (len < table_bits) {
                @memcpy(table[end..][0..end], table[0..end]);
                end <<= 1;
                len += 1;
                if (paired) pairs.write(table, len);
            }
            return table_bits;
        }
        while (true) {
            len += 1;
            code <<= 1;
            if (len <= table_bits) {
                @memcpy(table[end..][0..end], table[0..end]);
                end <<= 1;
            }
            count = counts[len];
            if (count != 0) break;
            if (paired and len <= table_bits) pairs.write(table, len);
        }
    }
    var codeword: u32 = @bitReverse(code) >> @intCast(32 - len);
    const root_mask = (@as(u32, 1) << @intCast(table_bits)) - 1;
    end = @as(u32, 1) << @intCast(table_bits);
    var prefix: u32 = std.math.maxInt(u32);
    var start: u32 = 0;
    while (true) {
        if (codeword & root_mask != prefix) {
            prefix = codeword & root_mask;
            start = end;
            var sub_bits = len - table_bits;
            var space = count;
            while (space < (@as(u32, 1) << @intCast(sub_bits))) {
                sub_bits += 1;
                space = (space << 1) + counts[table_bits + sub_bits];
            }
            end = start + (@as(u32, 1) << @intCast(sub_bits));
            if (end > table.len) return error.BadHuffman;
            table[prefix] = (start << 16) | EXCEPTIONAL | SUBTABLE | (sub_bits << 8) | table_bits;
        }
        const result = results[sorted[0]];
        const entry = result + ((len - table_bits) << 8) + (len - table_bits);
        sorted = sorted[1..];
        const stride = @as(u32, 1) << @intCast(len - table_bits);
        var k = start + (codeword >> @intCast(table_bits));
        while (k < end) : (k += stride) table[k] = entry;
        if (codeword == (@as(u32, 1) << @intCast(len)) - 1) return table_bits;
        const bit = @as(u32, 1) << @intCast(31 - @clz(codeword ^ ((@as(u32, 1) << @intCast(len)) - 1)));
        codeword = (codeword & (bit - 1)) | bit;
        count -= 1;
        while (count == 0) {
            len += 1;
            count = counts[len];
        }
    }
}

fn peekFirst(table: []const Entry, width: u4, bits: u64) Entry {
    const mask = (@as(u64, 1) << width) - 1;
    return table[@intCast(bits & mask)];
}

fn decodeClen(br: *BitReader, clen_tab: []const Entry) !u8 {
    while (true) {
        br.load();
        const e = peekFirst(clen_tab, 7, br.bits);
        if (e.kind == .lit and e.nbits <= br.nbits) {
            br.consume(e.nbits);
            return @intCast(e.payload);
        }
        if (br.nbits >= 7) return error.BadHuffman;
        if (!try br.more()) return error.Truncated;
    }
}

fn readDynLens(br: *BitReader, clen_tab: []const Entry, out: []u4) !void {
    var prev: u4 = 0;
    var i = try @call(.never_inline, readDynLensFast, .{ br, clen_tab, out, &prev });
    while (i < out.len) {
        const s = try decodeClen(br, clen_tab);
        if (s <= 15) {
            const code_len: u4 = @intCast(s);
            out[i] = code_len;
            prev = code_len;
            i += 1;
        } else if (s == 16) {
            if (i == 0) return error.BadHuffman;
            const n = 3 + try br.get(2);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                if (i >= out.len) return error.BadHuffman;
                out[i] = prev;
                i += 1;
            }
        } else if (s == 17) {
            prev = 0;
            const n = 3 + try br.get(3);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                if (i >= out.len) return error.BadHuffman;
                out[i] = 0;
                i += 1;
            }
        } else if (s == 18) {
            prev = 0;
            const n = 11 + try br.get(7);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                if (i >= out.len) return error.BadHuffman;
                out[i] = 0;
                i += 1;
            }
        } else return error.BadHuffman;
    }
}

fn readDynLensFast(br: *BitReader, clen_tab: []const Entry, out: []u4, prev: *u4) DecodeError!usize {
    const src = br.src;
    const bytes: [*]u8 = @ptrCast(out.ptr);
    var bits = br.bits;
    var count = br.nbits;
    var at = br.i;
    var i: usize = 0;
    var last: u4 = prev.*;
    defer {
        br.bits = if (count < 64) bits & ((@as(u64, 1) << @intCast(count)) - 1) else bits;
        br.nbits = count;
        br.i = at;
        prev.* = last;
    }
    while (i < out.len and src.len - at >= 8) {
        if (count < 56) {
            bits |= std.mem.readInt(u64, src[at..][0..8], .little) << @intCast(count);
            at += (63 - count) >> 3;
            count |= 56;
        }
        const e = clen_tab[@intCast(bits & ((1 << 7) - 1))];
        if (e.kind == .invalid or e.kind == .long) return error.BadHuffman;
        bits >>= @intCast(e.nbits);
        count -= e.nbits;
        if (e.payload <= 15) {
            out[i] = @intCast(e.payload);
            last = @intCast(e.payload);
            i += 1;
            continue;
        }
        if (e.payload == 16 and i == 0) return error.BadHuffman;
        const extra: u5, const base: usize, const value: u4 = switch (e.payload) {
            16 => .{ 2, 3, last },
            17 => .{ 3, 3, 0 },
            18 => .{ 7, 11, 0 },
            else => return error.BadHuffman,
        };
        const n = base + @as(usize, @intCast(bits & ((@as(u64, 1) << extra) - 1)));
        bits >>= extra;
        count -= extra;
        if (n > out.len - i) {
            @memset(out[i..], value);
            i = out.len;
            return error.BadHuffman;
        }
        const run: @Vector(16, u8) = @splat(value);
        bytes[i..][0..16].* = run;
        inline for (1..9) |k| {
            if (n > 16 * k) bytes[i + 16 * k ..][0..16].* = run;
        }
        i += n;
        last = value;
    }
    return i;
}

const varbits = loop.varbits;
const subtableEntry = loop.subtableEntry;

fn decodeFast(ctx: anytype, h: Huff) align(loop.LINE) DecodeError!bool {
    loop.anchor(48);
    return decodeFastWith(ctx, h, false);
}

fn decodeFastPaired(ctx: anytype, h: Huff) align(loop.LINE) DecodeError!bool {
    loop.anchor(48);
    return decodeFastWith(ctx, h, true);
}

inline fn decodeFastWith(ctx: anytype, h: Huff, comptime pairs: bool) DecodeError!bool {
    if (ctx.position() - ctx.stream_start >= WINDOW) return decodeFastImpl(ctx, h, true, pairs);
    return decodeFastImpl(ctx, h, false, pairs);
}

fn decodeFastImpl(ctx: anytype, h: Huff, comptime full_history: bool, comptime pairs: bool) DecodeError!bool {
    if (loop.HAS_BACKEND and loop.useBackend()) return viaBackend(ctx, h, full_history, pairs);
    return loop.run(ctx, h.lit, h.dist, h.lit_mask, full_history, pairs);
}

fn viaBackend(ctx: anytype, h: Huff, comptime full_history: bool, comptime pairs: bool) loop.Error!bool {
    const br = ctx.br;
    if (ctx.out.len - ctx.out_pos < loop.ROOM or br.src.len - br.i < FAST_READ or br.nbits >= 64) return false;
    var state: loop.State = .{
        .src = br.src.ptr,
        .src_len = br.src.len,
        .at = br.i,
        .out = ctx.out.ptr,
        .out_len = ctx.out.len,
        .out_pos = ctx.out_pos,
        .lit = h.lit,
        .dist = h.dist,
        .mask = h.lit_mask,
        .history = ctx.position() - ctx.stream_start,
        .bits = br.bits,
        .nbits = br.nbits,
    };
    defer {
        br.i = state.at;
        br.bits = state.bits;
        br.nbits = state.nbits;
        ctx.out_pos = state.out_pos;
    }
    return loop.backend(&state, full_history, pairs);
}

const Code = struct { entry: u32, bits: u32, ok: bool };

fn Lens(comptime pairs: bool) type {
    return if (pairs) *const [128]u4 else void;
}

fn lensOf(ctx: anytype, comptime pairs: bool) Lens(pairs) {
    return if (pairs) &ctx.lit_lens else {};
}

fn lookupCareful(
    table: [*]const u32,
    mask: u64,
    main_bits: u32,
    bits: u64,
    comptime pairs: bool,
    lens: Lens(pairs),
) Code {
    var entry = table[@intCast(bits & mask)];
    var used: u32 = 0;
    if (pairs and entry & (LITERAL | EXCEPTIONAL | SUBTABLE) == SUBTABLE) {
        const literal = (entry >> 24) & 0x7f;
        const len: u32 = lens[literal];
        return .{ .entry = LITERAL | (literal << 16) | (len << 8) | len, .bits = len, .ok = true };
    }
    if (if (pairs) entry & (LITERAL | SUBTABLE) == SUBTABLE else entry & SUBTABLE != 0) {
        used = main_bits;
        entry = subtableEntry(table, entry, bits >> @as(u6, @truncate(main_bits)));
    }
    if (pairs and entry & LITERAL != 0) {
        const first_bits = (entry >> @as(u5, @intCast(8 + ((entry >> 26) & 16)))) & 0xf;
        return .{ .entry = entry, .bits = used + first_bits, .ok = true };
    }
    if (entry & EXCEPTIONAL != 0 and entry & END_OF_BLOCK == 0) return .{ .entry = entry, .bits = 0, .ok = false };
    return .{ .entry = entry, .bits = used + ((entry >> 8) & 0xf), .ok = true };
}

fn decodeHuff(ctx: anytype, h: Huff, comptime pairs: bool, seen: usize) DecodeError!Stop {
    const br = ctx.br;
    while (true) {
        if (br.src.len - br.i >= 8) {
            if (try @call(.never_inline, if (pairs) decodeFastPaired else decodeFast, .{ ctx, h })) return .end;
            if (try @call(.never_inline, decodeTail, .{ ctx, h, pairs })) return .end;
        }
        const at = br.mark(ctx.out_pos > seen);
        const stop = decodeSymbol(ctx, h, pairs) catch |err| return if (br.back(at)) .wait else err;
        if (stop) |s| return s;
    }
}

inline fn decodeSymbol(ctx: anytype, h: Huff, comptime pairs: bool) DecodeError!?Stop {
    const br = ctx.br;
    const lit_bits: u32 = @intCast(@popCount(h.lit_mask));
    const code = try nextCode(br, h.lit, h.lit_mask, lit_bits, pairs, lensOf(ctx, pairs));
    const entry = code.entry;
    if (entry & LITERAL != 0) {
        if (ctx.out_pos == ctx.out.len) return .full;
        br.consume(code.bits);
        ctx.out[ctx.out_pos] = @truncate(entry >> 16);
        ctx.out_pos += 1;
        return null;
    }
    br.consume(code.bits);
    if (entry & END_OF_BLOCK != 0) return .end;
    const extra = (entry & 0xff) - ((entry >> 8) & 0xf);
    const base = (entry >> 16) + if (pairs) loop.MIN_LENGTH else 0;
    const length: usize = base + try br.get(extra);
    const d = try nextCode(br, h.dist, 0xff, DIST_TABLEBITS, false, {});
    br.consume(d.bits);
    const dextra = (d.entry & 0xff) - ((d.entry >> 8) & 0xf);
    const distance: usize = (d.entry >> 16) + try br.get(dextra);
    return if (try ctx.startMatch(distance, length)) null else .full;
}

inline fn nextCode(
    br: *BitReader,
    table: [*]const u32,
    mask: u64,
    main_bits: u32,
    comptime pairs: bool,
    lens: Lens(pairs),
) DecodeError!Code {
    while (true) {
        if (br.nbits < 15) br.load();
        const code = lookupCareful(table, mask, main_bits, br.bits, pairs, lens);
        if (code.ok and code.bits <= br.nbits) return code;
        if (br.nbits >= 15) return error.BadSymbol;
        if (!try br.more()) return error.Truncated;
    }
}

fn decodeTail(ctx: anytype, h: Huff, comptime pairs: bool) DecodeError!bool {
    const br = ctx.br;
    const input = br.src;
    const output = ctx.out;
    if (input.len - br.i < 8 or br.nbits >= 64) return false;
    var bitbuf = br.bits;
    var bitsleft: u32 = br.nbits;
    var in = br.i;
    var out = ctx.out_pos;
    const start = out;
    const history = ctx.position() - ctx.stream_start;
    const lit_bits: u32 = @intCast(@popCount(h.lit_mask));
    defer {
        br.bits = bitbuf;
        br.nbits = bitsleft & 0xff;
        br.i = in;
        ctx.out_pos = out;
    }
    while (out < output.len and input.len - in >= 8) {
        bitbuf |= std.mem.readInt(u64, input[in..][0..8], .little) << @as(u6, @truncate(bitsleft));
        in += 7 - ((bitsleft >> 3) & 7);
        bitsleft |= 56;
        const symbol_bits = bitbuf;
        const symbol_left = bitsleft;
        const symbol_in = in;
        const code = lookupCareful(h.lit, h.lit_mask, lit_bits, bitbuf, pairs, lensOf(ctx, pairs));
        if (!code.ok) return error.BadSymbol;
        const entry = code.entry;
        if (entry & LITERAL != 0) {
            bitbuf >>= @as(u6, @truncate(code.bits));
            bitsleft -%= code.bits;
            output[out] = @truncate(entry >> 16);
            out += 1;
            if (!pairs) {
                inline for (0..2) |_| {
                    if (out == output.len) break;
                    const next = lookupCareful(h.lit, h.lit_mask, lit_bits, bitbuf, false, {});
                    if (!next.ok or next.entry & LITERAL == 0) break;
                    bitbuf >>= @as(u6, @truncate(next.bits));
                    bitsleft -%= next.bits;
                    output[out] = @truncate(next.entry >> 16);
                    out += 1;
                }
            }
            continue;
        }
        if (entry & END_OF_BLOCK != 0) {
            bitbuf >>= @as(u6, @truncate(code.bits));
            bitsleft -%= code.bits;
            return true;
        }
        const extra = (entry & 0xff) - ((entry >> 8) & 0xf);
        bitbuf >>= @as(u6, @truncate(code.bits));
        bitsleft -%= code.bits;
        const base = (entry >> 16) + if (pairs) loop.MIN_LENGTH else 0;
        const length: usize = base + @as(u32, @intCast(varbits(bitbuf, extra)));
        bitbuf >>= @as(u6, @truncate(extra));
        bitsleft -%= extra;
        const d = lookupCareful(h.dist, 0xff, DIST_TABLEBITS, bitbuf, false, {});
        if (!d.ok) return error.BadSymbol;
        bitbuf >>= @as(u6, @truncate(d.bits));
        bitsleft -%= d.bits;
        const dextra = (d.entry & 0xff) - ((d.entry >> 8) & 0xf);
        const distance: usize = (d.entry >> 16) + @as(u32, @intCast(varbits(bitbuf, dextra)));
        bitbuf >>= @as(u6, @truncate(dextra));
        bitsleft -%= dextra;
        if (distance > history + (out - start)) return error.BadDistance;
        if (length > output.len - out) {
            bitbuf = symbol_bits;
            bitsleft = symbol_left;
            in = symbol_in;
            return false;
        }
        if (distance >= 8 and output.len - out >= length + 40) {
            var from = out - distance;
            var to = out;
            while (to < out + length) : ({
                from += 8;
                to += 8;
            }) output[to..][0..8].* = output[from..][0..8].*;
        } else if (distance < 8 and length >= TAIL_RUN and output.len - out >= length + 8) {
            @call(.never_inline, copyRun, .{ output, out, distance, length });
        } else {
            for (output[out..][0..length], out - distance..) |*byte, from| byte.* = output[from];
        }
        out += length;
    }
    return false;
}

fn copyRun(output: []u8, out: usize, distance: usize, length: usize) void {
    var period: [8]u8 = undefined;
    for (&period, 0..) |*byte, k| byte.* = if (k < distance) output[out - distance + k] else period[k - distance];
    const word = std.mem.readInt(u64, &period, .little);
    const step: usize = ([_]u8{ 8, 8, 8, 6, 8, 5, 6, 7 })[distance];
    var to = out;
    while (to < out + length) : (to += step) std.mem.writeInt(u64, output[to..][0..8], word, .little);
}

const TestCheck = struct {
    pub fn update(_: *TestCheck, _: []const u8) void {}
};

test {
    _ = copy;
    _ = codes;
    _ = loop;
}

fn resolve(table: []const u32, table_bits: u32, bits: u64) struct { entry: u32, len: u32 } {
    var entry = table[@intCast(bits & ((@as(u64, 1) << @intCast(table_bits)) - 1))];
    var used: u32 = 0;
    if (entry & (LITERAL | SUBTABLE) == SUBTABLE) {
        used = table_bits;
        entry = subtableEntry(table.ptr, entry, bits >> @intCast(table_bits));
    }
    return .{ .entry = entry, .len = used + ((entry >> 8) & 0xf) };
}

fn tableUse(table: []const u32, table_bits: u32) usize {
    var used: usize = @as(usize, 1) << @intCast(table_bits);
    for (table[0..used]) |entry| {
        if (entry & (LITERAL | SUBTABLE) == SUBTABLE) used = @max(used, (entry >> 16) + (@as(usize, 1) << @intCast((entry >> 8) & 0xf)));
    }
    return used;
}

fn expectCanonical(table: []const u32, table_bits: u32, lens: []const u4, results: []const u32) !void {
    var canonical: [32768]u16 = @splat(65535);
    var start: usize = 0;
    for (1..16) |depth| {
        for (lens, 0..) |len, symbol| {
            if (len != depth) continue;
            const count = @as(usize, 1) << @intCast(15 - depth);
            @memset(canonical[start..][0..count], @intCast(symbol));
            start += count;
        }
    }
    for (0..32768) |bits| {
        const symbol = canonical[@bitReverse(@as(u16, @intCast(bits))) >> 1];
        const got = resolve(table, table_bits, bits);
        if (symbol == 65535) {
            try std.testing.expectEqual(UNUSED, got.entry);
            continue;
        }
        try std.testing.expectEqual(@as(u32, lens[symbol]), got.len);
        try std.testing.expectEqual(results[symbol] & 0xffff_f000, got.entry & 0xffff_f000);
        try std.testing.expectEqual(results[symbol] & 0x1f, (got.entry & 0xff) - ((got.entry >> 8) & 0xf));
    }
}

test "[property] - [deflate tables]: rejected trees leave the table as it was" {
    const sentinel: u32 = 0x5a5a_a5a5;
    for ([_][]const u4{ &.{ 1, 1, 1 }, &.{ 2, 2, 2 }, &.{ 1, 2, 2, 2 }, &.{2}, &.{ 2, 2 }, &.{ 1, 3 } }) |lens| {
        var table: [LIT_ENOUGH]u32 = @splat(sentinel);
        try std.testing.expectError(error.BadHuffman, buildTable(&table, lens, &LIT_RESULTS, LIT_TABLEBITS, true));
        for (table) |entry| try std.testing.expectEqual(sentinel, entry);
    }
}

test "[property] - [deflate tables]: every code resolves to its canonical symbol within the table bound" {
    inline for (.{ .{ 288, LIT_TABLEBITS, LIT_ENOUGH, true }, .{ 32, DIST_TABLEBITS, DIST_ENOUGH, false } }) |c| {
        const results: []const u32 = if (c[0] == 288) &LIT_RESULTS else &DIST_RESULTS;
        var lens: [c[0]]u4 = @splat(0);
        var table: [c[2]]u32 = undefined;
        for (0..2) |single| {
            @memset(&lens, 0);
            lens[0] = @intCast(single);
            const bits = try buildTable(&table, &lens, results, c[1], c[3]);
            for (table[0 .. @as(usize, 1) << @intCast(bits)], 0..) |entry, prefix| {
                const want: u32 = if (single != 0 and prefix & 1 == 0) results[0] + (1 << 8) + 1 else UNUSED;
                try std.testing.expectEqual(want, entry);
            }
        }
        for (0..5) |trial| {
            @memset(&lens, 0);
            var random = std.Random.DefaultPrng.init(0x513 + trial);
            lens[0] = 1;
            lens[1] = 1;
            var count: usize = 2;
            while (count < c[0]) {
                var selected: usize = 0;
                if (trial < 2) {
                    for (lens[0..count], 0..) |len, k| {
                        if (len == 15) continue;
                        if (lens[selected] == 15 or (trial == 0 and len > lens[selected]) or (trial == 1 and len < lens[selected])) selected = k;
                    }
                } else {
                    selected = random.random().uintLessThan(usize, count);
                    while (lens[selected] == 15) selected = (selected + 1) % count;
                }
                lens[selected] += 1;
                lens[count] = lens[selected];
                count += 1;
                if ((trial < 2 and count <= 17) or count % (if (trial < 2) @as(usize, 32) else 64) == 0 or count == c[0]) {
                    const bits = try buildTable(&table, &lens, results, c[1], c[3]);
                    try std.testing.expect(tableUse(&table, bits) <= c[2]);
                    try expectCanonical(&table, bits, &lens, results);
                }
            }
        }
    }
}

fn pairedLength(entry: u32) u32 {
    return if (entry & (LITERAL | EXCEPTIONAL) == 0) entry - (loop.MIN_LENGTH << 16) else entry;
}

fn expectPairs(plain: []const u32, paired: []const u32, table_bits: u32) !void {
    const size = @as(usize, 1) << @intCast(table_bits);
    for (plain[size..tableUse(plain, table_bits)], paired[size..tableUse(plain, table_bits)]) |entry, got| {
        try std.testing.expectEqual(pairedLength(entry), got);
    }
    for (plain[0..size], paired[0..size], 0..) |first, got, index| {
        var want = pairedLength(first);
        if (first & LITERAL != 0) {
            const first_len = first & 0xff;
            const second = plain[index >> @intCast(first_len)];
            const both = first_len + ((second >> 8) & 0xf);
            if (both <= table_bits and second & LITERAL != 0) {
                want = LITERAL | PAIR | (first_len << 24) | (first & 0xff_0000) | ((second >> 8) & 0xff00) | both;
            } else if (both <= table_bits and second & EXCEPTIONAL == 0 and (first >> 16) & 0xff < 128) {
                const base = pairedLength(second) & 0xff_0000;
                want = ((first & 0xff_0000) << 8) | base | SUBTABLE | (both << 8) | (first_len + (second & 0xff));
            }
        }
        try std.testing.expectEqual(want, got);
    }
}

test "[property] - [deflate tables]: a root entry holds a second literal or a length exactly where both codes fit" {
    var lens: [288]u4 = @splat(0);
    var plain: [LIT_ENOUGH]u32 = undefined;
    var paired: [LIT_ENOUGH]u32 = undefined;
    for (0..48) |trial| {
        @memset(&lens, 0);
        var random = std.Random.DefaultPrng.init(0x9a1 + trial);
        lens[0] = 1;
        lens[1] = 1;
        var count: usize = 2;
        const symbols: usize = if (trial % 3 == 0) 40 else 288;
        while (count < symbols) : (count += 1) {
            var selected = random.random().uintLessThan(usize, count);
            if (trial % 4 == 1) selected = count - 1;
            while (lens[selected] == 15) selected = (selected + 1) % count;
            lens[selected] += 1;
            lens[count] = lens[selected];
        }
        random.random().shuffle(u4, lens[0..symbols]);
        const bits = try buildTable(&plain, &lens, &LIT_RESULTS, LIT_TABLEBITS, true);
        const counts = countLens(&lens);
        const paired_bits = try fillTable(&paired, &lens, &counts, &PAIRED_RESULTS, LIT_TABLEBITS, true, true);
        try std.testing.expectEqual(bits, paired_bits);
        try expectCanonical(&plain, bits, &lens, &LIT_RESULTS);
        try expectPairs(&plain, &paired, bits);
    }
}

test "[unit] - [deflate tables]: pairs are written for short literal codes in blocks long enough to repay them" {
    var lens: [286]u4 = @splat(0);
    @memset(lens[0..256], 9);
    @memset(lens[256..], 5);
    const long = countLens(&lens).all;
    for ([_]usize{ 0, 4096, 1 << 30, std.math.maxInt(usize) }) |input| {
        try std.testing.expect(!pairsPay(&long, &lens, input));
    }
    @memset(&lens, 0);
    @memset(lens['a'..][0..8], 4);
    @memset(lens[256..][0..8], 4);
    const used = lens[0..264];
    const short = countLens(used).all;
    for ([_]usize{ 0, 853, 1024 }) |input| try std.testing.expect(!pairsPay(&short, used, input));
    for ([_]usize{ 4096, 65536, std.math.maxInt(usize) }) |input| try std.testing.expect(pairsPay(&short, used, input));
}

test "[property] - [deflate tables]: the deepest complete codes stay within the table bound" {
    const Case = struct { lit: bool, alphabet: usize, short: []const u4, long: []const [2]u16 };
    const cases = [_]Case{
        .{ .lit = true, .alphabet = 286, .short = &.{ 1, 2, 3, 4 }, .long = &.{ .{ 11, 1 }, .{ 12, 229 }, .{ 13, 49 }, .{ 14, 1 }, .{ 15, 2 } } },
        .{ .lit = true, .alphabet = 286, .short = &.{ 1, 2, 3, 4 }, .long = &.{ .{ 11, 1 }, .{ 12, 237 }, .{ 13, 25 }, .{ 14, 17 }, .{ 15, 2 } } },
        .{ .lit = false, .alphabet = 32, .short = &.{ 1, 2, 3, 4, 5, 6 }, .long = &.{ .{ 10, 11 }, .{ 11, 9 }, .{ 12, 1 }, .{ 14, 3 }, .{ 15, 2 } } },
        .{ .lit = false, .alphabet = 32, .short = &.{ 1, 2, 3, 4, 5, 6, 7 }, .long = &.{ .{ 10, 3 }, .{ 11, 1 }, .{ 12, 17 }, .{ 13, 1 }, .{ 14, 1 }, .{ 15, 2 } } },
    };
    inline for (cases) |c| {
        var lens: [c.alphabet]u4 = @splat(0);
        var n: usize = 0;
        for (c.short) |len| {
            lens[n] = len;
            n += 1;
        }
        for (c.long) |group| for (0..group[1]) |_| {
            lens[n] = @intCast(group[0]);
            n += 1;
        };
        try std.testing.expectEqual(c.alphabet, n);
        var table: [if (c.lit) LIT_ENOUGH else DIST_ENOUGH]u32 = undefined;
        const results: []const u32 = if (c.lit) &LIT_RESULTS else &DIST_RESULTS;
        const bits = try buildTable(&table, &lens, results, if (c.lit) LIT_TABLEBITS else DIST_TABLEBITS, c.lit);
        try std.testing.expect(tableUse(&table, bits) <= table.len);
        try expectCanonical(&table, bits, &lens, results);
    }
}

test "[edge] - [deflate decoder]: decoded counters stop at the u64 output bound" {
    const decoder = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(decoder);
    var reader = std.Io.Reader.fixed("");
    var br: BitReader = .{ .reader = &reader };
    var check: TestCheck = .{};
    var ctx: Session(TestCheck) = .{
        .tables = &decoder.tables,
        .storage = &decoder.buffer,
        .base = std.math.maxInt(u64) - 1,
        .max_output_bytes = std.math.maxInt(u64),
    };
    ctx.begin(&br, &check);
    try std.testing.expectEqual(@as(usize, 1), ctx.out.len);
    ctx.put("A");
    try std.testing.expectEqual(std.math.maxInt(u64), ctx.position());
    _ = ctx.rebase(ctx.out_pos);
    try std.testing.expectEqual(std.math.maxInt(u64), ctx.position());
    try std.testing.expectError(error.OutputLimitExceeded, ctx.full());
}

fn never(_: *const [16]u32, _: []const u4, _: usize) bool {
    return false;
}

fn always(_: *const [16]u32, _: []const u4, _: usize) bool {
    return true;
}

fn fillMixed(bytes: []u8, random: std.Random) void {
    const words = [_][]const u8{
        "the ", "and", "of\n", "tion ", "\xc3\xa9t\xc3\xa9 ", "aaaaaaaaaaaa", "ACGTACGTTGCAACGTTGCATGCA",
    };
    var at: usize = 0;
    while (at < bytes.len) {
        const rest = bytes[at..];
        switch (3 * at / bytes.len) {
            0 => {
                const word = words[random.uintLessThan(usize, words.len)];
                const n = @min(word.len, rest.len - 1);
                @memcpy(rest[0..n], word[0..n]);
                rest[n] = "etaoin\xc3\xa9"[random.uintLessThan(usize, 8)];
                at += n + 1;
            },
            1 => {
                rest[0] = @truncate(at / 300);
                at += 1;
            },
            else => {
                rest[0] = random.uintLessThan(u8, 40) + '!';
                at += 1;
            },
        }
    }
}

const SumCheck = struct {
    bytes: u64 = 0,
    sum: u64 = 0,

    fn update(self: *SumCheck, data: []const u8) void {
        self.bytes += data.len;
        for (data, 0..) |b, i| self.sum +%= @as(u64, b) *% (self.bytes - data.len + i + 1);
    }
};

fn pumpSession(session: anytype, size: usize, expected: []const u8) !void {
    var seek: usize = 0;
    var got: usize = 0;
    var stop = try session.run();
    while (true) {
        if (seek == session.out_pos) {
            if (stop == .end) break;
            seek -= session.rebase(seek);
            stop = try session.run();
            continue;
        }
        const n = @min(size, session.out_pos - seek);
        try std.testing.expectEqualSlices(u8, expected[got..][0..n], session.storage[seek..][0..n]);
        got += n;
        seek += n;
        if (stop == .full and seek < session.out_pos) {
            seek -= session.rebase(seek);
            stop = try session.run();
        }
    }
    try std.testing.expectEqual(expected.len, got);
}

test "[property] - [deflate decoder]: paused decoding returns the stream at every read size" {
    const allocator = std.testing.allocator;
    const decoder = try allocator.create(Decoder);
    defer allocator.destroy(decoder);
    const encoder = try allocator.create(encode.Encoder);
    defer allocator.destroy(encoder);
    const plain = try allocator.alloc(u8, 150_000);
    defer allocator.free(plain);
    var random = std.Random.DefaultPrng.init(41);
    for (plain, 0..) |*b, i| b.* = switch ((i / 50_000) % 3) {
        0 => "ACGTTGCA\n"[(i * i / 3 + i / 11) % 9],
        1 => @truncate(i / 700),
        else => random.random().int(u8),
    };
    var expected: SumCheck = .{};
    expected.update(plain);
    const compressed = try allocator.alloc(u8, plain.len + plain.len / 8 + 1024);
    defer allocator.free(compressed);
    for ([_]encode.Preset{ .fast, .even, .dense }) |preset| {
        var writer = std.Io.Writer.fixed(compressed);
        var encode_check: TestCheck = .{};
        try encoder.encodeSlice(TestCheck, plain, &writer, &encode_check, preset, false);
        for ([_]usize{ 1, 7, 4093, 65536, 1 << 20, 6, 4094, 65537 }) |size| {
            if (size == 1 and preset != .even) continue;
            inline for (.{ never, always }) |pays| {
                var reader = std.Io.Reader.fixed(writer.buffered());
                var br: BitReader = .{ .reader = &reader };
                var check: SumCheck = .{};
                var session: SessionWith(SumCheck, pays) = .{
                    .tables = &decoder.tables,
                    .storage = &decoder.buffer,
                    .max_output_bytes = std.math.maxInt(u64),
                };
                session.begin(&br, &check);
                try pumpSession(&session, size, plain);
                try std.testing.expectEqual(@as(u64, plain.len), session.position());
                try std.testing.expectEqual(expected, check);
            }
        }
        for ([_]u64{ plain.len, plain.len - 1 }) |max| {
            var reader = std.Io.Reader.fixed(writer.buffered());
            var br: BitReader = .{ .reader = &reader };
            var check: SumCheck = .{};
            var session: SessionWith(SumCheck, always) = .{
                .tables = &decoder.tables,
                .storage = &decoder.buffer,
                .max_output_bytes = max,
            };
            session.begin(&br, &check);
            if (max == plain.len) {
                try pumpSession(&session, 65536, plain);
            } else {
                try std.testing.expectError(error.OutputLimitExceeded, pumpSession(&session, 65536, plain));
            }
        }
    }
}

test "[property] - [deflate decoder]: damaged streams decode or fail the same with and without pairs" {
    const allocator = std.testing.allocator;
    const decoders = try allocator.create([2]Decoder);
    defer allocator.destroy(decoders);
    const encoder = try allocator.create(encode.Encoder);
    defer allocator.destroy(encoder);
    var plain: [90_000]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0x7a1c);
    fillMixed(&plain, random.random());
    const compressed = try allocator.alloc(u8, plain.len + 4096);
    defer allocator.free(compressed);
    const damaged = try allocator.alloc(u8, plain.len + 4096);
    defer allocator.free(damaged);
    for ([_]encode.Preset{ .fast, .even, .dense }) |preset| {
        var writer = std.Io.Writer.fixed(compressed);
        var encode_check: TestCheck = .{};
        try encoder.encodeSlice(TestCheck, &plain, &writer, &encode_check, preset, false);
        const stream = writer.buffered();
        for (0..41) |trial| {
            @memcpy(damaged[0..stream.len], stream);
            var input: []u8 = damaged[0..stream.len];
            if (trial % 2 == 1) {
                input[random.random().uintLessThan(usize, input.len)] ^= @as(u8, 1) << random.random().int(u3);
            } else if (trial != 0) {
                input = input[0..random.random().uintLessThan(usize, input.len)];
            }
            var results: [2]struct { failure: ?DecodeError, stop: Stop, len: usize } = undefined;
            inline for (.{ never, always }, 0..) |pays, k| {
                const decoder = &decoders[k];
                var reader = std.Io.Reader.fixed(input);
                var br: BitReader = .{ .reader = &reader };
                var check: TestCheck = .{};
                var session: SessionWith(TestCheck, pays) = .{
                    .tables = &decoder.tables,
                    .storage = &decoder.buffer,
                    .max_output_bytes = std.math.maxInt(u64),
                };
                session.begin(&br, &check);
                results[k] = .{ .failure = null, .stop = .end, .len = 0 };
                if (session.run()) |stop| {
                    results[k].stop = stop;
                } else |err| results[k].failure = err;
                results[k].len = session.out_pos;
            }
            try std.testing.expectEqual(results[0], results[1]);
            const want = decoders[0].buffer[0..results[0].len];
            try std.testing.expect(std.mem.eql(u8, want, decoders[1].buffer[0..results[1].len]));
            if (trial == 0) try std.testing.expect(std.mem.eql(u8, &plain, want));
        }
    }
}

test "[property] - [deflate decoder]: the BMI2 loop decodes as the loop built for the target does" {
    if (!loop.HAS_BACKEND or !loop.useBackend()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const decoders = try allocator.create([2]Decoder);
    defer allocator.destroy(decoders);
    const encoder = try allocator.create(encode.Encoder);
    defer allocator.destroy(encoder);
    var plain: [60_000]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0xb312);
    fillMixed(&plain, random.random());
    var compressed: [70_000]u8 = undefined;
    for ([_]encode.Preset{ .fast, .even, .dense }) |preset| {
        var writer = std.Io.Writer.fixed(&compressed);
        var encode_check: TestCheck = .{};
        try encoder.encodeSlice(TestCheck, &plain, &writer, &encode_check, preset, false);
        const stream = writer.buffered();
        for (0..120) |trial| {
            var input: [70_000]u8 = undefined;
            @memcpy(input[0..stream.len], stream);
            if (trial != 0) input[random.random().uintLessThan(usize, stream.len)] ^= @as(u8, 1) << random.random().int(u3);
            inline for (.{ false, true }) |pairs| {
                var ends: [2]struct { failure: ?loop.Error, ended: bool, at: usize, bits: u64, nbits: u32, len: usize } = undefined;
                for (&ends, decoders, 0..) |*end, *decoder, backend| {
                    var reader = std.Io.Reader.fixed(input[0..stream.len]);
                    var br: BitReader = .{ .reader = &reader };
                    var check: TestCheck = .{};
                    var session: SessionWith(TestCheck, if (pairs) always else never) = .{
                        .tables = &decoder.tables,
                        .storage = &decoder.buffer,
                        .max_output_bytes = std.math.maxInt(u64),
                    };
                    session.begin(&br, &check);
                    end.* = .{ .failure = null, .ended = false, .at = 0, .bits = 0, .nbits = 0, .len = 0 };
                    const header = br.get(3) catch continue;
                    if (header >> 1 != 2) continue;
                    session.readTables() catch continue;
                    _ = br.refill(8) catch continue;
                    const h: Huff = .{ .lit = &decoder.tables.lit, .dist = &decoder.tables.dist, .lit_mask = (@as(u64, 1) << @intCast(decoder.tables.lit_bits)) - 1 };
                    const outcome = if (backend == 1) viaBackend(&session, h, false, pairs) else loop.run(&session, h.lit, h.dist, h.lit_mask, false, pairs);
                    if (outcome) |ended| {
                        end.ended = ended;
                    } else |err| end.failure = err;
                    end.at = br.i;
                    end.bits = br.bits;
                    end.nbits = br.nbits;
                    end.len = session.out_pos;
                }
                try std.testing.expectEqual(ends[0], ends[1]);
                try std.testing.expectEqualSlices(u8, decoders[0].buffer[0..ends[0].len], decoders[1].buffer[0..ends[1].len]);
            }
        }
    }
}

test "[edge] - [deflate decoder]: streams whose last code ends at the end of input decode" {
    const decoder = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(decoder);
    const encoder = try std.testing.allocator.create(encode.Encoder);
    defer std.testing.allocator.destroy(encoder);
    var plain: [3000]u8 = undefined;
    for (&plain, 0..) |*b, i| b.* = "ACGT"[(i * i + i / 7) % 4];
    var dynamic: [4000]u8 = undefined;
    var dynamic_writer = std.Io.Writer.fixed(&dynamic);
    var encode_check: TestCheck = .{};
    try encoder.encodeSlice(TestCheck, &plain, &dynamic_writer, &encode_check, .even, false);
    const cases = .{ .{ "\x73\x04\x00", "A" }, .{ dynamic_writer.buffered(), &plain } };
    inline for (cases) |case| {
        var reader = std.Io.Reader.fixed(case[0]);
        var br: BitReader = .{ .reader = &reader };
        var check: TestCheck = .{};
        var session: Session(TestCheck) = .{ .tables = &decoder.tables, .storage = &decoder.buffer, .max_output_bytes = std.math.maxInt(u64) };
        session.begin(&br, &check);
        try std.testing.expectEqual(Stop.end, try session.run());
        try std.testing.expectEqualSlices(u8, case[1], decoder.buffer[0..session.out_pos]);
    }
}

test "[edge] - [deflate decoder]: the fast loop reads nothing past its input at any length and bit offset" {
    const page = std.heap.pageSize();
    const pages = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), 2 * std.heap.page_size_max);
    defer std.heap.page_allocator.free(pages);
    const barrier: []align(std.heap.page_size_min) u8 = @alignCast(pages[page..][0..page]);
    try std.process.protectMemory(barrier, .{});
    defer std.process.protectMemory(barrier, .{ .read = true, .write = true }) catch unreachable;
    const decoder = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(decoder);
    const tables = &decoder.tables;
    tables.lit[0] = (2048 << 16) | EXCEPTIONAL | SUBTABLE | (4 << 8) | LIT_TABLEBITS;
    tables.lit[2048] = LIT_RESULTS[284] + (4 << 8) + 4;
    tables.lit[1024] = LIT_RESULTS['A'] + (LIT_TABLEBITS << 8) + LIT_TABLEBITS;
    tables.dist[0] = (256 << 16) | EXCEPTIONAL | SUBTABLE | (7 << 8) | DIST_TABLEBITS;
    tables.dist[256] = DIST_RESULTS[29] + (7 << 8) + 7;
    const h: Huff = .{ .lit = &tables.lit, .dist = &tables.dist, .lit_mask = 2047 };
    const widest = struct {
        const BITS = 2 * LIT_TABLEBITS + 48;

        fn bit(i: usize) u1 {
            return @intFromBool(i % BITS == LIT_TABLEBITS - 1 or i % BITS == 2 * LIT_TABLEBITS - 1);
        }
    };
    for (0..2 * FAST_READ) |len| {
        for (0..64) |offset| {
            const input = pages[page - len .. page];
            for (input, 0..) |*byte, i| {
                byte.* = 0;
                for (0..8) |k| byte.* |= @as(u8, widest.bit(offset + 8 * i + k)) << @intCast(k);
            }
            var bits: u64 = 0;
            for (0..offset) |k| bits |= @as(u64, widest.bit(k)) << @intCast(k);
            var reader = std.Io.Reader.fixed(input);
            var br: BitReader = .{ .reader = &reader, .src = input, .bits = bits, .nbits = @intCast(offset) };
            var check: TestCheck = .{};
            var ctx: Session(TestCheck) = .{
                .br = &br,
                .check = &check,
                .tables = tables,
                .storage = &decoder.buffer,
                .out = &decoder.buffer,
                .out_pos = WINDOW,
                .max_output_bytes = std.math.maxInt(u64),
            };
            try std.testing.expect(!try decodeFastImpl(&ctx, h, true, false));
            try std.testing.expect(input.len - br.i < FAST_READ);
            const units = (ctx.out_pos - WINDOW) / (2 + 227);
            try std.testing.expectEqual(offset + 8 * br.i, widest.BITS * units + br.nbits);
        }
    }
}

test "[property] - [deflate decoder]: fast literals consume exact bits within output room" {
    const decoder = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(decoder);
    for (0..65) |length| {
        var input: [128]u8 = @splat(0);
        var plain: [64]u8 = undefined;
        var ends: [66]usize = undefined;
        ends[0] = 0;
        var position: usize = 0;
        for (0..length + 1) |i| {
            const symbol: u16 = if (i == length) 256 else @as(u8, @truncate(i * 37));
            if (i < length) plain[i] = @intCast(symbol);
            const width: usize = if (symbol == 256) 7 else if (symbol < 144) 8 else 9;
            const code: u16 = if (symbol == 256) 0 else if (symbol < 144) 0x30 + symbol else 0x190 + symbol - 144;
            for (0..width) |j| {
                const bit: u8 = @intCast((code >> @intCast(width - 1 - j)) & 1);
                input[position / 8] |= bit << @intCast(position % 8);
                position += 1;
            }
            ends[i + 1] = position;
        }
        for ([_]usize{ 0, 1, 2, FAST_ROOM - 2, FAST_ROOM - 1, FAST_ROOM, FAST_ROOM + 1, FAST_ROOM + 2, 330, 363 }) |room| {
            @memset(decoder.buffer[WINDOW..][0..400], 0xa5);
            var reader = std.Io.Reader.fixed(&input);
            var br: BitReader = .{ .reader = &reader, .src = &input };
            var check: TestCheck = .{};
            var ctx: Session(TestCheck) = .{
                .br = &br,
                .check = &check,
                .tables = &decoder.tables,
                .storage = &decoder.buffer,
                .out = decoder.buffer[0 .. WINDOW + room],
                .out_pos = WINDOW,
                .max_output_bytes = std.math.maxInt(u64),
            };
            const ended = try decodeFastImpl(&ctx, FIXED_HUFF, false, false);
            const written = ctx.out_pos - WINDOW;
            try std.testing.expect(written <= length and written <= room);
            if (ended) try std.testing.expectEqual(length, written);
            try std.testing.expectEqual(ends[if (ended) length + 1 else written], br.i * 8 - br.nbits);
            try std.testing.expectEqualSlices(u8, plain[0..written], decoder.buffer[WINDOW..][0..written]);
            for (decoder.buffer[ctx.out_pos .. WINDOW + 400]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
        }
    }
}

fn putFixed(input: []u8, position: *usize, code: u32, width: usize, comptime order: enum { code, extra }) void {
    for (0..width) |j| {
        const shift: u5 = @intCast(if (order == .code) width - 1 - j else j);
        const bit: u8 = @intCast((code >> shift) & 1);
        input[position.* / 8] |= bit << @intCast(position.* % 8);
        position.* += 1;
    }
}

fn putFixedMatch(input: []u8, position: *usize, distance: usize, length: usize) void {
    var l: usize = LEN_BASE.len - 1;
    while (LEN_BASE[l] > length) l -= 1;
    if (l < 23) putFixed(input, position, @intCast(l + 1), 7, .code) else putFixed(input, position, @intCast(0xc0 + l - 23), 8, .code);
    putFixed(input, position, @intCast(length - LEN_BASE[l]), LEN_EXTRA[l], .extra);
    var d: usize = DIST_BASE.len - 1;
    while (DIST_BASE[d] > distance) d -= 1;
    putFixed(input, position, @intCast(d), 5, .code);
    putFixed(input, position, @intCast(distance - DIST_BASE[d]), DIST_EXTRA[d], .extra);
}

test "[property] - [deflate decoder]: tail matches of every short distance equal a byte copy within the output" {
    const decoder = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(decoder);
    var expected: [WINDOW + 600]u8 = undefined;
    for (decoder.buffer[0..WINDOW], 0..) |*byte, i| byte.* = @truncate(i * 73 + i / 256);
    @memcpy(expected[0..WINDOW], decoder.buffer[0..WINDOW]);
    for (1..41) |distance| {
        for ([_]usize{ 3, 4, 7, 8, 9, 15, 16, 17, 64, 257, 258 }) |length| {
            const second: [2]usize = .{ (distance * 7) % 40 + 1, 3 + distance % 6 };
            const total = length + second[1];
            var input: [64]u8 = @splat(0);
            var position: usize = 0;
            putFixedMatch(&input, &position, distance, length);
            putFixedMatch(&input, &position, second[0], second[1]);
            putFixed(&input, &position, 0, 7, .code);
            for ([_]usize{ 0, 1, 7, 8, 9, 39, 40, 300 }) |spare| {
                @memset(decoder.buffer[WINDOW..][0..640], 0xa5);
                for (WINDOW..WINDOW + length) |i| expected[i] = expected[i - distance];
                for (WINDOW + length..WINDOW + total) |i| expected[i] = expected[i - second[0]];
                var reader = std.Io.Reader.fixed(&input);
                var br: BitReader = .{ .reader = &reader, .src = &input };
                var check: TestCheck = .{};
                var ctx: Session(TestCheck) = .{
                    .br = &br,
                    .check = &check,
                    .tables = &decoder.tables,
                    .storage = &decoder.buffer,
                    .out = decoder.buffer[0 .. WINDOW + total + spare],
                    .out_pos = WINDOW,
                    .max_output_bytes = std.math.maxInt(u64),
                };
                try std.testing.expectEqual(spare != 0, try decodeTail(&ctx, FIXED_HUFF, false));
                try std.testing.expectEqual(WINDOW + total, ctx.out_pos);
                try std.testing.expectEqual(if (spare != 0) position else position - 7, br.i * 8 - br.nbits);
                try std.testing.expectEqualSlices(u8, expected[WINDOW..][0..total], decoder.buffer[WINDOW..][0..total]);
                for (decoder.buffer[WINDOW + total + spare ..][0..64]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
            }
        }
    }
}

test "[edge] - [deflate decoder]: lookahead retains unread bits after a maximum-width match" {
    const decoder = try std.testing.allocator.create(Decoder);
    defer std.testing.allocator.destroy(decoder);
    const tables = &decoder.tables;
    @memset(&tables.lit, UNUSED);
    @memset(&tables.dist, UNUSED);
    tables.lit[0] = (2048 << 16) | EXCEPTIONAL | SUBTABLE | (4 << 8) | LIT_TABLEBITS;
    tables.lit[2048] = LIT_RESULTS[284] + (4 << 8) + 4;
    tables.dist[0] = (256 << 16) | EXCEPTIONAL | SUBTABLE | (7 << 8) | DIST_TABLEBITS;
    tables.dist[256] = DIST_RESULTS[29] + (7 << 8) + 7;
    var k: usize = 1;
    while (k < 2048) : (k += 2) tables.lit[k] = LIT_RESULTS[256] + (1 << 8) + 1;
    for (decoder.buffer[0..WINDOW], 0..) |*byte, i| byte.* = @truncate(i * 73 + i / 256);
    const h: Huff = .{ .lit = &tables.lit, .dist = &tables.dist, .lit_mask = 2047 };
    for ([_]u32{ 10, 11 }) |literal_width| {
        const literal = LIT_RESULTS['A'] + (literal_width << 8) + literal_width;
        tables.lit[512] = if (literal_width == 10) literal else UNUSED;
        tables.lit[1536] = literal;
        const literal_code: u64 = if (literal_width == 10) 512 else 1536;
        const consumed: usize = 48 + @as(usize, literal_width) + 1;
        var input: [64]u8 = @splat(0);
        const token_bits: u64 = (@as(u64, 31) << 15) | (@as(u64, 8191) << 35);
        std.mem.writeInt(u64, input[0..8], token_bits | (literal_code << 48) | (@as(u64, 1) << @intCast(consumed - 1)), .little);
        var reader = std.Io.Reader.fixed(&input);
        var br: BitReader = .{ .reader = &reader, .src = &input };
        var check: TestCheck = .{};
        var ctx: Session(TestCheck) = .{
            .br = &br,
            .check = &check,
            .tables = tables,
            .storage = &decoder.buffer,
            .out = &decoder.buffer,
            .out_pos = WINDOW,
            .max_output_bytes = std.math.maxInt(u64),
        };
        try std.testing.expect(try decodeFastImpl(&ctx, h, true, false));
        try std.testing.expectEqual(WINDOW + 259, ctx.out_pos);
        try std.testing.expectEqual(consumed, br.i * 8 - br.nbits);
        try std.testing.expectEqualSlices(u8, decoder.buffer[0..258], decoder.buffer[WINDOW..][0..258]);
        try std.testing.expectEqual(@as(u8, 'A'), decoder.buffer[WINDOW + 258]);
    }
}
