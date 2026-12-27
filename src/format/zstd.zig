//! zstd (RFC 8878). `SliceDecoder.decode` decodes every frame in `input` (skippable ones skipped) into `output`, which
//! is also the history, takes windows up to 2 GiB, and must not overlap `input` (asserted in every build).
//! `Decompressor` is a `std.Io.Reader` with an 8 MiB window cap (`WindowTooLarge` past it); its workspace holds the cap
//! plus four blocks, of which a frame touches two beside its own window, or three after a far look ahead. A `peek` or
//! `fill` of up to 128 KiB always fits. `Compressor` is a `std.Io.Writer`; `finish` writes the last block and the
//! checksum and returns the plain byte count; `writer.flush()` hands on the current block. Apart from where `flush`
//! falls, a frame depends only on its bytes and preset, never on the write sizes: a contiguous request of up to 32 KiB
//! always fits, out of a side buffer when the open block has no room, and a full block is written only once more bytes
//! come or the frame ends. Without a flush it takes at most `compressBound` of its length. `init` sets a type up in
//! place and assumes it stays there while `reader` or `writer` is used; on `ReadFailed`, `err` holds the reason. A
//! nonzero dictionary ID is `DictionaryUnsupported`; a content checksum is always verified. `output` past the returned
//! length, and all of it after an error, is unspecified. The window is 512 KiB for `fast`, else 2 MiB.

const std = @import("std");
const copy = @import("../kernel/copy.zig");
const wrongCall = @import("../kernel/wrong_call.zig").wrongCall;
const engine = @import("../engine/zstd/decode.zig");
const stream_reader = @import("../stream/reader.zig");
const stream_writer = @import("../stream/writer.zig");
const zenc = @import("../engine/zstd/encode.zig");
const match = @import("../engine/zstd/match.zig");
const price = @import("../engine/zstd/price.zig");
const Preset = @import("../engine/encode.zig").Preset;

pub const SliceError = engine.Error;

pub const DecompressOptions = stream_reader.Options;

pub const DecompressError = SliceError || stream_reader.Error || error{ReadFailed};

const MAX_WINDOW_LOG = 23;

pub const SliceDecoder = struct {
    tables: engine.Tables = .{},

    pub fn decode(self: *SliceDecoder, input: []const u8, output: []u8) SliceError!usize {
        copy.requireApart(input, output);
        return engine.decodeSlice(&self.tables, input, output);
    }
};

const format = @This();
const BLOCK_MAX = engine.BLOCK_MAX;
const HEADER_MAX = 18;
const MIN_INPUT = 8;

