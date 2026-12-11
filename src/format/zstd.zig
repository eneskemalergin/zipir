//! zstd (RFC 8878). `SliceDecoder.decode` decodes every frame in `input` (skippable ones skipped) into `output`, which
//! is also the history, accepts any window, and must not overlap `input` (asserted). `Decompressor` is a
//! `std.Io.Reader` with an 8 MiB window cap (`WindowTooLarge` past it); its workspace holds the cap plus three blocks,
//! of which a frame touches its own window plus at most two. A `peek` or `fill` of up to 128 KiB always fits.
//! `Compressor` is a `std.Io.Writer`; `finish` writes the last block and the checksum and returns the plain byte count;
//! `writer.flush()` ends the current block. Apart from where `flush` falls, a frame depends only on its bytes and
//! preset, never on the write sizes: a contiguous request of up to 32 KiB always fits, out of a side buffer when the
//! open block has no room, and a full block is written only once more bytes come or the frame ends. Without a flush it
//! takes at most `compressBound` of its length. `init` sets a type up in place and assumes it stays there while
//! `reader` or `writer` is used; on `ReadFailed`, `err` holds the reason. A nonzero dictionary ID is
//! `DictionaryUnsupported`; a content checksum is always verified. `output` past the returned length, and all of it
//! after an error, is unspecified. The window is 512 KiB for `fast`, else 2 MiB.

const std = @import("std");
const copy = @import("../kernel/copy.zig");
const engine = @import("../engine/zstd/decode.zig");
const stream_reader = @import("../stream/reader.zig");
const stream_writer = @import("../stream/writer.zig");
const zenc = @import("../engine/zstd/encode.zig");
const match = @import("../engine/zstd/match.zig");
const Preset = @import("../engine/encode.zig").Preset;

pub const SliceError = engine.Error;

pub const DecompressOptions = stream_reader.Options;

pub const DecompressError = SliceError || stream_reader.Error || error{ReadFailed};

const MAX_WINDOW_LOG = 23;

pub const SliceDecoder = struct {
    tables: engine.Tables = .{},

    pub fn decode(self: *SliceDecoder, input: []const u8, output: []u8) SliceError!usize {
        const in_start = @intFromPtr(input.ptr);
        const out_start = @intFromPtr(output.ptr);
        std.debug.assert(input.len == 0 or output.len == 0 or in_start + input.len <= out_start or out_start + output.len <= in_start);
        return engine.decodeSlice(&self.tables, input, output);
    }
};

const format = @This();
const BLOCK_MAX = engine.BLOCK_MAX;
const HEADER_MAX = 18;
const MIN_INPUT = 4;

