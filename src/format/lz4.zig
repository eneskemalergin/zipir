//! LZ4 frames and bare blocks. Input and output of a call must not overlap (asserted); `output` past a returned length,
//! and after an error, is unspecified. The reader can stop inside a block, so it holds 64 KiB of history for blocks of
//! any size, and gives bytes out before the check behind them. It asks `input` for more only when it has nothing to
//! return, and a `peek` or `fill` of up to 64 KiB always fits. A stored block that stands alone goes straight to a read
//! of 4 KiB or more. `err` says why a read failed. After the end the input stands behind the last frame, unless its
//! buffer is under 4 bytes. `Compressor` writes one frame in blocks of 64 KiB, each alone at `fast` and referring to
//! the 64 KiB before it at `even` and `dense`. Its bytes depend on the plain bytes, the options and `writer.flush()`
//! only, which ends the block at hand and does not flush `output`. A frame takes at most `compressBound`, and 4 bytes
//! more for each flush. A contiguous request of up to 32 KiB always fits, unless it asks to keep bytes. The first block
//! of `even` and `dense` waits for a byte more or the end, as the search is set up for a frame's length if it ends
//! there. Unless `output` has room for it, a coded block lies in the part of the window out of every match's reach, and
//! `GAP` bytes before it make up for what coding may add. `init` sets a type up in place, where it must stay.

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
const stream_writer = @import("../stream/writer.zig");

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
        while (frames.phase != .done) frames.step("") catch |e| return @errorCast(e);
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

    fn fill(self: *Self, direct: []u8) std.Io.Reader.Error!usize {
        if (self.err != null) return error.ReadFailed;
        if (self.deferred) |e| return self.fail(e);
        const start = self.frames.total;
        while (self.frames.total == start) {
            if (self.frames.phase == .done) return error.EndOfStream;
            self.frames.step(direct) catch |e| {
                if (self.frames.total == start) return self.fail(e);
                self.deferred = e;
            };
        }
        return if (self.reader.bufferedLen() == 0) @intCast(self.frames.total - start) else 0;
    }

    fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        return parent(r).fill(data[0]);
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        if (r.seek == 0 and r.end == r.buffer.len) {
            const n = try w.write(limit.slice(r.buffer));
            r.seek += n;
            return n;
        }
        _ = try parent(r).fill("");
        return 0;
    }

    fn discard(r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        _ = try parent(r).fill("");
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

pub const CompressOptions = struct { preset: Preset = .even, checksum: bool = true };

pub const CompressError = std.Io.Writer.Error;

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

const BLOCK = 1 << 16;
const HEAD = 7;
const TAIL = 8;
const CODED = 4 + encode.blockBound(BLOCK);
const GAP = 320;
const STOP = GAP + 2 * BLOCK;
const CARRY = 32 << 10;

pub fn compressBound(len: usize) usize {
    return len +| (HEAD + 4 * (len / BLOCK + @intFromBool(len % BLOCK != 0)) + TAIL);
}

pub const SliceEncoder = stream_writer.SliceEncoder(Compressor);

pub const Compressor = struct {
    const Self = @This();
    pub const CompressOptions = format.CompressOptions;
    pub const CompressError = format.CompressError;

    writer: std.Io.Writer,
    output: *std.Io.Writer,
    options: format.CompressOptions,
    open: bool,
    begun: bool,
    total: u64,
    oldest: usize,
    start: usize,
    check: Xxh32,
    search: Search,
    window: [STOP + CARRY]u8,

    comptime {
        std.debug.assert(CODED <= STOP - BLOCK);
    }

    const vtable: std.Io.Writer.VTable = .{ .drain = drain, .flush = flush, .rebase = rebase };

    pub fn init(self: *Self, output: *std.Io.Writer, options: format.CompressOptions) format.CompressError!void {
        self.close();
        self.output = output;
        self.options = options;
        self.begun = false;
        self.total = 0;
        self.oldest = STOP - BLOCK;
        self.start = STOP - BLOCK;
        self.check = .init();
        var flags: u8 = 0x40;
        if (options.preset == .fast) flags |= 0x20;
        if (options.checksum) flags |= 4;
        const sum: u8 = @truncate(Xxh32.hash(&.{ flags, 0x40 }) >> 8);
        try output.writeAll(&(std.mem.toBytes(std.mem.nativeToLittle(u32, MAGIC)) ++ [_]u8{ flags, 0x40, sum }));
        self.open = true;
        self.writer = .{ .vtable = &vtable, .buffer = &.{}, .end = 0 };
        self.offer();
    }

    pub fn finish(self: *Self) format.CompressError!u64 {
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        while (self.writer.end != 0) try self.codePending(true);
        try self.output.writeInt(u32, 0, .little);
        if (self.options.checksum) try self.output.writeInt(u32, self.check.final(), .little);
        self.close();
        return self.total;
    }

    fn close(self: *Self) void {
        self.open = false;
        self.writer = .failing;
    }

    fn parent(w: *std.Io.Writer) *Self {
        return @alignCast(@fieldParentPtr("writer", w));
    }

    fn offer(self: *Self) void {
        const w = &self.writer;
        const usual = STOP - self.start - @intFromBool(self.options.preset == .fast);
        w.buffer = self.window[self.start..][0..@max(usual, w.end)];
    }

    fn code(self: *Self, plain: []const u8, last: bool) format.CompressError!void {
        const out = self.output;
        if (self.options.checksum) self.check.update(plain);
        self.total += plain.len;
        const direct = out.buffer.len - out.end >= CODED;
        const room: [*]u8 = if (direct) out.buffer[out.end..].ptr else &self.window;
        var sink: encode.Sequences = .{ .at = room + 4 };
        switch (self.options.preset) {
            .fast => self.search.of(Fast).block(plain, &sink),
            .even => self.codeLinked(Even, plain.len, last, &sink),
            .dense => self.codeLinked(Dense, plain.len, last, &sink),
        }
        const size = sink.at - (room + 4);
        if (size >= plain.len) {
            try out.writeInt(u32, @as(u32, @intCast(plain.len)) | STORED, .little);
            return out.writeAll(plain);
        }
        std.mem.writeInt(u32, room[0..4], @intCast(size), .little);
        if (direct) out.end += 4 + size else try out.writeAll(room[0 .. 4 + size]);
    }

    fn codeLinked(self: *Self, comptime Kind: type, len: usize, last: bool, sink: *encode.Sequences) void {
        const search = self.search.of(Kind);
        if (!self.begun) search.begin(if (last) len else std.math.maxInt(usize));
        self.begun = true;
        search.block(self.window[self.oldest .. self.start + len], self.start - self.oldest, sink);
    }

    fn codePending(self: *Self, last: bool) format.CompressError!void {
        const w = &self.writer;
        const n = @min(w.end, STOP - self.start);
        const carried = w.end - n;
        const next = self.start + n;
        try self.code(self.window[self.start..next], last and carried == 0);
        if (self.options.preset == .fast) {
            @memmove(self.window[self.start..][0..carried], self.window[next..][0..carried]);
        } else if (next < STOP) {
            self.start = next;
        } else {
            @memmove(self.window[GAP..][0 .. BLOCK + carried], self.window[GAP + BLOCK ..][0 .. BLOCK + carried]);
            if (self.options.preset == .dense and self.oldest == GAP) self.search.of(Dense).slide();
            self.oldest = GAP;
            self.start = GAP + BLOCK;
        }
        w.end = carried;
        self.offer();
    }

    fn take(self: *Self, bytes: []const u8) format.CompressError!usize {
        const w = &self.writer;
        var rest = bytes;
        while (rest.len != 0) {
            const at = self.start + w.end;
            if (at >= STOP) {
                try self.codePending(false);
            } else if (self.options.preset == .fast and w.end == 0 and rest.len >= BLOCK) {
                try self.code(rest[0..BLOCK], false);
                rest = rest[BLOCK..];
            } else {
                const n = @min(rest.len, STOP - at);
                @memcpy(self.window[at..][0..n], rest[0..n]);
                w.end += n;
                rest = rest[n..];
            }
        }
        return bytes.len;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) format.CompressError!usize {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        var taken: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| taken += try self.take(bytes);
        var parts: stream_writer.Splat = undefined;
        parts.init(data[data.len - 1], splat);
        while (parts.next()) |bytes| taken += try self.take(bytes);
        self.offer();
        return taken;
    }

    fn flush(w: *std.Io.Writer) format.CompressError!void {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        while (w.end != 0) try self.codePending(false);
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) format.CompressError!void {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        if (w.buffer.len - w.end >= capacity) return;
        if (preserve != 0) return error.WriteFailed;
        const first = !self.begun and self.options.preset != .fast;
        if (self.start + w.end >= @as(usize, STOP) + @intFromBool(first)) {
            errdefer self.close();
            try self.codePending(false);
        }
        const at = self.start + w.end;
        if (self.window.len - at < capacity) return error.WriteFailed;
        w.buffer = self.window[self.start..if (at == STOP) self.window.len else @max(STOP, at + capacity)];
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
    straight: bool = false,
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

    fn step(self: *Frames, direct: []u8) DecompressError!void {
        return switch (self.phase) {
            .frame => self.nextFrame(),
            .block => self.nextBlock(),
            .coded => self.decodeSome(),
            .stored => self.copySome(direct),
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

    fn allowed(self: *const Frames) usize {
        return @intCast(@min(self.block_left, self.options.max_output_bytes - self.total));
    }

    fn room(self: *Frames) DecompressError![]u8 {
        const r = self.plain;
        const most = self.allowed();
        if (most == 0) return r.buffer[r.end..r.end];
        if (r.buffer.len - r.end < LEAST_ROOM) self.slide();
        if (r.end == r.buffer.len) return error.PeekTooLarge;
        return r.buffer[r.end..][0..@min(r.buffer.len - r.end, most)];
    }

    fn moved(self: *Frames, coded: []const u8, plain: []const u8) void {
        if (self.has_block_check) self.block_check.update(coded);
        if (self.has_check) self.check.update(plain);
        self.source.toss(coded.len);
        self.coded_left -= coded.len;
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
        self.plain.end += part.out - output.ptr;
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

    fn copySome(self: *Frames, direct: []u8) DecompressError!void {
        const input = try self.atHand();
        const wanted = direct.len >= LEAST_ROOM or (self.straight and direct.len != 0);
        const straight = wanted and !self.linked and self.plain.bufferedLen() == 0;
        self.straight = straight and direct.len >= LEAST_ROOM;
        const output = if (straight) direct[0..@min(direct.len, self.allowed())] else try self.room();
        if (output.len == 0) return error.OutputLimitExceeded;
        const n = @min(input.len, output.len);
        @memcpy(output[0..n], input[0..n]);
        self.moved(input[0..n], output[0..n]);
        if (!straight) self.plain.end += n;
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
        std.debug.assert(@sizeOf(Compressor) == 427_072);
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