pub const Decompressor = struct {
    const Self = @This();
    const WINDOW_MAX: u64 = @as(u64, 1) << MAX_WINDOW_LOG;
    const PORCH = 2 * BLOCK_MAX;
    const RING = @max(WINDOW_MAX, BLOCK_MAX) + BLOCK_MAX;
    const END = PORCH + RING + engine.SLACK;
    pub const DecompressOptions = format.DecompressOptions;
    pub const DecompressError = format.DecompressError;

    reader: std.Io.Reader,
    err: ?format.DecompressError,
    source: *std.Io.Reader,
    options: format.DecompressOptions,
    phase: Phase,
    deferred: ?format.DecompressError,
    frames: u64,
    frame: engine.Frame,
    frame_out: u64,
    total_out: u64,
    slid_at: u64,
    hash: std.hash.XxHash64,
    state: engine.Entropy,
    pos: usize,
    ring_end: usize,
    prefix: usize,
    ext_start: usize,
    ext_end: usize,
    tables: engine.Tables,
    staging: stream_reader.Staging(MIN_INPUT),
    block: [BLOCK_MAX]u8,
    buffer: [END]u8 align(64),

    const Phase = enum { frame, block, done };

    const face = stream_reader.Face(Self, fill, makeRoom);

    pub fn init(self: *Self, input: *std.Io.Reader, options: format.DecompressOptions) void {
        self.reader = .{ .vtable = &face.vtable, .buffer = &self.buffer, .seek = PORCH, .end = PORCH };
        self.err = null;
        const small = input.buffer.len < MIN_INPUT;
        self.deferred = if (small and options.trailing_data == .leave) error.InputBufferTooSmall else null;
        self.source = self.staging.open(input);
        self.options = options;
        self.phase = .frame;
        self.frames = 0;
        self.total_out = 0;
        self.slid_at = std.math.maxInt(u64);
        self.pos = PORCH;
        self.ring_end = END;
        self.prefix = PORCH;
        self.ext_start = PORCH;
        self.ext_end = PORCH;
    }

    fn inputError(e: anyerror) format.DecompressError {
        return if (e == error.EndOfStream) error.Truncated else error.ReadFailed;
    }

    fn wrap(self: *Self, gap: usize) format.DecompressError!void {
        const r = &self.reader;
        const unread = r.end - r.seek;
        if (unread + gap > PORCH) return error.PeekTooLarge;
        const start = PORCH - gap;
        @memmove(self.buffer[start - unread .. start], self.buffer[r.seek..r.end]);
        r.seek = start - unread;
        r.end = start;
        self.ext_start = self.prefix;
        self.ext_end = self.pos;
        self.prefix = start;
        self.pos = start;
    }

    fn slide(self: *Self, to: usize) format.DecompressError!void {
        const r = &self.reader;
        const ring = self.ring_end - self.frame.block_max;
        const history_len = @min(self.pos - self.prefix, ring - PORCH);
        const keep = @max(history_len, r.end - r.seek);
        if (keep > ring - to) return error.PeekTooLarge;
        const from = self.pos - keep;
        @memmove(self.buffer[to..][0..keep], self.buffer[from..self.pos]);
        r.seek = r.seek - from + to;
        r.end = r.end - from + to;
        self.pos = to + keep;
        self.prefix = self.pos - history_len;
        self.ext_start = self.prefix;
        self.ext_end = self.prefix;
    }

    fn wraps(self: *const Self) bool {
        return self.reader.end - self.reader.seek + self.ring_end - self.pos <= PORCH;
    }

    fn moveOn(self: *Self) format.DecompressError!void {
        return if (self.wraps()) self.wrap(self.ring_end - self.pos) else self.slide(0);
    }

    fn fill(self: *Self, _: []u8) std.Io.Reader.Error!usize {
        if (self.phase == .done) return error.EndOfStream;
        const r = &self.reader;
        if (r.seek == 0 and r.end == r.buffer.len) return face.fail(self, error.PeekTooLarge);
        self.showAll();
        const start = self.total_out;
        while (self.total_out == start and self.phase != .done) {
            const step = switch (self.phase) {
                .frame => self.nextFrame(),
                .block => self.nextBlock(),
                .done => unreachable,
            };
            step catch |e| {
                if (e == error.PeekTooLarge) self.showUnread() else if (self.total_out > start) self.deferred = e else return face.fail(self, e);
                return 0;
            };
        }
        return if (self.total_out == start) error.EndOfStream else 0;
    }

    fn showUnread(self: *Self) void {
        const r = &self.reader;
        r.buffer = self.buffer[r.seek..r.end];
        r.end -= r.seek;
        r.seek = 0;
    }

    fn showAll(self: *Self) void {
        const r = &self.reader;
        if (r.end != r.buffer.len) return;
        const from = @intFromPtr(r.buffer.ptr) - @intFromPtr(&self.buffer);
        r.seek += from;
        r.end += from;
        r.buffer = self.buffer[0..@max(self.ring_end, r.end)];
    }

    fn nextFrame(self: *Self) format.DecompressError!void {
        const src = self.source;
        const magic_bytes = src.peek(4) catch |e| {
            if (e == error.ReadFailed) return error.ReadFailed;
            if (src.bufferedLen() == 0 and self.frames > 0) {
                self.phase = .done;
                return;
            }
            return if (self.frames == 0) error.Truncated else self.trailing();
        };
        const magic = std.mem.readInt(u32, magic_bytes[0..4], .little);
        if (magic == engine.MAGIC) {
            if (self.reader.end - self.reader.seek > PORCH) return error.PeekTooLarge;
            var bytes: [HEADER_MAX]u8 = undefined;
            src.readSliceAll(bytes[0..5]) catch |e| return inputError(e);
            const len = engine.headerLen(bytes[4]);
            src.readSliceAll(bytes[5..len]) catch |e| return inputError(e);
            const head = try engine.frameHeader(bytes[0..len]);
            if (head.window > WINDOW_MAX) return error.WindowTooLarge;
            self.ring_end = PORCH + @max(@as(usize, @intCast(head.window)), BLOCK_MAX) + head.block_max;
            if (self.pos + head.block_max > self.ring_end) try self.wrap(0);
            self.reader.buffer = self.buffer[0..@max(self.ring_end, self.reader.end)];
            self.frame = head;
            self.frame_out = 0;
            self.state = .{};
            self.hash = std.hash.XxHash64.init(0);
            self.prefix = self.pos;
            self.ext_start = self.pos;
            self.ext_end = self.pos;
            self.frames += 1;
            self.phase = .block;
            return;
        }
        if (magic & engine.SKIPPABLE_MASK == engine.SKIPPABLE) {
            const head = src.take(8) catch |e| return inputError(e);
            const size = std.mem.readInt(u32, head[4..8], .little);
            src.discardAll(size) catch |e| return inputError(e);
            self.frames += 1;
            return;
        }
        if (self.frames == 0) return error.BadHeader;
        return self.trailing();
    }

    fn trailing(self: *Self) format.DecompressError!void {
        if (self.options.trailing_data == .reject) return error.TrailingData;
        self.phase = .done;
    }

    fn history(self: *Self) engine.History {
        const window: usize = @intCast(self.frame.window);
        const near = self.pos - self.prefix;
        if (near >= window) return .{ .lowest = self.pos - window };
        const far = @min(self.ext_end - self.ext_start, window - near);
        return .{ .lowest = self.prefix, .ext = self.buffer[self.ext_end - far .. self.ext_end] };
    }

    fn obtain(self: *Self, n: usize) format.DecompressError![]const u8 {
        const src = self.source;
        if (n <= src.buffer.len) return src.peek(n) catch |e| inputError(e);
        src.readSliceAll(self.block[0..n]) catch |e| return inputError(e);
        return self.block[0..n];
    }

    fn release(self: *Self, bytes: []const u8) void {
        if (bytes.ptr != &self.block) self.source.toss(bytes.len);
    }

    fn nextBlock(self: *Self) format.DecompressError!void {
        const src = self.source;
        if (self.pos + self.frame.block_max > self.ring_end) {
            const rare = self.slid_at == std.math.maxInt(u64) or self.total_out - self.slid_at >= 8 * self.frame.window;
            if (rare and self.wraps()) {
                try self.slide(PORCH);
                self.slid_at = self.total_out;
            } else try self.moveOn();
        }
        const head_bytes = src.take(3) catch |e| return inputError(e);
        const block = engine.blockHeader(head_bytes[0..3]);
        if (block.kind == 3) return error.BadBlock;
        if (block.size > self.frame.block_max) return error.BadBlock;
        const before = self.pos;
        switch (block.kind) {
            0 => {
                src.readSliceAll(self.buffer[before..][0..block.size]) catch |e| return inputError(e);
                self.pos += block.size;
            },
            1 => {
                const bytes = try self.obtain(1);
                copy.dist1Broadcast32(self.buffer[before..][0..block.size], bytes[0]);
                self.release(bytes);
                self.pos += block.size;
            },
            2 => {
                const out = self.buffer[0 .. self.ring_end + engine.SLACK];
                const head_len = @min(block.size, 5);
                var head: [5]u8 = undefined;
                @memcpy(head[0..head_len], src.peek(head_len) catch |e| return inputError(e));
                const section = try engine.literalsLength(head[0..head_len], block.size);
                const lits = try self.obtain(section);
                const placed = try engine.decodeLiterals(&self.tables, &self.state, head[0..head_len], lits, out, before, self.history(), self.frame.block_max);
                self.release(lits);
                const rest = block.size - section;
                const seqs = try self.obtain(rest);
                self.pos = try engine.decodeSequences(&self.tables, &self.state, seqs, out, before, self.history(), placed);
                self.release(seqs);
            },
            3 => unreachable,
        }
        const made = self.pos - before;
        if (self.frame.checksum) self.hash.update(self.buffer[before..self.pos]);
        self.frame_out += made;
        const room = self.options.max_output_bytes - self.total_out;
        if (made > room) {
            self.total_out = self.options.max_output_bytes;
            self.reader.end = before + @as(usize, @intCast(room));
            return error.OutputLimitExceeded;
        }
        self.total_out += made;
        self.reader.end = self.pos;
        if (!block.last) return;
        if (self.frame.content) |c| if (c != self.frame_out) return error.ContentSizeMismatch;
        if (self.frame.checksum) {
            const sum = src.take(4) catch |e| return inputError(e);
            if (@as(u32, @truncate(self.hash.final())) != std.mem.readInt(u32, sum[0..4], .little)) return error.ChecksumMismatch;
        }
        self.phase = .frame;
    }

    fn makeRoom(self: *Self, capacity: usize) std.Io.Reader.RebaseError!void {
        self.showAll();
        if (capacity > PORCH) return;
        self.moveOn() catch return;
    }
};

