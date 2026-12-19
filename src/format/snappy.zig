//! Snappy's framing format, and bare blocks. Input and output of a call must not overlap (asserted); `output` past a
//! returned length, and after an error, is unspecified. `Decompressor` is a `std.Io.Reader` that gives out whole,
//! checked chunks only: all before a fault, nothing of the faulty one or of one past `max_output_bytes`, and `err`
//! holds the reason. A chunk's header is judged first, then its end, its content and its checksum. A coded chunk over
//! `CODED_MAX` bytes is `BadBlock`, as is any fault but `BadOffset` in a whole block. A `peek` or `fill` of up to
//! 64 KiB always fits. No bytes at all are an empty stream, and `trailing_data` has no effect: only another chunk can
//! follow. `Compressor` is a `std.Io.Writer`. A chunk ends after 64 KiB and at `writer.flush()`, which does not flush
//! `output`, never by the size of a write, and is stored unless it shrinks by an eighth; without a flush a stream takes
//! at most `compressBound`. A contiguous request of up to 32 KiB always fits. `init` sets a type up in place and
//! assumes it stays there. A bare block has no check, and `decodedSize` only reads the length it declares.
//! `compressBlock` gives the same bytes for the same input and preset, and `OutputTooSmall` exactly when `output` is
//! shorter than `blockBound`, which is the largest `usize` from 4 GiB on.

const std = @import("std");
const engine = @import("../engine/snappy/decode.zig");
const encode = @import("../engine/snappy/encode.zig");
const Crc32c = @import("../kernel/crc32c.zig").Crc32c;
const copy = @import("../kernel/copy.zig");
const Preset = @import("../engine/encode.zig").Preset;
const stream_reader = @import("../stream/reader.zig");
const stream_writer = @import("../stream/writer.zig");

pub const SliceError = error{ Truncated, BadHeader, BadBlock, BadOffset, ChecksumMismatch, OutputLimitExceeded };

pub const DecompressOptions = stream_reader.Options;

pub const DecompressError = SliceError || error{ PeekTooLarge, ReadFailed };

pub const CompressOptions = stream_writer.Options;

pub const CompressError = std.Io.Writer.Error;

pub fn compressBound(len: usize) usize {
    const chunks = len / PLAIN_MAX + @intFromBool(len % PLAIN_MAX != 0);
    return len +| (START.len + (HEADER + CHECKSUM) * chunks);
}

const format = @This();
const IDENTIFIER = "sNaPpY";
const START = "\xff\x06\x00\x00" ++ IDENTIFIER;
const PLAIN_MAX = 65536;
const CODED_MAX = 32 + PLAIN_MAX + PLAIN_MAX / 6;
const HEADER = 4;
const CHECKSUM = 4;
const PEEK_MAX = 65536;
const UNREAD_FAST = 4096;

const Chunk = struct {
    kind: enum { coded, stored, identifier, skipped },
    len: usize,

    fn read(header: [HEADER]u8, first: bool) SliceError!Chunk {
        const len = std.mem.readInt(u24, header[1..4], .little);
        const kind = header[0];
        if (kind == 0xff) return if (len == IDENTIFIER.len) .{ .kind = .identifier, .len = len } else error.BadHeader;
        if (first) return error.BadHeader;
        if (kind >= 0x80) return .{ .kind = .skipped, .len = len };
        const most: usize = switch (kind) {
            0 => CODED_MAX,
            1 => PLAIN_MAX,
            else => return error.BadBlock,
        };
        if (len < CHECKSUM or len > CHECKSUM + most) return error.BadBlock;
        return .{ .kind = if (kind == 0) .coded else .stored, .len = len };
    }
};

fn plainSize(coded: []const u8) SliceError!usize {
    const header = engine.readHeader(coded[CHECKSUM..]) catch return error.BadBlock;
    return if (header.size > PLAIN_MAX) error.BadBlock else header.size;
}

fn decodeChunk(coded: []const u8, output: []u8) SliceError!usize {
    const size = engine.block(coded[CHECKSUM..], output) catch |fault| return blockFault(fault);
    try check(coded[0..CHECKSUM], output[0..size]);
    return size;
}

fn blockFault(fault: engine.Error) SliceError {
    return switch (fault) {
        error.BadOffset, error.OutputLimitExceeded => |same| same,
        else => error.BadBlock,
    };
}

fn check(checksum: *const [CHECKSUM]u8, plain: []const u8) SliceError!void {
    if (masked(plain) != std.mem.readInt(u32, checksum, .little)) return error.ChecksumMismatch;
}

fn masked(plain: []const u8) u32 {
    return std.math.rotr(u32, Crc32c.hash(plain), 15) +% 0xa282ead8;
}

