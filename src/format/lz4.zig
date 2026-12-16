//! LZ4 frames and bare blocks. Input and output of a call must not overlap (asserted); past a returned length, and
//! after an error, `output` is unspecified. The reader can stop inside a block, so it holds 64 KiB of history for
//! blocks of any size, and gives bytes out before the check behind them. It asks `input` for more only when it has
//! nothing to return, and a `peek` or `fill` of up to 64 KiB always fits. `err` holds the reason of a `ReadFailed`.
//! After the end the input stands behind the last frame, unless its buffer is under 4 bytes. `init` sets the reader up
//! in place and assumes it stays there while it is used.

const std = @import("std");
const copy = @import("../kernel/copy.zig");
const decode = @import("../engine/lz4/decode.zig");
const encode = @import("../engine/lz4/encode.zig");
const Fast = @import("../engine/search.zig").Fast(encode.Sequences);
const Even = @import("../engine/search/even.zig").Even(encode.Sequences, 4);
const Dense = @import("../engine/search/dense.zig").Dense(encode.Sequences);
const Preset = @import("../engine/encode.zig").Preset;
const Xxh32 = @import("../kernel/xxh32.zig").Xxh32;
const stream_reader = @import("../stream/reader.zig");

pub const DecompressOptions = stream_reader.Options;

pub const SliceError = decode.Error || error{
    BadHeader,
    BadBlock,
    DictionaryUnsupported,
    ChecksumMismatch,
    ContentSizeMismatch,
    TrailingData,
};

pub const DecompressError = SliceError || stream_reader.Error || error{ReadFailed};

const MAGIC: u32 = 0x184D2204;
const SKIPPABLE: u32 = 0x184D2A50;
const STORED: u32 = 1 << 31;
const HISTORY = 1 << 16;
const BUFFER = 170 << 10;
const LEAST_ROOM = 4 << 10;
const MIN_INPUT = 4;

pub const SliceDecoder = struct {
    pub fn decode(_: *SliceDecoder, input: []const u8, output: []u8) SliceError!usize {
        std.debug.assert(copy.apart(input, output));
        var source: std.Io.Reader = .fixed(input);
        var plain: std.Io.Reader = .{ .vtable = source.vtable, .buffer = output, .seek = 0, .end = 0 };
        var frames: Frames = .init(&source, &plain, .{ .max_output_bytes = output.len });
        while (frames.phase != .done) frames.step() catch |e| return @errorCast(e);
        return plain.end;
    }
};

const format = @This();

pub const Decompressor = struct {
    const Self = @This();
    pub const DecompressOptions = format.DecompressOptions;
    pub const DecompressError = format.DecompressError;

    reader: std.Io.Reader,
    err: ?format.DecompressError,
    deferred: ?format.DecompressError,
    staging: stream_reader.Staging(MIN_INPUT),
    frames: Frames,
    buffer: [BUFFER]u8,

    const vtable: std.Io.Reader.VTable = .{
        .stream = stream,
        .discard = discard,
        .readVec = readVec,
        .rebase = rebase,
    };

    pub fn init(self: *Self, input: *std.Io.Reader, options: format.DecompressOptions) void {
        self.reader = .{ .vtable = &vtable, .buffer = &self.buffer, .seek = 0, .end = 0 };
        self.err = null;
        const source = self.staging.open(input);
        self.deferred = if (source != input and options.trailing_data == .leave) error.InputBufferTooSmall else null;
        self.frames = .init(source, &self.reader, options);
    }

    fn parent(r: *std.Io.Reader) *Self {
        return @alignCast(@fieldParentPtr("reader", r));
    }

    fn fail(self: *Self, e: format.DecompressError) error{ReadFailed} {
        self.err = e;
        return error.ReadFailed;
    }

    fn fill(self: *Self) std.Io.Reader.Error!void {
        if (self.err != null) return error.ReadFailed;
        if (self.deferred) |e| return self.fail(e);
        const start = self.frames.total;
        while (self.frames.total == start) {
            if (self.frames.phase == .done) return error.EndOfStream;
            self.frames.step() catch |e| {
                if (self.frames.total == start) return self.fail(e);
                self.deferred = e;
            };
        }
    }

    fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        _ = data;
        try parent(r).fill();
        return 0;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        if (r.seek == 0 and r.end == r.buffer.len) {
            const n = try w.write(limit.slice(r.buffer));
            r.seek += n;
            return n;
        }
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
        if (self.err != null) return error.ReadFailed;
        self.frames.slide();
        if (r.buffer.len - r.seek < capacity and self.frames.phase != .done) return self.fail(error.PeekTooLarge);
    }
};