pub const CompressOptions = stream_writer.Options;

pub const CompressError = std.Io.Writer.Error;

pub fn compressBound(len: usize) usize {
    const head: usize = if (len < 256) 6 else if (len < 65536 + 256) 7 else if (len <= std.math.maxInt(u32)) 10 else FRAME_HEAD_MAX;
    const parts = if (len < BLOCK_MAX) 1 else len / BLOCK_MAX * zenc.SEGMENTS + @max(1, zenc.segmentsIn(len % BLOCK_MAX));
    return len +| (head + parts * BLOCK_HEAD + CHECKSUM_LEN);
}

const FRAME_HEAD_MAX = 14;
const BLOCK_HEAD = 3;
const CHECKSUM_LEN = 4;

const COMPRESS_WINDOW_LOG_MAX = 21;
const COMPRESS_RING = (1 << COMPRESS_WINDOW_LOG_MAX) + BLOCK_MAX;

const POSITION_LIMIT = 1 << 31;
const POSITION_KEEP = 1 << 22;

comptime {
    std.debug.assert(COMPRESS_WINDOW_LOG_MAX <= match.POSITION_BITS);
    std.debug.assert(POSITION_KEEP > COMPRESS_RING and POSITION_LIMIT + COMPRESS_RING + BLOCK_MAX < 1 << 32);
}
const SEQ_MAX = BLOCK_MAX / 4;
const PART_BYTES = [3]u32{ 0, 512, 256 };
const CARRY_MAX = 32768;
const CARRY_MIN = 4096;

fn windowLog(preset: Preset) u5 {
    return switch (preset) {
        .fast => 19,
        .even => 21,
        .dense => 21,
    };
}

fn sameBytes(bytes: []const u8) bool {
    const word: u64 = @as(u64, bytes[0]) * 0x0101010101010101;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        if (std.mem.readInt(u64, bytes[i..][0..8], .little) != word) return false;
    }
    for (bytes[i..]) |b| if (b != bytes[0]) return false;
    return true;
}

const SMALL_LIMIT = [6]u32{ 1024, 2048, 4096, 8192, 16384, BLOCK_MAX };

const SMALL_MIN = [3][6]u32{
    .{ 6, 5, 0, 0, 0, 0 },
    .{ 5, 5, 5, 5, 6, 0 },
    .{ 5, 5, 5, 5, 5, 0 },
};

const SMALL_SHAPES = .{
    .{ Preset.fast, 8, 6 },   .{ Preset.fast, 10, 6 }, .{ Preset.fast, 12, 6 }, .{ Preset.fast, 12, 5 },
    .{ Preset.fast, 8, 5 },   .{ Preset.fast, 10, 5 }, .{ Preset.even, 8, 5 },  .{ Preset.even, 10, 5 },
    .{ Preset.even, 12, 5 },  .{ Preset.even, 14, 5 }, .{ Preset.even, 14, 6 }, .{ Preset.dense, 14, 5 },
    .{ Preset.dense, 16, 5 },
};

comptime {
    @setEvalBranchQuota(4000);
    for (SMALL_LIMIT) |limit| std.debug.assert(std.math.isPowerOfTwo(limit));
    for (std.enums.values(Preset)) |preset| for (0..18) |k| {
        const n = 1 << k;
        const search = if (preset == .dense and n <= price.MAX) .even else preset;
        const least = smallMin(search, n);
        if (least == 0) continue;
        for ([_]u32{ least, if (preset == .fast and n <= SMALL_LIMIT[0]) 5 else least }) |m| {
            for (SMALL_SHAPES) |s| {
                if (search == s[0] and smallLog(preset, n) == s[1] and m == s[2]) break;
            } else @compileError("a small block has no shape");
        }
    };
}

fn presetIndex(p: Preset) usize {
    return switch (p) {
        .fast => 0,
        .even => 1,
        .dense => 2,
    };
}

fn smallMin(preset: Preset, n: u32) u32 {
    for (SMALL_LIMIT, 0..) |limit, i| {
        if (n <= limit) return SMALL_MIN[presetIndex(preset)][i];
    }
    return 0;
}

const VALUE_RUNS = 6;

fn eightByteValues(bytes: []const u8) bool {
    if (bytes.len < 64) return false;
    const first: @Vector(56, u8) = bytes[0..56].*;
    const equal8: u56 = @bitCast(@as(@Vector(56, u8), bytes[8..64].*) == first);
    const equal4: u56 = @bitCast(@as(@Vector(56, u8), bytes[4..60].*) == first);
    const runs8 = equal8 & (equal8 >> 1) & (equal8 >> 2) & (equal8 >> 3);
    const runs4 = equal4 & (equal4 >> 1) & (equal4 >> 2) & (equal4 >> 3);
    return @popCount(runs8 & ~runs4) >= VALUE_RUNS;
}

const VALUE = 8;
const VALUE_VIEW = VALUE + 32;
const VALUE_PLACES = 4;
const VALUE_VOTES = 2;
const VALUE_TRIAL = 128;
const VALUE_MISSED = 64;

fn valuesAt(bytes: *const [VALUE_VIEW]u8) bool {
    const equal: u32 = @bitCast(@as(@Vector(32, u8), bytes[VALUE..].*) == @as(@Vector(32, u8), bytes[0..32].*));
    const pairs = equal & equal >> 1;
    const fours = pairs & pairs >> 2;
    const sixes = fours & pairs >> 4;
    return fours & fours >> VALUE & fours >> 2 * VALUE != 0 and sixes == 0;
}

fn firstValues(bytes: []const u8) ?u32 {
    const part = bytes.len / VALUE_PLACES;
    if (part < VALUE_VIEW + VALUE_TRIAL) return null;
    var votes: usize = 0;
    var found: usize = undefined;
    for (0..VALUE_PLACES) |place| {
        if (!valuesAt(bytes[part * place ..][0..VALUE_VIEW])) continue;
        if (votes == 0) found = part * place;
        votes += 1;
    }
    if (votes < VALUE_VOTES) return null;
    var at = found -| part;
    while (at < found and !valuesAt(bytes[at..][0..VALUE_VIEW])) at += 32;
    return @intCast(@min(at, found));
}