pub const SliceDecoder = struct {
    pub fn decode(_: *SliceDecoder, input: []const u8, output: []u8) SliceError!usize {
        std.debug.assert(copy.apart(input, output));
        var at: usize = 0;
        var made: usize = 0;
        while (at != input.len) {
            if (input.len - at < HEADER) return error.Truncated;
            const chunk = try Chunk.read(input[at..][0..HEADER].*, at == 0);
            at += HEADER;
            if (input.len - at < chunk.len) return error.Truncated;
            const body = input[at..][0..chunk.len];
            at += chunk.len;
            switch (chunk.kind) {
                .skipped => {},
                .identifier => if (!std.mem.eql(u8, body, IDENTIFIER)) return error.BadHeader,
                .coded => {
                    if (try plainSize(body) > output.len - made) return error.OutputLimitExceeded;
                    made += try decodeChunk(body, output[made..]);
                },
                .stored => {
                    const plain = body[CHECKSUM..];
                    if (plain.len > output.len - made) return error.OutputLimitExceeded;
                    @memcpy(output[made..][0..plain.len], plain);
                    try check(body[0..CHECKSUM], output[made..][0..plain.len]);
                    made += plain.len;
                },
            }
        }
        return made;
    }
};

pub const Decompressor = struct {
    const Self = @This();
    const BUFFER = CHECKSUM + CODED_MAX + PLAIN_MAX + UNREAD_FAST;
    pub const DecompressOptions = format.DecompressOptions;
    pub const DecompressError = format.DecompressError;

    reader: std.Io.Reader,
    err: ?format.DecompressError,
    input: *std.Io.Reader,
    max_output_bytes: u64,
    total_out: u64,
    phase: enum { start, chunks, done, failed },
    waiting: enum { nothing, chunk, block },
    header: [HEADER]u8,
    checksum: [CHECKSUM]u8,
    size: u32,
    left: u32,
    buffer: [BUFFER]u8 align(64),

    const vtable: std.Io.Reader.VTable = .{
        .stream = stream,
        .discard = discard,
        .readVec = readVec,
        .rebase = rebase,
    };

    pub fn init(self: *Self, input: *std.Io.Reader, options: format.DecompressOptions) void {
        self.reader = .{ .vtable = &vtable, .buffer = &self.buffer, .seek = 0, .end = 0 };
        self.err = null;
        self.input = input;
        self.max_output_bytes = options.max_output_bytes;
        self.total_out = 0;
        self.phase = .start;
        self.waiting = .nothing;
    }

    fn parent(r: *std.Io.Reader) *Self {
        return @alignCast(@fieldParentPtr("reader", r));
    }

    fn fill(self: *Self, direct: []u8) std.Io.Reader.Error!usize {
        switch (self.phase) {
            .start, .chunks => {},
            .done => return error.EndOfStream,
            .failed => return error.ReadFailed,
        }
        const r = &self.reader;
        if (r.seek == 0 and r.end == r.buffer.len) return self.fail(error.PeekTooLarge);
        r.buffer = &self.buffer;
        const before = self.total_out;
        while (true) {
            const given = self.nextChunk(direct) catch |e| {
                if (e != error.PeekTooLarge) return self.fail(e);
                r.buffer = self.buffer[0..r.end];
                return 0;
            };
            if (self.phase == .done) return error.EndOfStream;
            if (self.total_out != before) return given;
        }
    }

    fn fail(self: *Self, e: format.DecompressError) error{ReadFailed} {
        self.phase = .failed;
        self.err = e;
        return error.ReadFailed;
    }

    fn inputError(e: anyerror) format.DecompressError {
        return if (e == error.EndOfStream) error.Truncated else error.ReadFailed;
    }

    fn nextChunk(self: *Self, direct: []u8) format.DecompressError!usize {
        if (self.waiting == .block) return self.decodePieces(self.left);
        if (self.waiting == .nothing) {
            const got = try self.input.readSliceShort(&self.header);
            if (got == 0) {
                self.phase = .done;
                return 0;
            }
            if (got < HEADER) return error.Truncated;
        }
        self.waiting = .nothing;
        const chunk = try Chunk.read(self.header, self.phase == .start);
        self.phase = .chunks;
        switch (chunk.kind) {
            .skipped => self.input.discardAll(chunk.len) catch |e| return inputError(e),
            .identifier => {
                var name: [IDENTIFIER.len]u8 = undefined;
                self.input.readSliceAll(&name) catch |e| return inputError(e);
                if (!std.mem.eql(u8, &name, IDENTIFIER)) return error.BadHeader;
            },
            .stored => {
                const size = chunk.len - CHECKSUM;
                const plain = self.place(size, 0, direct) catch |e| return self.wait(.chunk, e);
                var checksum: [CHECKSUM]u8 = undefined;
                self.input.readSliceAll(&checksum) catch |e| return inputError(e);
                self.input.readSliceAll(plain[0..size]) catch |e| return inputError(e);
                try self.checkLimit(size);
                try check(&checksum, plain[0..size]);
                return self.deliver(size, plain.ptr == direct.ptr);
            },
            .coded => {
                const borrowed = self.input.buffer.len >= chunk.len;
                if (!borrowed) {
                    self.moveUnread();
                    if (self.reader.end + PLAIN_MAX > BUFFER - chunk.len) return self.decodePieces(chunk.len);
                }
                const last = self.buffer[BUFFER - chunk.len ..];
                if (!borrowed) self.input.readSliceAll(last) catch |e| return inputError(e);
                const coded = if (borrowed) self.input.peek(chunk.len) catch |e| return inputError(e) else last;
                const size = try plainSize(coded);
                try self.checkLimit(size);
                const plain = self.place(size, if (borrowed) 0 else chunk.len, direct) catch |e| return self.wait(.chunk, e);
                _ = try decodeChunk(coded, plain);
                if (borrowed) self.input.toss(chunk.len);
                return self.deliver(size, plain.ptr == direct.ptr);
            },
        }
        return 0;
    }

    fn wait(self: *Self, what: @FieldType(Self, "waiting"), e: format.DecompressError) format.DecompressError {
        self.waiting = what;
        return e;
    }

    fn decodePieces(self: *Self, len: usize) format.DecompressError!usize {
        var pieces: engine.Pieces = .{ .input = self.input, .left = len };
        const size = self.plainFromPieces(&pieces) catch |fault| switch (fault) {
            error.EndOfStream => return error.Truncated,
            error.PeekTooLarge => {
                self.left = @intCast(pieces.left);
                return self.wait(.block, error.PeekTooLarge);
            },
            error.ReadFailed => return error.ReadFailed,
            else => |e| {
                self.input.discardAll(pieces.left) catch |end| return inputError(end);
                return switch (e) {
                    error.BadBlock, error.ChecksumMismatch => |same| same,
                    else => |of_block| blockFault(of_block),
                };
            },
        };
        return self.deliver(size, false);
    }

    fn plainFromPieces(self: *Self, pieces: *engine.Pieces) !usize {
        if (self.waiting != .block) {
            self.checksum = (try pieces.take(CHECKSUM))[0..CHECKSUM].*;
            self.size = try engine.storedSize(pieces);
            if (self.size > PLAIN_MAX) return error.BadBlock;
            try self.checkLimit(self.size);
        }
        const plain = (try self.place(self.size, 0, ""))[0..self.size];
        self.waiting = .nothing;
        try engine.decodeFrom(pieces, plain);
        try check(&self.checksum, plain);
        return self.size;
    }

    fn checkLimit(self: *const Self, size: usize) format.DecompressError!void {
        if (size > self.max_output_bytes - self.total_out) return error.OutputLimitExceeded;
    }

    fn place(self: *Self, size: usize, taken: usize, direct: []u8) format.DecompressError![]u8 {
        const r = &self.reader;
        if (r.seek == r.end and direct.len >= size) return direct[0..size];
        self.moveUnread();
        const room = self.buffer[r.end .. BUFFER - taken];
        return if (room.len < size) error.PeekTooLarge else room;
    }

    fn deliver(self: *Self, size: usize, direct: bool) usize {
        self.total_out += size;
        if (direct) return size;
        self.reader.end += size;
        return 0;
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
        if (self.phase == .failed) return error.ReadFailed;
        r.buffer = &self.buffer;
        if (capacity > r.buffer.len and self.phase != .done) return self.fail(error.PeekTooLarge);
        self.moveUnread();
    }

    fn moveUnread(self: *Self) void {
        const r = &self.reader;
        const unread = r.end - r.seek;
        if (r.seek != 0) @memmove(self.buffer[0..unread], self.buffer[r.seek..r.end]);
        r.seek = 0;
        r.end = unread;
    }
};