const Search = struct {
    memory: [@max(@sizeOf(Fast), @sizeOf(Even), @sizeOf(Dense))]u8 align(ALIGN) = undefined,

    const ALIGN = @max(@alignOf(Fast), @alignOf(Even), @alignOf(Dense));

    fn of(self: *Search, comptime Kind: type) *Kind {
        return @ptrCast(@alignCast(&self.memory));
    }
};

pub const BlockError = decode.Error;

pub const BlockDecoder = struct {
    pub fn decodeBlock(_: *const BlockDecoder, block: []const u8, output: []u8) BlockError!usize {
        return decode.block(block, output);
    }
};

pub const blockBound = encode.blockBound;

pub const BlockEncoder = struct {
    search: Search = .{},

    pub fn compressBlock(
        self: *BlockEncoder,
        input: []const u8,
        output: []u8,
        preset: Preset,
    ) error{OutputTooSmall}!usize {
        std.debug.assert(copy.apart(input, output));
        if (output.len < blockBound(input.len)) return error.OutputTooSmall;
        var sink: encode.Sequences = .{ .at = output.ptr };
        switch (preset) {
            .fast => self.search.of(Fast).block(input, &sink),
            inline .even, .dense => |kind| {
                const search = self.search.of(if (kind == .even) Even else Dense);
                search.begin(input.len);
                search.block(input, 0, &sink);
            },
        }
        return sink.at - output.ptr;
    }
};