noinline fn parseValues(search: anytype, h: *const match.History, start: u32, n: u32, first: u32, store: *match.Store) u32 {
    const end = start + n;
    const block = h.prefix(start)[0..n];
    var at = first + VALUE_TRIAL;
    const anchor = search.parse(h, start, start + at, store);
    if (store.rep[0] == VALUE or anchor + VALUE_MISSED > start + at) return search.parse(h, anchor, end, store);
    while (!std.mem.eql(u8, block[at..][0..4], block[at - VALUE ..][0..4])) {
        at += 1;
        if (at + 4 > n) return search.parse(h, anchor, end, store);
    }
    const len: u32 = @intCast(match.count(block[at..].ptr, block[at - VALUE ..].ptr, n - at));
    store.add(block[anchor - start .. at], VALUE, len);
    return search.parse(h, start + at + len, end, store);
}

fn smallLog(preset: Preset, n: u32) u32 {
    const bits: u32 = 32 - @clz(@as(u32, @max(n, 2)) - 1);
    const want = if (preset == .even) bits else bits + 1;
    return std.math.clamp(want + (want & 1), 8, 16);
}

const FastFinder = match.Fast(14, 6);
const DoubleFinder = match.Double(17, 16, 6);
const LazyFinder = match.Lazy(15, 6);
const LongKeyFinder = match.Lazy(15, 7);
const ShortKeyFinder = match.Lazy(15, 5);
const SHORT_CHECK_PERIOD = 64;
const SHORT_MIN_MATCHES = 64;
const SHORT_FIRST_CHECKS = 8;
const UNPLEDGED = std.math.maxInt(u64);
const SMALL_ROOM = @sizeOf(DoubleFinder);
const TABLES_SIZE = @max(@sizeOf(FastFinder), @sizeOf(DoubleFinder), @sizeOf(LazyFinder));

comptime {
    std.debug.assert(@sizeOf(LongKeyFinder) == @sizeOf(LazyFinder) and @offsetOf(LongKeyFinder, "key") == @offsetOf(LazyFinder, "key"));
    std.debug.assert(@sizeOf(ShortKeyFinder) == @sizeOf(LazyFinder) and @offsetOf(ShortKeyFinder, "key") == @offsetOf(LazyFinder, "key"));
}
const TABLES_ALIGN = @max(@alignOf(FastFinder), @alignOf(DoubleFinder), @alignOf(LazyFinder), @alignOf(price.Parser));

pub const SliceEncoder = stream_writer.SliceEncoder(Compressor);