pub const BlockError = engine.Error;

pub fn decodedSize(block: []const u8) BlockError!usize {
    return (try engine.readHeader(block)).size;
}

pub const BlockDecoder = struct {
    pub fn decodeBlock(_: *const BlockDecoder, block: []const u8, output: []u8) BlockError!usize {
        return engine.block(block, output);
    }
};

pub const blockBound = encode.blockBound;

pub const BlockEncoder = struct {
    tables: Tables = undefined,

    pub fn compressBlock(
        self: *BlockEncoder,
        input: []const u8,
        output: []u8,
        preset: Preset,
    ) error{OutputTooSmall}!usize {
        std.debug.assert(copy.apart(input, output));
        return switch (preset) {
            inline else => |known| self.tables.coder(known).block(input, output),
        };
    }
};

const Tables = struct {
    memory: [@max(@sizeOf(encode.Fast), @sizeOf(encode.Even), @sizeOf(encode.Dense))]u8 align(ALIGN),

    const ALIGN = @max(@alignOf(encode.Fast), @alignOf(encode.Even), @alignOf(encode.Dense));

    fn coder(self: *Tables, comptime preset: Preset) *switch (preset) {
        .fast => encode.Fast,
        .even => encode.Even,
        .dense => encode.Dense,
    } {
        return @ptrCast(&self.memory);
    }
};