const Frames = struct {
    const Phase = enum { frame, block, coded, stored, block_end, done };

    source: *std.Io.Reader,
    plain: *std.Io.Reader,
    options: DecompressOptions,
    phase: Phase = .frame,
    any_frame: bool = false,
    linked: bool = undefined,
    has_block_check: bool = undefined,
    has_check: bool = undefined,
    declared: u64 = undefined,
    given: u64 = undefined,
    total: u64 = 0,
    block_max: usize = undefined,
    block_left: usize = undefined,
    coded_left: usize = undefined,
    oldest: usize = 0,
    check: Xxh32 = undefined,
    block_check: Xxh32 = undefined,
    part: decode.Part = undefined,

    fn init(source: *std.Io.Reader, plain: *std.Io.Reader, options: DecompressOptions) Frames {
        return .{ .source = source, .plain = plain, .options = options };
    }

    fn step(self: *Frames) DecompressError!void {
        return switch (self.phase) {
            .frame => self.nextFrame(),
            .block => self.nextBlock(),
            .coded => self.decodeSome(),
            .stored => self.copySome(),
            .block_end => self.endBlock(),
            .done => unreachable,
        };
    }

    fn inputError(e: std.Io.Reader.Error) DecompressError {
        return if (e == error.EndOfStream) error.Truncated else error.ReadFailed;
    }

    fn word(self: *Frames) DecompressError!u32 {
        const bytes = self.source.take(4) catch |e| return inputError(e);
        return std.mem.readInt(u32, bytes[0..4], .little);
    }

    fn nextFrame(self: *Frames) DecompressError!void {
        const src = self.source;
        const bytes = src.peek(4) catch |e| {
            if (e == error.ReadFailed) return error.ReadFailed;
            if (!self.any_frame) return error.Truncated;
            if (src.bufferedLen() != 0) return self.trailing();
            self.phase = .done;
            return;
        };
        const magic = std.mem.readInt(u32, bytes[0..4], .little);
        if (magic == MAGIC) {
            src.toss(4);
            try self.header();
            self.phase = .block;
        } else if (magic & ~@as(u32, 15) == SKIPPABLE) {
            src.toss(4);
            src.discardAll(try self.word()) catch |e| return inputError(e);
        } else return if (self.any_frame) self.trailing() else error.BadHeader;
        self.any_frame = true;
    }

    fn trailing(self: *Frames) DecompressError!void {
        if (self.options.trailing_data == .reject) return error.TrailingData;
        self.phase = .done;
    }

    fn header(self: *Frames) DecompressError!void {
        const src = self.source;
        var bytes: [2 + 8 + 4 + 1]u8 = undefined;
        src.readSliceAll(bytes[0..1]) catch |e| return inputError(e);
        const flags = bytes[0];
        if (flags & 0xC2 != 0x40) return error.BadHeader;
        src.readSliceAll(bytes[1..2]) catch |e| return inputError(e);
        const code = bytes[1] >> 4;
        if (bytes[1] & 0x8F != 0 or code < 4) return error.BadHeader;
        const has_size = flags & 8 != 0;
        const has_dictionary = flags & 1 != 0;
        const len = 2 + 8 * @as(usize, @intFromBool(has_size)) + 4 * @as(usize, @intFromBool(has_dictionary));
        src.readSliceAll(bytes[2 .. len + 1]) catch |e| return inputError(e);
        if (@as(u8, @truncate(Xxh32.hash(bytes[0..len]) >> 8)) != bytes[len]) return error.BadHeader;
        if (has_dictionary and !std.mem.allEqual(u8, bytes[len - 4 .. len], 0)) return error.DictionaryUnsupported;
        self.linked = flags & 0x20 == 0;
        self.has_block_check = flags & 0x10 != 0;
        self.has_check = flags & 4 != 0;
        self.declared = if (has_size) std.mem.readInt(u64, bytes[2..10], .little) else 0;
        self.block_max = @as(usize, 1) << @intCast(8 + 2 * code);
        self.given = 0;
        self.check = .init();
        self.oldest = self.plain.end;
    }

    fn nextBlock(self: *Frames) DecompressError!void {
        const r = self.plain;
        const head = try self.word();
        if (head == 0) {
            if (self.declared != 0 and self.declared != self.given) return error.ContentSizeMismatch;
            if (self.has_check and try self.word() != self.check.final()) return error.ChecksumMismatch;
            self.phase = .frame;
            return;
        }
        self.coded_left = head & ~STORED;
        if (self.coded_left > self.block_max) return error.BadBlock;
        self.block_left = self.block_max;
        self.block_check = .init();
        if (!self.linked) {
            self.oldest = r.end;
            if (r.seek == r.end or r.buffer.len - r.end < @min(self.block_max, BUFFER - HISTORY)) self.slide();
        }
        if (head & STORED != 0) {
            self.phase = if (self.coded_left == 0) .block_end else .stored;
            return;
        }
        self.part.step = .token;
        self.phase = .coded;
    }

    fn endBlock(self: *Frames) DecompressError!void {
        if (self.has_block_check and try self.word() != self.block_check.final()) return error.ChecksumMismatch;
        self.phase = .block;
    }

    fn atHand(self: *Frames) DecompressError![]const u8 {
        const held = self.source.buffered();
        const enough = held.len != 0 or (self.phase == .coded and self.part.step == .match);
        const bytes = if (enough) held else self.source.peekGreedy(1) catch |e| return inputError(e);
        return bytes[0..@min(bytes.len, self.coded_left)];
    }

    fn room(self: *Frames) DecompressError![]u8 {
        const r = self.plain;
        const allowed: usize = @intCast(@min(self.block_left, self.options.max_output_bytes - self.total));
        if (allowed == 0) return r.buffer[r.end..r.end];
        if (r.buffer.len - r.end < LEAST_ROOM) self.slide();
        if (r.end == r.buffer.len) return error.PeekTooLarge;
        return r.buffer[r.end..][0..@min(r.buffer.len - r.end, allowed)];
    }

    fn moved(self: *Frames, coded: []const u8, plain: []const u8) void {
        if (self.has_block_check) self.block_check.update(coded);
        if (self.has_check) self.check.update(plain);
        self.source.toss(coded.len);
        self.coded_left -= coded.len;
        self.plain.end += plain.len;
        self.block_left -= plain.len;
        self.given += plain.len;
        self.total += plain.len;
    }

    fn decodeSome(self: *Frames) DecompressError!void {
        const output = try self.room();
        const input = try self.atHand();
        const part = &self.part;
        part.history = self.plain.buffer[self.oldest..].ptr;
        part.in = input.ptr;
        part.in_end = input.ptr + input.len;
        part.out = output.ptr;
        part.out_end = output.ptr + output.len;
        const stop = part.run();
        self.moved(input[0 .. part.in - input.ptr], output[0 .. part.out - output.ptr]);
        switch (try stop) {
            .input => if (self.coded_left == 0) {
                if (part.step != .distance) return error.BadBlock;
                self.phase = .block_end;
            },
            .output => {
                if (self.block_left == 0) return error.BadBlock;
                if (self.total == self.options.max_output_bytes) return error.OutputLimitExceeded;
            },
        }
    }

    fn copySome(self: *Frames) DecompressError!void {
        const input = try self.atHand();
        const output = try self.room();
        if (output.len == 0) return error.OutputLimitExceeded;
        const n = @min(input.len, output.len);
        @memcpy(output[0..n], input[0..n]);
        self.moved(input[0..n], output[0..n]);
        if (!self.linked) self.oldest = self.plain.end;
        if (self.coded_left == 0) self.phase = .block_end;
    }

    fn slide(self: *Frames) void {
        const r = self.plain;
        const from = @min(r.seek, @max(self.oldest, r.end -| HISTORY));
        if (from == 0) return;
        @memmove(r.buffer[0 .. r.end - from], r.buffer[from..r.end]);
        r.seek -= from;
        r.end -= from;
        self.oldest -|= from;
    }
};

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(Decompressor) == 174_432);
        std.debug.assert(@sizeOf(BlockEncoder) == 262_784);
    }
}

test {
    _ = decode;
    _ = encode;
    _ = @import("../engine/search.zig");
    _ = @import("../engine/search/even.zig");
    _ = @import("../engine/search/dense.zig");
    _ = @import("../kernel/xxh32.zig");
}