pub const Compressor = struct {
    pub const CompressOptions = format.CompressOptions;
    pub const CompressError = format.CompressError;

    writer: std.Io.Writer,
    output: *std.Io.Writer,
    preset: Preset,
    header_written: bool,
    entropy: zenc.Entropy,
    rep: [3]u32,
    hash: std.hash.XxHash64,
    total: u64,
    window: u32,
    ring_len: u32,
    prefix_lo: u32,
    prefix_base: u32,
    ext_lo: u32,
    ext_base: u32,
    block_start: u32,
    carried: u32,
    carrying: bool,
    short_key: bool,
    blocks: u32,
    pledged: u64,
    tables: [TABLES_SIZE]u8 align(TABLES_ALIGN),
    split: zenc.Split,
    seqs: [SEQ_MAX]zenc.Sequence,
    codes: [SEQ_MAX]zenc.Code,
    lits: [BLOCK_MAX + 32]u8,
    block: [BLOCK_MAX + 1024]u8,
    carry: [CARRY_MAX]u8,
    ring: [COMPRESS_RING + 32]u8,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain, .flush = flush, .rebase = rebase };

    pub fn init(self: *Compressor, output: *std.Io.Writer, options: format.CompressOptions) format.CompressError!void {
        self.output = output;
        self.preset = options.preset;
        self.header_written = false;
        self.entropy.huf_valid = false;
        self.entropy.ll.mode = .predefined;
        self.entropy.ml.mode = .predefined;
        self.entropy.of.mode = .predefined;
        self.rep = .{ 1, 4, 8 };
        self.hash = std.hash.XxHash64.init(0);
        self.total = 0;
        self.window = @as(u32, 1) << windowLog(options.preset);
        self.ring_len = self.window + BLOCK_MAX;
        self.prefix_lo = 0;
        self.prefix_base = 0;
        self.ext_lo = 0;
        self.ext_base = 0;
        self.block_start = 0;
        self.carried = 0;
        self.carrying = false;
        self.short_key = false;
        self.blocks = 0;
        self.pledged = UNPLEDGED;
        self.writer = .{ .vtable = &vtable, .buffer = self.ring[0..BLOCK_MAX], .end = 0 };
    }

    pub fn pledge(self: *Compressor, size: u64) void {
        if (self.writer.vtable != &vtable or self.header_written or self.writer.end != 0) wrongCall("pledge comes after init and before the first write");
        self.pledged = size;
    }

    pub fn finish(self: *Compressor) format.CompressError!u64 {
        if (self.writer.vtable != &vtable) return error.WriteFailed;
        errdefer self.close();
        try self.absorb();
        try self.compressPending(true);
        var sum: [CHECKSUM_LEN]u8 = undefined;
        std.mem.writeInt(u32, &sum, @truncate(self.hash.final()), .little);
        try self.output.writeAll(&sum);
        self.close();
        return self.total;
    }

    fn close(self: *Compressor) void {
        self.writer = stream_writer.CLOSED;
    }

    fn parent(w: *std.Io.Writer) *Compressor {
        return @alignCast(@fieldParentPtr("writer", w));
    }

    fn writeHeader(self: *Compressor, single: ?u64) format.CompressError!void {
        var head: [FRAME_HEAD_MAX]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], engine.MAGIC, .little);
        var len: usize = 5;
        const pledged: ?u64 = if (self.pledged == UNPLEDGED) null else self.pledged;
        const segment: ?u64 = single orelse if (pledged) |size| (if (size <= self.window) size else null) else null;
        if (segment) |size| {
            if (size < 256) {
                head[4] = 0x20 | 0x04;
                head[5] = @intCast(size);
                len = 6;
            } else if (size < 65536 + 256) {
                head[4] = 0x60 | 0x04;
                std.mem.writeInt(u16, head[5..7], @intCast(size - 256), .little);
                len = 7;
            } else {
                head[4] = 0xA0 | 0x04;
                std.mem.writeInt(u32, head[5..9], @intCast(size), .little);
                len = 9;
            }
        } else {
            head[5] = @as(u8, windowLog(self.preset) - 10) << 3;
            len = 6;
            if (pledged) |size| {
                if (size <= std.math.maxInt(u32)) {
                    head[4] = 0x80 | 0x04;
                    std.mem.writeInt(u32, head[6..10], @intCast(size), .little);
                    len = 10;
                } else {
                    head[4] = 0xC0 | 0x04;
                    std.mem.writeInt(u64, head[6..14], size, .little);
                    len = 14;
                }
            } else head[4] = 0x04;
        }
        try self.output.writeAll(head[0..len]);
        self.header_written = true;
    }

    fn history(self: *Compressor) match.History {
        return .{ .ring = &self.ring, .prefix_lo = self.prefix_lo, .prefix_base = self.prefix_base, .ext_lo = self.ext_lo, .ext_base = self.ext_base, .window = self.window, .base = @as([*]u8, &self.ring) - self.prefix_base };
    }

    inline fn whole(self: *Compressor, comptime Finder: type) *Finder {
        return @ptrCast(&self.tables);
    }

    inline fn finder(self: *Compressor, comptime Finder: type) *Finder {
        comptime std.debug.assert(@sizeOf(Finder) <= SMALL_ROOM and @alignOf(Finder) <= TABLES_ALIGN);
        return @ptrCast(&self.tables);
    }

    fn compressSmall(self: *Compressor, preset: Preset, h: *const match.History, n: u32, store: *match.Store) u32 {
        const log = smallLog(self.preset, n);
        const values = preset == .fast and n <= SMALL_LIMIT[0] and eightByteValues(h.prefix(0)[0..n]);
        const m: u32 = if (values) 5 else smallMin(preset, n);
        inline for (SMALL_SHAPES) |s| {
            if (preset == s[0] and log == s[1] and m == s[2]) return self.parseSmall(s, h, n, store);
        }
        unreachable;
    }

    noinline fn parseSmall(self: *Compressor, comptime shape: anytype, h: *const match.History, n: u32, store: *match.Store) u32 {
        const t = self.finder(switch (shape[0]) {
            .fast => match.Fast(shape[1], shape[2]),
            .even => match.Double(shape[1], shape[1], shape[2]),
            else => match.Lazy(shape[1] - 4, shape[2]),
        });
        t.clear();
        if (shape[0] == .even and shape[2] > 5) {
            const Small = struct {
                finder: @TypeOf(t),
                fn parse(search: @This(), past: *const match.History, from: u32, to: u32, out: *match.Store) u32 {
                    return search.finder.parse(false, past, from, to, out);
                }
            };
            if (firstValues(h.prefix(0)[0..n])) |first| return parseValues(Small{ .finder = t }, h, 0, n, first, store);
        }
        return if (shape[0] == .dense) t.parse(false, false, h, 0, n, store) else t.parse(false, h, 0, n, store);
    }

    fn denseSmall(self: *Compressor, h: *const match.History, n: u32) ?[]const u8 {
        const half = self.block.len / 2;
        @memset(self.ring[n..][0..4], 0);
        var store = self.emptyStore();
        const quick = self.compressSmall(.even, h, n, &store);
        const first = self.codeSmall(h, n, quick, &store, self.block[0..half]);
        const draft: price.Draft = .{ .seqs = self.seqs[0..store.n], .lits = self.lits[0..store.lit_len], .size = if (first) |body| body.len else n };
        store = self.emptyStore();
        const cheap = self.finder(price.Parser).parse(h.prefix(0), n, draft, &store);
        const second = self.codeSmall(h, n, cheap, &store, self.block[half..]) orelse return first;
        if (first) |body| if (body.len <= second.len) return body;
        return second;
    }

    fn codeSmall(self: *Compressor, h: *const match.History, n: u32, anchor: u32, store: *match.Store, out: []u8) ?[]const u8 {
        self.keepTail(store, h.prefix(anchor)[0 .. n - anchor]);
        const block: zenc.Sequences = .{ .items = self.seqs[0..store.n], .codes = &self.codes, .long = store.long, .long_at = store.long_at };
        var next: zenc.Entropy = undefined;
        const size = zenc.encodeBlock(&self.entropy, &next, self.lits[0..store.lit_len], block, null, zenc.DENSE_CODED_FROM, out) orelse return null;
        return if (size < n) out[0..size] else null;
    }

    fn keyedParse(self: *Compressor, two: bool, h: *const match.History, start: u32, n: u32, store: *match.Store) u32 {
        return if (self.short_key) self.rowParse(ShortKeyFinder, false, two, h, start, n, store) else self.denseParse(two, h, start, n, store);
    }

    fn turnKey(self: *Compressor, seqs: []const zenc.Sequence) bool {
        if (self.blocks >= SHORT_FIRST_CHECKS and self.blocks % SHORT_CHECK_PERIOD != 0) return false;
        if (self.whole(LazyFinder).key.long) return false;
        const matches: u64 = seqs.len;
        var short: u64 = 0;
        for (seqs) |q| short += @intFromBool(q.ml_base <= 3);
        const turn = if (self.short_key) short * 10 < matches * 7 else matches >= SHORT_MIN_MATCHES and short * 10 >= matches * 9;
        if (!turn) return false;
        self.short_key = !self.short_key;
        self.whole(LazyFinder).clear();
        return true;
    }

    fn denseParse(self: *Compressor, two: bool, h: *const match.History, start: u32, n: u32, store: *match.Store) u32 {
        const state = self.whole(LazyFinder);
        const tally = state.key.counting;
        if (state.key.long) return if (tally) self.rowParse(LongKeyFinder, true, two, h, start, n, store) else self.rowParse(LongKeyFinder, false, two, h, start, n, store);
        return if (tally) self.rowParse(LazyFinder, true, two, h, start, n, store) else self.rowParse(LazyFinder, false, two, h, start, n, store);
    }

    fn rowParse(self: *Compressor, comptime Finder: type, comptime tally: bool, two: bool, h: *const match.History, start: u32, n: u32, store: *match.Store) u32 {
        const t = self.whole(Finder);
        return if (two) t.parse(true, tally, h, start, start + n, store) else t.parse(false, tally, h, start, start + n, store);
    }

    fn compressPending(self: *Compressor, last: bool) format.CompressError!void {
        const input = self.writer.buffer[0..self.writer.end];
        const n: u32 = @intCast(input.len);
        if (n == 0 and !last) return;
        const after = self.total + n;
        if (self.pledged != UNPLEDGED and (after > self.pledged or (last and after != self.pledged))) return error.WriteFailed;
        const single = last and !self.header_written;
        const small = single and smallMin(self.preset, n) != 0;
        if (!self.header_written) {
            try self.writeHeader(if (last) n else null);
            if (!small) switch (self.preset) {
                .fast => self.whole(FastFinder).clear(),
                .even => self.whole(DoubleFinder).clear(),
                .dense => self.whole(LazyFinder).clear(),
            };
        }
        self.hash.update(input);
        self.total = after;
        if (n > 0 and sameBytes(input)) {
            try self.writeBlock(last, 1, n, input[0..1]);
        } else if (n > 0 and single and self.preset == .dense and n <= price.MAX) {
            const h = self.history();
            try self.writeCoded(last, input, self.denseSmall(&h, n));
        } else if (n > 0) {
            try self.codeBlock(input, small, single, last);
        } else try self.writeCoded(last, input, null);
        self.block_start += n;
        self.nextRoom();
    }

    fn codeBlock(self: *Compressor, input: []const u8, small: bool, single: bool, last: bool) format.CompressError!void {
        const n: u32 = @intCast(input.len);
        const h = self.history();
        var store = self.emptyStore();
        const anchor = if (small) self.compressSmall(self.preset, &h, n, &store) else self.parse(&h, n, last, &store);
        self.keepTail(&store, input[anchor - self.block_start ..]);
        const block: zenc.Sequences = .{ .items = self.seqs[0..store.n], .codes = &self.codes, .long = store.long, .long_at = store.long_at };
        const parts = if (self.preset == .fast or single) 0 else zenc.planSplit(&self.split, self.lits[0..store.lit_len], block, n, PART_BYTES[presetIndex(self.preset)]);
        if (parts > 1) return self.writeParts(input, &store, parts, last);
        const counted = if (parts == 1) &self.split.sums[self.split.parts[0].row] else null;
        var trial: zenc.Entropy = undefined;
        const size = zenc.encodeBlock(&self.entropy, &trial, self.lits[0..store.lit_len], block, counted, zenc.CODED_FROM, &self.block) orelse n;
        if (size >= n) return self.writeCoded(last, input, null);
        if (!last) self.entropy = trial;
        self.rep = store.rep;
        return self.writeCoded(last, input, self.block[0..size]);
    }

    const Whole = struct {
        compressor: *Compressor,
        two: bool,

        fn parse(search: Whole, h: *const match.History, from: u32, to: u32, store: *match.Store) u32 {
            const self = search.compressor;
            if (self.preset == .dense) return self.keyedParse(search.two, h, from, to - from, store);
            return if (search.two) self.whole(DoubleFinder).parse(true, h, from, to, store) else self.whole(DoubleFinder).parse(false, h, from, to, store);
        }
    };

    fn parse(self: *Compressor, h: *const match.History, n: u32, last: bool, store: *match.Store) u32 {
        const start = self.block_start;
        const two = self.ext_lo < self.prefix_lo;
        if (self.preset == .fast) return if (two) self.whole(FastFinder).parse(true, h, start, start + n, store) else self.whole(FastFinder).parse(false, h, start, start + n, store);
        const search: Whole = .{ .compressor = self, .two = two };
        const values = if (store.rep[0] == VALUE) null else firstValues(h.prefix(start)[0..n]);
        var anchor = if (values) |first| parseValues(search, h, start, n, first, store) else search.parse(h, start, start + n, store);
        if (self.preset == .even) return anchor;
        defer self.blocks +%= 1;
        if (self.turnKey(self.seqs[0..store.n])) {
            store.* = self.emptyStore();
            anchor = if (values) |first| parseValues(search, h, start, n, first, store) else search.parse(h, start, start + n, store);
        }
        if (!last and !self.short_key and self.whole(LazyFinder).blockDone(self.seqs[0..store.n])) self.whole(LongKeyFinder).refill(h, start + n);
        return anchor;
    }

    fn emptyStore(self: *Compressor) match.Store {
        return .{ .seqs = &self.seqs, .lits = &self.lits, .rep = self.rep };
    }

    fn keepTail(self: *Compressor, store: *match.Store, tail: []const u8) void {
        @memcpy(self.lits[store.lit_len..][0..tail.len], tail);
        store.lit_len += tail.len;
    }

    fn writeCoded(self: *Compressor, last: bool, plain: []const u8, coded: ?[]const u8) format.CompressError!void {
        const body = coded orelse plain;
        return self.writeBlock(last, if (coded == null) 0 else 2, body.len, body);
    }

    fn writeBlock(self: *Compressor, last: bool, kind: u2, size: usize, body: []const u8) format.CompressError!void {
        try self.output.writeInt(u24, @intCast(@as(usize, @intFromBool(last)) | @as(usize, kind) << 1 | size << 3), .little);
        try self.output.writeAll(body);
    }

    fn writeParts(self: *Compressor, input: []const u8, store: *const match.Store, count: usize, last: bool) format.CompressError!void {
        const split = &self.split;
        var before: zenc.Part = .{ .seqs = 0, .lits = 0, .bytes = 0, .row = 0 };
        var decoder = self.rep;
        var parser = self.rep;
        var restated = false;
        for (split.parts[0..count], 0..) |part, k| {
            const seqs = self.seqs[before.seqs..part.seqs];
            var long: zenc.Long = .none;
            var long_at: usize = 0;
            if (store.long != .none and store.long_at >= before.seqs and store.long_at < part.seqs) {
                long = store.long;
                long_at = store.long_at - before.seqs;
            }
            const decoder_before = decoder;
            if (restated) zenc.restateOffsets(&decoder, &parser, seqs, long, long_at);
            var counted: zenc.Counts = undefined;
            if (!restated) split.counts(before.row, part.row, &counted);
            const block: zenc.Sequences = .{ .items = seqs, .codes = self.codes[before.seqs..part.seqs], .long = long, .long_at = long_at };
            var trial: zenc.Entropy = undefined;
            const plain = input[before.bytes..part.bytes];
            var coded: ?[]const u8 = null;
            if (zenc.encodeBlock(&self.entropy, &trial, self.lits[before.lits..part.lits], block, if (restated) null else &counted, zenc.CODED_FROM, &self.block)) |size| {
                if (size < plain.len) {
                    coded = self.block[0..size];
                    self.entropy = trial;
                }
            }
            if (coded == null) {
                if (restated) {
                    decoder = decoder_before;
                } else {
                    zenc.replayOffsets(&decoder, self.seqs[0..before.seqs], store.long, store.long_at);
                    parser = decoder;
                    zenc.replayOffsets(&parser, seqs, long, long_at);
                    restated = true;
                }
            }
            try self.writeCoded(last and k + 1 == count, plain, coded);
            before = part;
        }
        self.rep = if (restated) decoder else store.rep;
    }

    fn nextRoom(self: *Compressor) void {
        var at = self.block_start - self.prefix_base;
        if (at + BLOCK_MAX > self.ring_len) {
            self.ext_lo = self.prefix_lo;
            self.ext_base = self.prefix_base;
            self.prefix_lo = self.block_start;
            self.prefix_base = self.block_start;
            if (self.block_start >= POSITION_LIMIT) self.lowerPositions();
            at = 0;
        }
        if (self.ext_lo < self.prefix_lo) self.ext_lo = @max(self.ext_lo, self.ext_base + at + BLOCK_MAX);
        self.writer.buffer = self.ring[at..][0..BLOCK_MAX];
        self.writer.end = 0;
    }

    fn lowerPositions(self: *Compressor) void {
        const by = (self.block_start - POSITION_KEEP) & ~@as(u32, (1 << match.POSITION_BITS) - 1);
        self.block_start -= by;
        self.prefix_lo -= by;
        self.prefix_base -= by;
        self.ext_lo -= by;
        self.ext_base -= by;
        switch (self.preset) {
            .fast => self.whole(FastFinder).lower(by),
            .even => self.whole(DoubleFinder).lower(by),
            .dense => self.whole(LazyFinder).lower(by),
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) format.CompressError!usize {
        const self = parent(w);
        errdefer self.close();
        try self.absorb();
        return stream_writer.each(self, take, data, splat);
    }

    fn take(self: *Compressor, bytes: []const u8) format.CompressError!void {
        const w = &self.writer;
        var rest = bytes;
        while (rest.len > 0) {
            if (w.end == w.buffer.len) try self.compressPending(false);
            const n = @min(rest.len, w.buffer.len - w.end);
            @memcpy(w.buffer[w.end..][0..n], rest[0..n]);
            w.end += n;
            rest = rest[n..];
        }
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) format.CompressError!void {
        const self = parent(w);
        if (w.buffer.len - w.end >= capacity) return;
        if (preserve > 0 or capacity > BLOCK_MAX) return error.WriteFailed;
        {
            errdefer self.close();
            try self.absorb();
            if (w.end == w.buffer.len and capacity > CARRY_MAX) try self.compressPending(false);
        }
        if (w.buffer.len - w.end >= capacity) return;
        if (capacity > CARRY_MAX) return error.WriteFailed;
        self.carried = @intCast(w.end);
        self.carrying = true;
        w.buffer = self.carry[0..@max(capacity, CARRY_MIN)];
        w.end = 0;
    }

    fn absorb(self: *Compressor) format.CompressError!void {
        if (!self.carrying) return;
        const w = &self.writer;
        const n = w.end;
        self.carrying = false;
        w.buffer = self.ring[self.block_start - self.prefix_base ..][0..BLOCK_MAX];
        w.end = self.carried;
        try self.take(self.carry[0..n]);
    }

    fn flush(w: *std.Io.Writer) format.CompressError!void {
        const self = parent(w);
        errdefer self.close();
        try self.absorb();
        try self.compressPending(false);
    }
};