pub const SliceEncoder = stream_writer.SliceEncoder(Compressor);

pub const Compressor = struct {
    pub const CompressOptions = format.CompressOptions;
    pub const CompressError = format.CompressError;
    const ASKED_MAX = 32768;

    writer: std.Io.Writer,
    output: *std.Io.Writer,
    options: format.CompressOptions,
    open: bool,
    total: u64,
    coded: [HEADER + CHECKSUM + encode.blockBound(PLAIN_MAX)]u8,
    plain: [PLAIN_MAX + ASKED_MAX]u8 align(64),
    tables: Tables,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain, .flush = flush, .rebase = rebase };

    pub fn init(self: *Compressor, output: *std.Io.Writer, options: format.CompressOptions) format.CompressError!void {
        self.writer = .{ .vtable = &vtable, .buffer = self.plain[0..PLAIN_MAX], .end = 0 };
        self.output = output;
        self.options = options;
        self.open = true;
        self.total = 0;
        errdefer self.close();
        try output.writeAll(START);
    }

    pub fn finish(self: *Compressor) format.CompressError!u64 {
        if (!self.open) return error.WriteFailed;
        defer self.close();
        try self.writeAll();
        return self.total;
    }

    fn close(self: *Compressor) void {
        self.open = false;
        self.writer = .failing;
    }

    fn parent(w: *std.Io.Writer) *Compressor {
        return @alignCast(@fieldParentPtr("writer", w));
    }

    fn writeAll(self: *Compressor) format.CompressError!void {
        const w = &self.writer;
        try self.writeFull();
        if (w.end > 0) try self.writeChunk(self.plain[0..w.end]);
        w.end = 0;
    }

    fn writeFull(self: *Compressor) format.CompressError!void {
        const w = &self.writer;
        if (w.end >= PLAIN_MAX) {
            try self.writeChunk(self.plain[0..PLAIN_MAX]);
            w.end -= PLAIN_MAX;
            @memcpy(self.plain[0..w.end], self.plain[PLAIN_MAX..][0..w.end]);
        }
        w.buffer = self.plain[0..PLAIN_MAX];
    }

    fn writeChunk(self: *Compressor, plain: []const u8) format.CompressError!void {
        const head = self.coded[0 .. HEADER + CHECKSUM];
        const most = plain.len - plain.len / 8;
        const coded = switch (self.options.preset) {
            inline else => |preset| self.tables.coder(preset).shrink(plain, self.coded[head.len..], most),
        };
        head[0] = @intFromBool(coded == null);
        std.mem.writeInt(u24, head[1..HEADER], @intCast(CHECKSUM + (coded orelse plain.len)), .little);
        std.mem.writeInt(u32, head[HEADER..], masked(plain), .little);
        self.total += plain.len;
        if (coded) |size| return self.output.writeAll(self.coded[0 .. head.len + size]);
        var parts = [_][]const u8{ head, plain };
        return self.output.writeVecAll(&parts);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) format.CompressError!usize {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        try self.writeFull();
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| consumed += try self.take(bytes);
        var parts: stream_writer.Splat = undefined;
        parts.init(data[data.len - 1], splat);
        while (parts.next()) |bytes| consumed += try self.take(bytes);
        return consumed;
    }

    fn take(self: *Compressor, bytes: []const u8) format.CompressError!usize {
        const w = &self.writer;
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, PLAIN_MAX - w.end);
            if (n == PLAIN_MAX) {
                try self.writeChunk(rest[0..n]);
            } else {
                @memcpy(self.plain[w.end..][0..n], rest[0..n]);
                w.end += n;
                try self.writeFull();
            }
            rest = rest[n..];
        }
        return bytes.len;
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) format.CompressError!void {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        if (w.buffer.len - w.end >= capacity) return;
        if (preserve > 0 or capacity > ASKED_MAX) return error.WriteFailed;
        errdefer self.close();
        try self.writeFull();
        w.buffer = &self.plain;
    }

    fn flush(w: *std.Io.Writer) format.CompressError!void {
        const self = parent(w);
        if (!self.open) return error.WriteFailed;
        errdefer self.close();
        try self.writeAll();
    }
};

comptime {
    std.debug.assert(PEEK_MAX - 1 + PLAIN_MAX <= Decompressor.BUFFER);
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Decompressor) == 146240);
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Compressor) == 427776);
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(BlockEncoder) == 262784);
}