pub const Decompressor = struct {
    const Self = @This();
    const WINDOW_MAX: u64 = @as(u64, 1) << MAX_WINDOW_LOG;
    const PORCH = BLOCK_MAX;
    const RING = @max(WINDOW_MAX, BLOCK_MAX) + BLOCK_MAX;
    const END = PORCH + RING + engine.SLACK;
    pub const DecompressOptions = format.DecompressOptions;
    pub const DecompressError = format.DecompressError;

    reader: std.Io.Reader,
    err: ?format.DecompressError,
    input: *std.Io.Reader,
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
    staged: bool,
    staging: Staging,
    block: [BLOCK_MAX]u8,
    buffer: [END]u8 align(64),

    const Phase = enum { frame, block, done, failed };

    const Staging = struct {
        reader: std.Io.Reader,
        buffer: [MIN_INPUT]u8,

        const staging_vtable: std.Io.Reader.VTable = .{ .stream = forward };

        fn init(self: *Staging) *std.Io.Reader {
            self.reader = .{ .vtable = &staging_vtable, .buffer = &self.buffer, .seek = 0, .end = 0 };
            return &self.reader;
        }

        fn forward(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const staging: *Staging = @alignCast(@fieldParentPtr("reader", r));
            const owner: *Self = @alignCast(@fieldParentPtr("staging", staging));
            return owner.input.stream(w, limit);
        }
    };

    const vtable: std.Io.Reader.VTable = .{
        .stream = stream,
        .discard = discard,
        .readVec = readVec,
        .rebase = rebase,
    };

    pub fn init(self: *Self, input: *std.Io.Reader, options: format.DecompressOptions) void {
        self.reader = .{ .vtable = &vtable, .buffer = &self.buffer, .seek = PORCH, .end = PORCH };
        self.err = null;
        self.input = input;
        const small = input.buffer.len < MIN_INPUT;
        self.deferred = if (small and options.trailing_data == .leave) error.InputBufferTooSmall else null;
        self.source = if (small) self.staging.init() else input;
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

    fn parent(r: *std.Io.Reader) *Self {
        return @alignCast(@fieldParentPtr("reader", r));
    }

    fn fail(self: *Self, e: format.DecompressError) error{ReadFailed} {
        self.phase = .failed;
        self.err = e;
        return error.ReadFailed;
    }

    fn fault(self: *Self, e: format.DecompressError, start: u64) std.Io.Reader.Error!void {
        if (self.total_out > start) {
            self.phase = .failed;
            self.deferred = e;
            return;
        }
        return self.fail(e);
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

    fn slide(self: *Self) format.DecompressError!void {
        const r = &self.reader;
        const span = self.ring_end - PORCH - self.frame.block_max;
        const history_len = @min(self.pos - self.prefix, span);
        const keep = @max(history_len, r.end - r.seek);
        if (keep > span) return error.PeekTooLarge;
        const from = self.pos - keep;
        @memmove(self.buffer[PORCH..][0..keep], self.buffer[from..self.pos]);
        r.seek = r.seek + PORCH - from;
        r.end = r.end + PORCH - from;
        self.pos = PORCH + keep;
        self.prefix = self.pos - history_len;
        self.ext_start = self.prefix;
        self.ext_end = self.prefix;
    }

    fn fill(self: *Self) std.Io.Reader.Error!void {
        if (self.deferred) |e| {
            self.deferred = null;
            return self.fail(e);
        }
        switch (self.phase) {
            .done => return error.EndOfStream,
            .failed => return error.ReadFailed,
            .frame, .block => {},
        }
        const start = self.total_out;
        while (self.total_out == start and self.phase != .done) {
            const step = switch (self.phase) {
                .frame => self.nextFrame(),
                .block => self.nextBlock(),
                .done, .failed => unreachable,
            };
            step catch |e| return self.fault(e, start);
        }
        if (self.total_out == start) return error.EndOfStream;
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
            var bytes: [HEADER_MAX]u8 = undefined;
            src.readSliceAll(bytes[0..5]) catch |e| return inputError(e);
            const len = headerLen(bytes[4]);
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

    fn headerLen(fhd: u8) usize {
        const single = fhd & 0x20 != 0;
        const fcs_code = fhd >> 6;
        const fcs: usize = if (fcs_code == 0) @intFromBool(single) else @as(usize, 1) << @intCast(fcs_code);
        return 5 + @as(usize, @intFromBool(!single)) + ([4]usize{ 0, 1, 2, 4 })[fhd & 3] + fcs;
    }

    fn history(self: *Self) engine.History {
        const window: usize = @intCast(self.frame.window);
        const near = self.pos - self.prefix;
        if (near >= window) return .{ .lowest = self.pos - window };
        const far = @min(self.ext_end - self.ext_start, window - near);
        return .{ .lowest = self.prefix, .ext = self.buffer[self.ext_end - far .. self.ext_end], .ext_wide = true };
    }

    fn obtain(self: *Self, n: usize) format.DecompressError![]const u8 {
        const src = self.source;
        if (n <= src.buffer.len) {
            self.staged = false;
            return src.peek(n) catch |e| inputError(e);
        }
        src.readSliceAll(self.block[0..n]) catch |e| return inputError(e);
        self.staged = true;
        return self.block[0..n];
    }

    fn release(self: *Self, n: usize) void {
        if (!self.staged) self.source.toss(n);
    }

    fn nextBlock(self: *Self) format.DecompressError!void {
        const src = self.source;
        if (self.pos + self.frame.block_max > self.ring_end) {
            const gap = self.ring_end - self.pos;
            const rare = self.slid_at == std.math.maxInt(u64) or self.total_out - self.slid_at >= 8 * self.frame.window;
            if (!rare and gap + self.reader.end - self.reader.seek <= PORCH) {
                try self.wrap(gap);
            } else {
                try self.slide();
                self.slid_at = self.total_out;
            }
        }
        const head_bytes = src.take(3) catch |e| return inputError(e);
        const block = engine.blockHeader(head_bytes[0..3]);
        if (block.kind == 3) return error.BadBlock;
        if (block.size > self.frame.block_max) return error.BadBlock;
        const before = self.pos;
        switch (block.kind) {
            0 => {
                const bytes = try self.obtain(block.size);
                @memcpy(self.buffer[before..][0..block.size], bytes);
                self.release(block.size);
                self.pos += block.size;
            },
            1 => {
                const bytes = try self.obtain(1);
                copy.dist1Broadcast32(self.buffer[before..][0..block.size], bytes[0]);
                self.release(1);
                self.pos += block.size;
            },
            2 => {
                const out = self.buffer[0 .. self.ring_end + engine.SLACK];
                const head_len = @min(block.size, 5);
                if (head_len > src.buffer.len) {
                    const whole = try self.obtain(block.size);
                    self.pos = try engine.decodeBlock(&self.tables, &self.state, whole, out, before, self.history(), self.frame.block_max);
                } else {
                    var head: [5]u8 = undefined;
                    @memcpy(head[0..head_len], src.peek(head_len) catch |e| return inputError(e));
                    const section = try engine.literalsLength(head[0..head_len], block.size);
                    const lits = try self.obtain(section);
                    const placed = try engine.decodeLiterals(&self.tables, &self.state, head[0..head_len], lits, out, before, self.frame.block_max);
                    self.release(section);
                    const rest = block.size - section;
                    const seqs = try self.obtain(rest);
                    self.pos = try engine.decodeSequences(&self.tables, &self.state, seqs, out, before, self.history(), placed);
                    self.release(rest);
                }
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

    fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        _ = data;
        try parent(r).fill();
        return 0;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = w;
        _ = limit;
        try parent(r).fill();
        return 0;
    }

    fn discard(r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        try parent(r).fill();
        const n = limit.minInt(r.end - r.seek);
        r.seek += n;
        return n;
    }

    fn rebase(r: *std.Io.Reader, capacity: usize) std.Io.Reader.RebaseError!void {
        const self = parent(r);
        if (self.phase == .failed) return error.ReadFailed;
        if (capacity > PORCH) return self.fail(error.PeekTooLarge);
        const moved = if (self.pos == self.ring_end) self.wrap(0) else self.slide();
        moved catch |e| return self.fail(e);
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

const DENSE_TRIAL_MAX = 4096;

const SMALL_LIMIT = [6]u32{ 1024, 2048, 4096, 8192, 16384, BLOCK_MAX };

const SMALL_MIN = [3][6]u32{
    .{ 6, 5, 0, 0, 0, 0 },
    .{ 5, 5, 5, 5, 6, 0 },
    .{ 5, 5, 5, 5, 5, 0 },
};

const SMALL_SHAPES = .{
    .{ Preset.fast, 8, 6 },   .{ Preset.fast, 10, 6 },  .{ Preset.fast, 12, 6 },  .{ Preset.fast, 12, 5 },
    .{ Preset.fast, 8, 5 },   .{ Preset.fast, 10, 5 },  .{ Preset.even, 8, 5 },   .{ Preset.even, 10, 5 },
    .{ Preset.even, 12, 5 },  .{ Preset.even, 14, 5 },  .{ Preset.even, 16, 6 },  .{ Preset.dense, 8, 5 },
    .{ Preset.dense, 10, 5 }, .{ Preset.dense, 12, 5 }, .{ Preset.dense, 14, 5 }, .{ Preset.dense, 16, 5 },
};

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

fn smallLog(n: u32) u32 {
    const bits: u32 = 32 - @clz(@max(n, 2) - 1);
    const want = bits + 1;
    return std.math.clamp(want + (want & 1), 8, 16);
}

const Parse = struct {
    anchor: u32,
    n: u32,
    long: zenc.Long,
    long_at: u32,
    seqs: [DENSE_TRIAL_MAX]zenc.Sequence,

    fn save(self: *Parse, anchor: u32, store: *const match.Store) void {
        std.debug.assert(store.n <= self.seqs.len);
        self.anchor = anchor;
        self.n = @intCast(store.n);
        self.long = store.long;
        self.long_at = @intCast(store.long_at);
        @memcpy(self.seqs[0..store.n], store.seqs[0..store.n]);
    }

    fn matches(self: *const Parse, anchor: u32, store: *const match.Store) bool {
        return self.anchor == anchor and self.n == store.n and self.long == store.long and self.long_at == store.long_at and
            std.mem.eql(u8, std.mem.sliceAsBytes(self.seqs[0..store.n]), std.mem.sliceAsBytes(store.seqs[0..store.n]));
    }
};

const Kept = struct {
    entropy: [2]zenc.Entropy,
    rep: [3]u32,
    size: u32,
    slot: u1,
    block: [BLOCK_MAX]u8,
    parses: [2]Parse,
};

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
const KEPT_AT = std.mem.alignForward(usize, SMALL_ROOM, @alignOf(Kept));
const TABLES_SIZE = @max(@sizeOf(FastFinder), @sizeOf(DoubleFinder), @sizeOf(LazyFinder), KEPT_AT + @sizeOf(Kept));

comptime {
    std.debug.assert(@sizeOf(LongKeyFinder) == @sizeOf(LazyFinder) and @offsetOf(LongKeyFinder, "key") == @offsetOf(LazyFinder, "key"));
    std.debug.assert(@sizeOf(ShortKeyFinder) == @sizeOf(LazyFinder) and @offsetOf(ShortKeyFinder, "key") == @offsetOf(LazyFinder, "key"));
}
const TABLES_ALIGN = @max(@alignOf(FastFinder), @alignOf(DoubleFinder), @alignOf(LazyFinder), @alignOf(Kept));

pub const Compressor = struct {
    pub const CompressOptions = format.CompressOptions;
    pub const CompressError = format.CompressError;

    writer: std.Io.Writer,
    output: *std.Io.Writer,
    preset: Preset,
    open: bool,
    header_written: bool,
    entropy: zenc.Entropy,
    rep: [3]u32,
    hash: std.hash.XxHash64,
    total: u64,
    written: u64,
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
        self.open = true;
        self.header_written = false;
        self.entropy.huf_valid = false;
        self.entropy.started = false;
        self.entropy.ll.mode = .predefined;
        self.entropy.ml.mode = .predefined;
        self.entropy.of.mode = .predefined;
        self.rep = .{ 1, 4, 8 };
        self.hash = std.hash.XxHash64.init(0);
        self.total = 0;
        self.written = 0;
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
        std.debug.assert(self.open and !self.header_written and self.writer.end == 0);
        self.pledged = size;
    }

    pub fn finish(self: *Compressor) format.CompressError!u64 {
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        try self.absorb();
        try self.compressPending(true);
        if (self.header_written) {
            var sum: [CHECKSUM_LEN]u8 = undefined;
            std.mem.writeInt(u32, &sum, @truncate(self.hash.final()), .little);
            try self.output.writeAll(&sum);
        }
        self.close();
        return self.total;
    }

    fn close(self: *Compressor) void {
        self.open = false;
        self.writer = .failing;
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

    fn compressSmall(self: *Compressor, h: *const match.History, n: u32, store: *match.Store) u32 {
        const log = smallLog(n);
        const values = self.preset == .fast and n <= SMALL_LIMIT[0] and eightByteValues(h.prefix(0)[0..n]);
        const m: u32 = if (values) 5 else smallMin(self.preset, n);
        inline for (SMALL_SHAPES) |s| {
            if (self.preset == s[0] and log == s[1] and m == s[2]) return self.smallFinder(s[0], s[1], s[2], h, n, store);
        }
        unreachable;
    }

    fn smallFinder(self: *Compressor, comptime preset: Preset, comptime log: u32, comptime mm: u32, h: *const match.History, n: u32, store: *match.Store) u32 {
        switch (preset) {
            .fast => {
                const F = match.Fast(log, mm);
                const t = self.finder(F);
                t.clear();
                return t.compress(false, h, 0, n, store);
            },
            .even => {
                const D = match.Double(log, log, mm);
                const t = self.finder(D);
                t.clear();
                return t.compress(false, h, 0, n, store);
            },
            .dense => {
                const L = match.Lazy(log - 4, mm);
                const t = self.finder(L);
                t.clear();
                return t.compress(false, false, h, 0, n, store);
            },
        }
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
        return if (two) t.compress(true, tally, h, start, start + n, store) else t.compress(false, tally, h, start, start + n, store);
    }

    fn doubleFinder(self: *Compressor, comptime long_log: u32, comptime short_log: u32, comptime mm: u32, h: *const match.History, n: u32, store: *match.Store) u32 {
        const D = match.Double(long_log, short_log, mm);
        const t = self.finder(D);
        t.clear();
        return t.compress(false, h, 0, n, store);
    }

    fn evenParse(self: *Compressor, h: *const match.History, n: u32, store: *match.Store) u32 {
        const log = smallLog(n);
        inline for (.{ 8, 10, 12, 14 }) |l| {
            if (log == l) return self.doubleFinder(l, l, 5, h, n, store);
        }
        unreachable;
    }

    fn rivalParse(self: *Compressor, h: *const match.History, n: u32, store: *match.Store) u32 {
        const log = smallLog(n);
        inline for (.{ 8, 10, 12, 14 }) |l| {
            if (log == l) return self.doubleFinder(l, l, 4, h, n, store);
        }
        unreachable;
    }

    fn parseBlock(self: *Compressor, h: *const match.History, n: u32, anchor: u32, store: *match.Store, next: *zenc.Entropy) ?usize {
        const tail = h.prefix(anchor)[0 .. n - anchor];
        @memcpy(self.lits[store.lit_len..][0..tail.len], tail);
        store.lit_len += tail.len;
        const block: zenc.Sequences = .{ .items = self.seqs[0..store.n], .codes = &self.codes, .long = store.long, .long_at = store.long_at };
        const size = zenc.encodeBlock(&self.entropy, next, self.lits[0..store.lit_len], block, null, &self.block) orelse return null;
        return if (size < n) size else null;
    }

    fn consider(self: *Compressor, kept: *Kept, have: *bool, h: *const match.History, n: u32, anchor: u32, store: *match.Store) void {
        const slot: u1 = if (have.*) 1 - kept.slot else 0;
        const size = self.parseBlock(h, n, anchor, store, &kept.entropy[slot]) orelse return;
        if (have.* and size >= kept.size) return;
        @memcpy(kept.block[0..size], self.block[0..size]);
        kept.slot = slot;
        kept.rep = store.rep;
        kept.size = @intCast(size);
        have.* = true;
    }

    fn denseSingle(self: *Compressor, h: *const match.History, n: u32) ?*Kept {
        const kept: *Kept = @ptrCast(@alignCast(self.tables[KEPT_AT..][0..@sizeOf(Kept)]));
        var have = false;
        var store: match.Store = .{ .seqs = &self.seqs, .lits = &self.lits, .rep = self.rep };
        const small = self.compressSmall(h, n, &store);
        kept.parses[0].save(small, &store);
        self.consider(kept, &have, h, n, small, &store);
        store = .{ .seqs = &self.seqs, .lits = &self.lits, .rep = self.rep };
        const rival = self.rivalParse(h, n, &store);
        kept.parses[1].save(rival, &store);
        if (!kept.parses[0].matches(rival, &store)) self.consider(kept, &have, h, n, rival, &store);
        store = .{ .seqs = &self.seqs, .lits = &self.lits, .rep = self.rep };
        const even = self.evenParse(h, n, &store);
        if (!kept.parses[0].matches(even, &store) and !kept.parses[1].matches(even, &store)) self.consider(kept, &have, h, n, even, &store);
        return if (have) kept else null;
    }

    fn compressPending(self: *Compressor, last: bool) format.CompressError!void {
        const w = &self.writer;
        const n: u32 = @intCast(w.end);
        if (n == 0 and !last) return;
        if (self.pledged != UNPLEDGED) {
            const after = self.total + n;
            if (after > self.pledged or (last and after != self.pledged)) {
                self.close();
                return error.WriteFailed;
            }
        }
        const first = !self.header_written;
        const single = first and last;
        const small = single and smallMin(self.preset, n) != 0;
        if (first) {
            try self.writeHeader(if (last) n else null);
            if (!small) switch (self.preset) {
                .fast => self.whole(FastFinder).clear(),
                .even => self.whole(DoubleFinder).clear(),
                .dense => self.whole(LazyFinder).clear(),
            };
        }
        const input = w.buffer[0..n];
        self.hash.update(input);
        self.total += n;
        const start = self.block_start;
        var head: [BLOCK_HEAD]u8 = undefined;
        var body: []const u8 = input;
        var kind: u2 = 0;
        var written = false;
        if (n > 0 and sameBytes(input)) {
            kind = 1;
            body = input[0..1];
        } else if (n > 0) {
            const h = self.history();
            if (single and self.preset == .dense and n <= DENSE_TRIAL_MAX) {
                if (self.denseSingle(&h, n)) |k| {
                    kind = 2;
                    body = k.block[0..k.size];
                    self.entropy = k.entropy[k.slot];
                    self.rep = k.rep;
                }
            } else {
                var store: match.Store = .{ .seqs = &self.seqs, .lits = &self.lits, .rep = self.rep };
                const two = self.ext_lo < self.prefix_lo;
                var anchor = if (small) self.compressSmall(&h, n, &store) else switch (self.preset) {
                    .fast => if (two) self.whole(FastFinder).compress(true, &h, start, start + n, &store) else self.whole(FastFinder).compress(false, &h, start, start + n, &store),
                    .even => if (two) self.whole(DoubleFinder).compress(true, &h, start, start + n, &store) else self.whole(DoubleFinder).compress(false, &h, start, start + n, &store),
                    .dense => self.keyedParse(two, &h, start, n, &store),
                };
                if (!small and self.preset == .dense and self.turnKey(self.seqs[0..store.n])) {
                    store = .{ .seqs = &self.seqs, .lits = &self.lits, .rep = self.rep };
                    anchor = self.keyedParse(two, &h, start, n, &store);
                }
                if (self.preset == .dense and !last and !self.short_key) {
                    if (self.whole(LazyFinder).blockDone(self.seqs[0..store.n])) self.whole(LongKeyFinder).refill(&h, start + n);
                }
                if (!small) self.blocks +%= 1;
                const tail = h.prefix(anchor)[0 .. start + n - anchor];
                @memcpy(self.lits[store.lit_len..][0..tail.len], tail);
                store.lit_len += tail.len;
                var trial: zenc.Entropy = undefined;
                const block: zenc.Sequences = .{ .items = self.seqs[0..store.n], .codes = &self.codes, .long = store.long, .long_at = store.long_at };
                const parts = if (self.preset == .fast or single) 0 else zenc.planSplit(&self.split, self.lits[0..store.lit_len], block, n, PART_BYTES[presetIndex(self.preset)]);
                if (parts > 1) {
                    try self.writeParts(input, &store, parts, last);
                    written = true;
                } else if (zenc.encodeBlock(&self.entropy, &trial, self.lits[0..store.lit_len], block, if (parts == 1) &self.split.sums[self.split.parts[0].row] else null, &self.block)) |size| {
                    if (size < n) {
                        if (!last) self.entropy = trial;
                        self.rep = store.rep;
                        kind = 2;
                        body = self.block[0..size];
                    }
                }
            }
        }
        if (!written) {
            const size: u32 = if (kind == 1) n else @intCast(body.len);
            std.mem.writeInt(u24, &head, @intCast(@as(u32, @intFromBool(last)) | (@as(u32, kind) << 1) | (size << 3)), .little);
            try self.output.writeAll(&head);
            try self.output.writeAll(body);
            self.written += 3 + body.len;
        }
        self.block_start = start + n;
        self.nextRoom();
    }

    fn writeParts(self: *Compressor, input: []const u8, store: *const match.Store, count: usize, last: bool) format.CompressError!void {
        const split = &self.split;
        var before: zenc.Part = .{ .seqs = 0, .lits = 0, .bytes = 0, .row = 0 };
        var seen = self.rep;
        var made = self.rep;
        var apart = false;
        for (split.parts[0..count], 0..) |part, k| {
            const seqs = self.seqs[before.seqs..part.seqs];
            var long: zenc.Long = .none;
            var long_at: usize = 0;
            if (store.long != .none and store.long_at >= before.seqs and store.long_at < part.seqs) {
                long = store.long;
                long_at = store.long_at - before.seqs;
            }
            const seen_before = seen;
            if (apart) zenc.restateOffsets(&seen, &made, seqs, long, long_at);
            var counted: zenc.Counts = undefined;
            if (!apart) split.counts(before.row, part.row, &counted);
            const block: zenc.Sequences = .{ .items = seqs, .codes = self.codes[before.seqs..part.seqs], .long = long, .long_at = long_at };
            var trial: zenc.Entropy = undefined;
            var kind: u2 = 0;
            var body: []const u8 = input[before.bytes..part.bytes];
            if (zenc.encodeBlock(&self.entropy, &trial, self.lits[before.lits..part.lits], block, if (apart) null else &counted, &self.block)) |size| {
                if (size < body.len) {
                    kind = 2;
                    body = self.block[0..size];
                    self.entropy = trial;
                }
            }
            if (kind == 0) {
                if (apart) {
                    seen = seen_before;
                } else {
                    zenc.replayOffsets(&seen, self.seqs[0..before.seqs], store.long, store.long_at);
                    made = seen;
                    zenc.replayOffsets(&made, seqs, long, long_at);
                    apart = true;
                }
            }
            var head: [BLOCK_HEAD]u8 = undefined;
            const ends = last and k + 1 == count;
            std.mem.writeInt(u24, &head, @intCast(@as(u32, @intFromBool(ends)) | (@as(u32, kind) << 1) | (@as(u32, @intCast(body.len)) << 3)), .little);
            try self.output.writeAll(&head);
            try self.output.writeAll(body);
            self.written += 3 + body.len;
            before = part;
        }
        self.rep = if (apart) seen else store.rep;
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
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        try self.absorb();
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| consumed += try self.take(bytes);
        const pattern = data[data.len - 1];
        for (0..splat) |_| consumed += try self.take(pattern);
        return consumed;
    }

    fn take(self: *Compressor, bytes: []const u8) format.CompressError!usize {
        const w = &self.writer;
        var rest = bytes;
        while (rest.len > 0) {
            if (w.end == w.buffer.len) try self.compressPending(false);
            const n = @min(rest.len, w.buffer.len - w.end);
            @memcpy(w.buffer[w.end..][0..n], rest[0..n]);
            w.end += n;
            rest = rest[n..];
        }
        return bytes.len;
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) format.CompressError!void {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        if (w.buffer.len - w.end >= capacity) return;
        if (preserve > 0 or capacity > BLOCK_MAX) return error.WriteFailed;
        errdefer self.close();
        try self.absorb();
        if (w.end == w.buffer.len and capacity > CARRY_MAX) try self.compressPending(false);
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
        _ = try self.take(self.carry[0..n]);
    }

    fn flush(w: *std.Io.Writer) format.CompressError!void {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        try self.absorb();
        try self.compressPending(false);
        try self.output.flush();
    }
};

comptime {
    std.debug.assert(@sizeOf(SliceDecoder) == 26624);
    std.debug.assert(@sizeOf(Decompressor) == 8808832);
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
    const len = zenc.encodeBlock(&state, &next, "", .{ .items = &seqs, .codes = &codes }, null, &body).?;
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

test "[regression] - [zstd compressor]: a frame is the same whatever position it starts at, across the point where positions move down" {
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

test "[property] - [zstd compressor]: reads of a genome turn to the long key after six blocks, and the next block still finds its matches" {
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