comptime {
    std.debug.assert(@sizeOf(SliceDecoder) == 26624);
    std.debug.assert(@sizeOf(Decompressor) == 8939904);
    std.debug.assert(@sizeOf(Compressor) == 5013952);
}

test {
    _ = @import("../engine/zstd/entropy.zig");
    _ = zenc;
    _ = match;
}

test "[regression] - [zstd reader]: a match past the window after a ring wrap is BadOffset" {
    const allocator = std.testing.allocator;
    var stream: std.Io.Writer.Allocating = .init(allocator);
    defer stream.deinit();
    const w = &stream.writer;
    try w.writeAll(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00 });
    var block: [1024]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(5023);
    for (0..140) |_| {
        rng.random().bytes(&block);
        try w.writeAll(&.{ @truncate(1024 << 3), @truncate(1024 >> 5), 0 });
        try w.writeAll(&block);
    }
    const state: zenc.Entropy = .{};
    var next: zenc.Entropy = undefined;
    const seqs = [_]zenc.Sequence{.{ .off_base = 2048 + 3, .lit_len = 0, .ml_base = 8 - zenc.MIN_MATCH }};
    var codes: [1]zenc.Code = undefined;
    var body: [64]u8 = undefined;
    const len = zenc.encodeBlock(&state, &next, "", .{ .items = &seqs, .codes = &codes }, null, zenc.CODED_FROM, &body).?;
    try w.writeAll(&.{ @truncate(1 | (2 << 1) | (len << 3)), @truncate(len >> 5), 0 });
    try w.writeAll(body[0..len]);
    const decoder = try allocator.create(Decompressor);
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream.written());
    decoder.init(&input, .{});
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.ReadFailed, decoder.reader.streamRemaining(&out.writer));
    try std.testing.expectEqual(@as(?DecompressError, error.BadOffset), decoder.err);
    try std.testing.expectEqual(@as(usize, 140 * 1024), out.written().len);
}

