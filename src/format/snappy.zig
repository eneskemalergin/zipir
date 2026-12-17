//! Snappy's framing format, and bare blocks. Input and output of a call must not overlap (asserted); `output` past a
//! returned length, and after an error, is unspecified. `Decompressor` is a `std.Io.Reader` that gives out whole,
//! checked chunks only: all before a fault, nothing of the faulty one or of one past `max_output_bytes`, and `err`
//! holds the reason. A chunk's header is judged first, then its end, its content and its checksum. A coded chunk over
//! `CODED_MAX` bytes is `BadBlock`, as is any fault but `BadOffset` in a whole block. A `peek` or `fill` of up to 64
//! KiB always fits. No bytes at all are an empty stream, and `trailing_data` has no effect: only another chunk can
//! follow. `init` sets the reader up in place and assumes it stays there. A bare block has no check, and `decodedSize`
//! only reads the length it declares. `compressBlock` gives the same bytes for the same input and preset, and
//! `OutputTooSmall` exactly when `output` is shorter than `blockBound`, which is the largest `usize` from 4 GiB on.

const std = @import("std");
const engine = @import("../engine/snappy/decode.zig");
const encode = @import("../engine/snappy/encode.zig");
const Crc32c = @import("../kernel/crc32c.zig").Crc32c;
const copy = @import("../kernel/copy.zig");
const Preset = @import("../engine/encode.zig").Preset;
const stream_reader = @import("../stream/reader.zig");

pub const SliceError = error{ Truncated, BadHeader, BadBlock, BadOffset, ChecksumMismatch, OutputLimitExceeded };

pub const DecompressOptions = stream_reader.Options;

pub const DecompressError = SliceError || error{ PeekTooLarge, ReadFailed };

const format = @This();
const IDENTIFIER = "sNaPpY";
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
        const before = self.total_out;
        while (true) {
            const given = self.nextChunk(direct) catch |e| return self.fail(e);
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
        var header: [HEADER]u8 = undefined;
        const got = try self.input.readSliceShort(&header);
        if (got == 0) {
            self.phase = .done;
            return 0;
        }
        if (got < HEADER) return error.Truncated;
        const chunk = try Chunk.read(header, self.phase == .start);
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
                const plain = try self.place(size, 0, direct);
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
                const plain = try self.place(size, if (borrowed) 0 else chunk.len, direct);
                _ = try decodeChunk(coded, plain);
                if (borrowed) self.input.toss(chunk.len);
                return self.deliver(size, plain.ptr == direct.ptr);
            },
        }
        return 0;
    }

    fn decodePieces(self: *Self, len: usize) format.DecompressError!usize {
        var pieces: engine.Pieces = .{ .input = self.input, .left = len };
        const size = self.plainFromPieces(&pieces) catch |fault| switch (fault) {
            error.EndOfStream => return error.Truncated,
            error.ReadFailed => return error.ReadFailed,
            else => |e| {
                self.input.discardAll(pieces.left) catch |end| return inputError(end);
                return switch (e) {
                    error.BadBlock, error.ChecksumMismatch, error.PeekTooLarge => |same| same,
                    else => |of_block| blockFault(of_block),
                };
            },
        };
        return self.deliver(size, false);
    }

    fn plainFromPieces(self: *Self, pieces: *engine.Pieces) !usize {
        const checksum = (try pieces.take(CHECKSUM))[0..CHECKSUM].*;
        const size = try engine.storedSize(pieces);
        if (size > PLAIN_MAX) return error.BadBlock;
        try self.checkLimit(size);
        const plain = (try self.place(size, 0, ""))[0..size];
        try engine.decodeFrom(pieces, plain);
        try check(&checksum, plain);
        return size;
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
        _ = w;
        _ = limit;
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

comptime {
    std.debug.assert(PEEK_MAX - 1 + PLAIN_MAX <= Decompressor.BUFFER);
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Decompressor) == 146240);
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(BlockEncoder) == 262784);
}