test "[property] - [zstd compressor]: a frame is the same whatever position it starts at, across the point where positions move down" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(Compressor);
    defer allocator.destroy(encoder);
    const decoder = try allocator.create(SliceDecoder);
    defer allocator.destroy(decoder);
    var rng = std.Random.DefaultPrng.init(32);
    const random = rng.random();
    var words: [512][10]u8 = undefined;
    for (&words) |*word| for (word) |*c| {
        c.* = random.intRangeAtMost(u8, 'a', 'z');
    };
    var text: [3 * 20_001]u8 = undefined;
    var filled: usize = 0;
    while (filled < text.len) {
        const word = words[random.uintLessThan(usize, words.len)][0 .. 4 + random.uintLessThan(usize, 7)];
        const n = @min(word.len, text.len - filled);
        @memcpy(text[filled..][0..n], word[0..n]);
        filled += n;
    }
    const plain = try allocator.alloc(u8, (1 << COMPRESS_WINDOW_LOG_MAX) + text.len);
    defer allocator.free(plain);
    const out = try allocator.alloc(u8, plain.len);
    defer allocator.free(out);
    @memset(plain[0 .. plain.len - text.len], 0);
    @memcpy(plain[plain.len - text.len ..], &text);
    for ([_]Preset{ .fast, .even, .dense }) |preset| {
        const window = @as(u32, 1) << windowLog(preset);
        const input = plain[plain.len - text.len - window ..];
        var frames: [2]std.Io.Writer.Allocating = .{ .init(allocator), .init(allocator) };
        defer for (&frames) |*frame| frame.deinit();
        for (&frames, [_]u32{ 0, POSITION_LIMIT - window }) |*frame, from| {
            try encoder.init(&frame.writer, .{ .preset = preset });
            encoder.block_start = from;
            encoder.prefix_lo = from;
            encoder.prefix_base = from;
            encoder.ext_lo = from;
            encoder.ext_base = from;
            try encoder.writer.writeAll(input[0..window]);
            for (0..3) |k| {
                try encoder.writer.writeAll(input[window + k * text.len / 3 ..][0 .. text.len / 3]);
                try encoder.writer.flush();
            }
            _ = try encoder.finish();
            try std.testing.expect(encoder.block_start < POSITION_LIMIT);
        }
        try std.testing.expectEqualSlices(u8, frames[0].written(), frames[1].written());
        try std.testing.expectEqual(input.len, try decoder.decode(frames[1].written(), out));
        try std.testing.expectEqualSlices(u8, input, out[0..input.len]);
    }
}

test "[edge] - [zstd compressor]: at fast a repeat is not taken across the end of the ring, whatever lies behind it" {
    const allocator = std.testing.allocator;
    const plain = try allocator.alloc(u8, 5 * BLOCK_MAX + 64);
    defer allocator.free(plain);
    for (plain, 0..) |*byte, i| byte.* = "abcd"[i % 4];
    @memcpy(plain[5 * BLOCK_MAX ..][0..8], "QRcdxxST");
    const compressor = try allocator.create(Compressor);
    defer allocator.destroy(compressor);
    @memset(std.mem.asBytes(compressor), 'x');
    var coded: std.Io.Writer.Allocating = .init(allocator);
    defer coded.deinit();
    try compressor.init(&coded.writer, .{ .preset = .fast });
    try compressor.writer.writeAll(plain);
    _ = try compressor.finish();

    const back = try allocator.alloc(u8, plain.len);
    defer allocator.free(back);
    var decoder: SliceDecoder = .{};
    try std.testing.expectEqual(plain.len, try decoder.decode(coded.written(), back));
    try std.testing.expectEqualSlices(u8, plain, back);
}

test "[unit] - [zstd compressor]: values of 8 bytes are found at most one step after they start, and only repeats shorter than a key count" {
    var bytes: [3000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(8);
    for (4 * (VALUE_VIEW + VALUE_TRIAL)..bytes.len) |len| {
        prng.random().bytes(&bytes);
        const from = prng.random().uintLessThan(usize, len / 2);
        for (from..len) |i| bytes[i] = switch ((i - from) % VALUE) {
            0...2 => @truncate(37 * ((i - from) / VALUE)),
            else => |place| @intCast(place),
        };
        const first = firstValues(bytes[0..len]).?;
        try std.testing.expect(first + 3 * VALUE >= from and first < from + 32 + VALUE);
        try std.testing.expect(valuesAt(bytes[first..][0..VALUE_VIEW]));
        const part = len / VALUE_PLACES;
        const view = bytes[first..][0..VALUE_VIEW].*;
        prng.random().bytes(&bytes);
        for ([_]usize{ part, 3 * part }) |place| bytes[place..][0..VALUE_VIEW].* = view;
        const patch = firstValues(bytes[0..len]).?;
        try std.testing.expect(patch <= part and patch + 2 * VALUE >= part);
    }
    try std.testing.expectEqual(null, firstValues(bytes[bytes.len / 2 ..][0 .. 4 * (VALUE_VIEW + VALUE_TRIAL) - 1]));
    for (&bytes, 0..) |*byte, i| byte.* = if (i % VALUE < 2) prng.random().int(u8) else 'x';
    try std.testing.expectEqual(null, firstValues(&bytes));
    @memset(&bytes, 'x');
    try std.testing.expectEqual(null, firstValues(&bytes));
}

test "[edge] - [zstd compressor]: no match reaches past the window, where the ring still holds older bytes" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(Compressor);
    defer allocator.destroy(encoder);
    var noise: [3700]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(19);
    rng.random().bytes(&noise);
    for ([_]Preset{ .fast, .even, .dense }) |preset| {
        const window = @as(usize, 1) << windowLog(preset);
        const plain = try allocator.alloc(u8, window + 2 * BLOCK_MAX);
        defer allocator.free(plain);
        @memset(plain, 0);
        @memcpy(plain[2 * BLOCK_MAX - noise.len ..][0..noise.len], &noise);
        @memcpy(plain[plain.len - 3000 ..], noise[0..3000]);
        @memset(&encoder.seqs, .{ .off_base = 0, .lit_len = 0, .ml_base = 0 });
        var frame: std.Io.Writer.Allocating = .init(allocator);
        defer frame.deinit();
        try encoder.init(&frame.writer, .{ .preset = preset });
        try encoder.writer.writeAll(plain);
        _ = try encoder.finish();
        for (encoder.seqs) |q| try std.testing.expect(q.off_base <= window + 3);
    }
}

test "[unit] - [zstd compressor]: genome reads turn dense to its longer key after six blocks, and no match is lost there" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(Compressor);
    defer allocator.destroy(encoder);
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    var genome: [20_000]u8 = undefined;
    for (&genome) |*base| base.* = "ACGT"[r.uintLessThan(usize, 4)];
    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    try encoder.init(&frame.writer, .{ .preset = .dense });
    var sizes: [8]usize = undefined;
    for (&sizes, 0..) |*size, k| {
        const before = frame.written().len;
        for (0..160) |_| {
            try encoder.writer.writeAll(genome[r.uintLessThan(usize, genome.len - 100)..][0..100]);
            try encoder.writer.writeByte('\n');
        }
        try encoder.writer.flush();
        size.* = frame.written().len - before;
        try std.testing.expectEqual(k >= 5, encoder.whole(LazyFinder).key.long);
    }
    try std.testing.expect(sizes[6] * 4 < sizes[5] * 5);
}
