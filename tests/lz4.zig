//! Public LZ4 contracts. The reader and the slice decoder give the bytes and the error of a plain reader that works
//! byte by byte, however the input arrives and at every output room. Odd and damaged frames and blocks have the
//! documented error after the bytes before it. A bare block is the same from a new and a used workspace. The error sets
//! are exactly the documented ones.

const std = @import("std");
const support = @import("support.zig");
const zipir = @import("zipir");
const lz4 = zipir.lz4;
const testing = std.testing;

const PRESETS = [_]zipir.Preset{ .fast, .even, .dense };
const MAGIC: u32 = 0x184D2204;
const SKIPPABLE: u32 = 0x184D2A50;
const STORED: u32 = 1 << 31;
const BLOCK = 1 << 16;

fn sumOf(bytes: []const u8) u32 {
    return std.hash.XxHash32.hash(0, bytes);
}

const Sample = enum { text, copies, noise, zeros };

fn fill(kind: Sample, seed: u64, bytes: []u8) void {
    var source = std.Random.DefaultPrng.init(seed);
    const random = source.random();
    var at: usize = 0;
    switch (kind) {
        .noise => random.bytes(bytes),
        .zeros => @memset(bytes, 0),
        .text => while (at < bytes.len) {
            const words = "a reader stops inside a block and goes on where the next bytes begin ";
            const n = @min(4 + random.uintLessThan(usize, 9), bytes.len - at);
            @memcpy(bytes[at..][0..n], words[random.uintLessThan(usize, words.len - 12)..][0..n]);
            at += n;
        },
        .copies => while (at < bytes.len) {
            const n = @min(1 + random.uintLessThan(usize, 40), bytes.len - at);
            if (at == 0 or random.boolean()) random.bytes(bytes[at..][0..n]) else {
                const from = at - 1 - random.uintLessThan(usize, @min(at, BLOCK - 1));
                for (0..n) |i| bytes[at + i] = bytes[from + i];
            }
            at += n;
        },
    }
}

fn mixture(bytes: []u8) void {
    @memset(bytes, 'z');
    var at: usize = 0;
    while (at < bytes.len) : (at += 13_000) {
        fill(if (at % 2 == 0) .copies else .text, at, bytes[at..@min(at + 1500, bytes.len)]);
    }
    if (bytes.len > 150_000) fill(.noise, 98, bytes[70_000..150_000]);
}

const Plain = struct {
    input: []const u8,
    at: usize = 0,
    output: []u8,
    len: usize = 0,

    const Error = lz4.SliceError;

    fn byte(self: *Plain) Error!u8 {
        if (self.at == self.input.len) return error.Truncated;
        defer self.at += 1;
        return self.input[self.at];
    }

    fn number(self: *Plain, comptime T: type) Error!T {
        var bytes: [@sizeOf(T)]u8 = undefined;
        for (&bytes) |*b| b.* = try self.byte();
        return std.mem.readInt(T, &bytes, .little);
    }

    fn put(self: *Plain, b: u8, end: usize) Error!void {
        if (self.len == end) return error.BadBlock;
        if (self.len == self.output.len) return error.OutputLimitExceeded;
        self.output[self.len] = b;
        self.len += 1;
    }

    fn frames(self: *Plain) Error!void {
        var any = false;
        while (true) : (any = true) {
            if (self.at == self.input.len and any) return;
            const magic = self.number(u32) catch return if (any) error.TrailingData else error.Truncated;
            if (magic == MAGIC) try self.frame() else {
                if (magic >> 4 != SKIPPABLE >> 4) return if (any) error.TrailingData else error.BadHeader;
                for (0..try self.number(u32)) |_| _ = try self.byte();
            }
        }
    }

    fn frame(self: *Plain) Error!void {
        const from = self.at;
        const start = self.len;
        const flags = try self.byte();
        if (flags >> 6 != 1 or flags & 2 != 0) return error.BadHeader;
        const size = try self.byte();
        if (size & 0x8F != 0 or size < 0x40) return error.BadHeader;
        const declared = if (flags & 8 != 0) try self.number(u64) else 0;
        const dictionary = if (flags & 1 != 0) try self.number(u32) else 0;
        const sum: u8 = @truncate(sumOf(self.input[from..self.at]) >> 8);
        if (try self.byte() != sum) return error.BadHeader;
        if (dictionary != 0) return error.DictionaryUnsupported;
        while (true) {
            const head = try self.number(u32);
            if (head == 0) break;
            const oldest = if (flags & 0x20 != 0) self.len else start;
            const block_max = @as(usize, 1) << @intCast(8 + 2 * (size >> 4));
            const len = head & ~STORED;
            if (len > block_max) return error.BadBlock;
            const block = self.at;
            if (head != len) {
                for (0..len) |_| try self.put(try self.byte(), self.len + 1);
            } else self.coded(self.at + len, oldest, self.len + block_max) catch |e| {
                return if (e == error.Truncated and self.at == block + len) error.BadBlock else e;
            };
            const block_sum = sumOf(self.input[block..self.at]);
            if (flags & 0x10 != 0 and block_sum != try self.number(u32)) return error.ChecksumMismatch;
        }
        if (declared != 0 and declared != self.len - start) return error.ContentSizeMismatch;
        const content_sum = sumOf(self.output[start..self.len]);
        if (flags & 4 != 0 and content_sum != try self.number(u32)) return error.ChecksumMismatch;
    }

    fn coded(self: *Plain, end: usize, oldest: usize, out_end: usize) Error!void {
        const whole = self.input;
        defer self.input = whole;
        self.input = whole[0..@min(end, whole.len)];
        while (true) {
            const token = try self.byte();
            for (0..try self.length(token >> 4)) |_| try self.put(try self.byte(), out_end);
            if (self.at == end) return;
            const distance = try self.number(u16);
            if (distance == 0 or distance > self.len - oldest) return error.BadOffset;
            for (0..4 + try self.length(token & 15)) |_| try self.put(self.output[self.len - distance], out_end);
        }
    }

    fn length(self: *Plain, first: u8) Error!usize {
        var sum: usize = first;
        if (first == 15) while (true) {
            const more = try self.byte();
            sum += more;
            if (more != 255) break;
        };
        return sum;
    }
};

fn writeHead(w: *std.Io.Writer, flags: u8, size: u8, fields: []const u8) !void {
    var head: [14]u8 = undefined;
    head[0..2].* = .{ flags, size };
    @memcpy(head[2..][0..fields.len], fields);
    try w.writeInt(u32, MAGIC, .little);
    try w.writeAll(head[0 .. 2 + fields.len]);
    try w.writeByte(@truncate(sumOf(head[0 .. 2 + fields.len]) >> 8));
}

fn readRandomly(r: *std.Io.Reader, into: []u8, random: std.Random) struct { usize, anyerror } {
    var at: usize = 0;
    while (true) {
        const bytes = r.peekGreedy(1 + random.uintLessThan(usize, 40)) catch |e| {
            const rest = r.buffered();
            @memcpy(into[at..][0..rest.len], rest);
            at += rest.len;
            r.tossBuffered();
            if (e == error.ReadFailed or rest.len == 0) return .{ at, e };
            continue;
        };
        const n = 1 + random.uintLessThan(usize, bytes.len);
        @memcpy(into[at..][0..n], bytes[0..n]);
        r.toss(n);
        at += n;
    }
}

fn expectAsPlain(stream: []const u8, room: []u8, source_buffer: []u8, random: std.Random) !void {
    const allocator = testing.allocator;
    var plain: Plain = .{ .input = stream, .output = room };
    const verdict: ?lz4.SliceError = if (plain.frames()) null else |e| e;
    const got = try allocator.alloc(u8, room.len + 70);
    defer allocator.free(got);
    @memset(got, 0xA5);
    var slicer: lz4.SliceDecoder = .{};
    const sliced = slicer.decode(stream, got[0..room.len]);
    try testing.expect(std.mem.allEqual(u8, got[room.len..], 0xA5));
    if (verdict) |e| try testing.expectError(e, sliced) else {
        try testing.expectEqual(plain.len, try sliced);
        try support.expectBytes(room[0..plain.len], got[0..plain.len]);
    }
    const decoder = try allocator.create(lz4.Decompressor);
    defer allocator.destroy(decoder);
    var source: support.Source = .init(stream, source_buffer, 1 + random.uintLessThan(usize, 60));
    decoder.init(&source.reader, .{ .max_output_bytes = room.len });
    const count, const ended = readRandomly(&decoder.reader, got, random);
    try testing.expectEqual(plain.len, count);
    try support.expectBytes(room[0..plain.len], got[0..plain.len]);
    try testing.expectEqual(if (verdict == null) error.EndOfStream else error.ReadFailed, ended);
    try testing.expectEqual(verdict, if (decoder.err) |e| @as(?lz4.SliceError, @errorCast(e)) else null);
}

test "[failure] - [lz4]: each odd or damaged frame has its bytes and its documented error" {
    const A = "\x05\x00\x00\x80hello";
    const CODED = "\x06\x00\x00\x00\x50hello";
    const BACK = "\x05\x00\x00\x00\x02\x05\x00\x10x";
    const LINKED = "\x04\x22\x4d\x18\x40\x40\xc0";
    const SUM = "\xf9\x77\x00\xfb";
    const END = "\x00\x00\x00\x00";
    const SKIP = "\x53\x2a\x4d\x18\x05\x00\x00\x00notes";
    const LONG = "\x0c\x01\x00\x00\x1fa\x01\x00" ++ support.repeat("\xff", 257) ++ "\x00\x50vwxyz";
    const Case = struct {
        flags: u8 = 0x60,
        size: u8 = 0x40,
        fields: []const u8 = "",
        rest: []const []const u8,
        bytes: usize,
        err: ?lz4.SliceError = null,
    };
    const cases = [_]Case{
        .{ .rest = &.{ A, END }, .bytes = 5 },
        .{ .rest = &.{END}, .bytes = 0 },
        .{ .rest = &.{ END, SKIP, SKIP }, .bytes = 0 },
        .{ .rest = &.{ "\x00\x00\x00\x80", A, END }, .bytes = 5 },
        .{ .rest = &.{ "\x01\x00\x00\x00\x00", A, END }, .bytes = 5 },
        .{ .flags = 0x6C, .fields = "\x05\x00\x00\x00\x00\x00\x00\x00", .rest = &.{ A, END, SUM }, .bytes = 5 },
        .{ .flags = 0x74, .rest = &.{ A, SUM, END, SUM }, .bytes = 5 },
        .{ .flags = 0x64, .rest = &.{ A, END, "\xf9\x77\x00\xfa" }, .bytes = 5, .err = error.ChecksumMismatch },
        .{ .flags = 0x70, .rest = &.{ A, "\xf9\x77\x01\xfb", A, SUM, END }, .bytes = 5, .err = error.ChecksumMismatch },
        .{ .flags = 0x68, .fields = "\x04\x00\x00\x00\x00\x00\x00\x00", .rest = &.{ A, END }, .bytes = 5, .err = error.ContentSizeMismatch },
        .{ .flags = 0x68, .fields = "\x05\x00\x00\x00\x01\x00\x00\x00", .rest = &.{ A, END }, .bytes = 5, .err = error.ContentSizeMismatch },
        .{ .flags = 0x6C, .fields = "\x04\x00\x00\x00\x00\x00\x00\x00", .rest = &.{ A, END, "none" }, .bytes = 5, .err = error.ContentSizeMismatch },
        .{ .flags = 0x68, .fields = "\x00\x00\x00\x00\x00\x00\x00\x00", .rest = &.{ A, END }, .bytes = 5 },
        .{ .flags = 0x20, .rest = &.{ A, END }, .bytes = 0, .err = error.BadHeader },
        .{ .flags = 0xA0, .rest = &.{ A, END }, .bytes = 0, .err = error.BadHeader },
        .{ .flags = 0x62, .rest = &.{ A, END }, .bytes = 0, .err = error.BadHeader },
        .{ .size = 0x41, .rest = &.{ A, END }, .bytes = 0, .err = error.BadHeader },
        .{ .size = 0xC0, .rest = &.{ A, END }, .bytes = 0, .err = error.BadHeader },
        .{ .size = 0x30, .rest = &.{ A, END }, .bytes = 0, .err = error.BadHeader },
        .{ .flags = 0x61, .fields = "\x07\x00\x00\x00", .rest = &.{ A, END }, .bytes = 0, .err = error.DictionaryUnsupported },
        .{ .flags = 0x61, .fields = "\x00\x00\x00\x00", .rest = &.{ A, END }, .bytes = 5 },
        .{ .rest = &.{ "\x01\x00\x01\x80", END }, .bytes = 0, .err = error.BadBlock },
        .{ .rest = &.{ "\x01\x00\x01\x00", END }, .bytes = 0, .err = error.BadBlock },
        .{ .rest = &.{ LONG, END }, .bytes = 1 << 16, .err = error.BadBlock },
        .{ .size = 0x50, .rest = &.{ LONG, END }, .bytes = 1 + 19 + 257 * 255 + 5 },
        .{ .rest = &.{ "\x04\x00\x00\x00\x10a\x01\x00", END }, .bytes = 5, .err = error.BadBlock },
        .{ .rest = &.{ "\x03\x00\x00\x00\x10a\x01", END }, .bytes = 1, .err = error.BadBlock },
        .{ .rest = &.{ "\x02\x00\x00\x00\x20a", END }, .bytes = 1, .err = error.BadBlock },
        .{ .rest = &.{ "\x05\x00\x00\x00\x10a\x00\x00\x00", END }, .bytes = 1, .err = error.BadOffset },
        .{ .rest = &.{A}, .bytes = 5, .err = error.Truncated },
        .{ .rest = &.{ A, "\x00\x00" }, .bytes = 5, .err = error.Truncated },
        .{ .rest = &.{A[0..7]}, .bytes = 3, .err = error.Truncated },
        .{ .rest = &.{ A, END, "x" }, .bytes = 5, .err = error.TrailingData },
        .{ .rest = &.{ A, END, "trailing" }, .bytes = 5, .err = error.TrailingData },
        .{ .rest = &.{ A, END, SKIP[0..11] }, .bytes = 5, .err = error.Truncated },
        .{ .flags = 0x40, .rest = &.{ A, BACK, END }, .bytes = 12 },
        .{ .flags = 0x40, .rest = &.{ CODED, BACK, END }, .bytes = 12 },
        .{ .flags = 0x60, .rest = &.{ A, BACK, END }, .bytes = 5, .err = error.BadOffset },
        .{ .flags = 0x60, .rest = &.{ CODED, BACK, END }, .bytes = 5, .err = error.BadOffset },
        .{ .flags = 0x40, .rest = &.{ CODED, END, LINKED, CODED, BACK, END }, .bytes = 17 },
        .{ .flags = 0x40, .rest = &.{ CODED, END, LINKED, BACK, END }, .bytes = 5, .err = error.BadOffset },
    };
    var stream: [700]u8 = undefined;
    const room = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(room);
    for (cases) |case| {
        var w: std.Io.Writer = .fixed(&stream);
        try writeHead(&w, case.flags, case.size, case.fields);
        for (case.rest) |part| try w.writeAll(part);
        for ([_]usize{ 1, 40 }) |chunk| try expectRead(w.buffered(), chunk, room.len, case.bytes, case.err);
        var slicer: lz4.SliceDecoder = .{};
        const sliced = slicer.decode(w.buffered(), room);
        if (case.err) |e| try testing.expectError(e, sliced) else try testing.expectEqual(case.bytes, try sliced);
    }
    for ([_][]const u8{ A, CODED }) |block| for (0..5) |n| {
        var w: std.Io.Writer = .fixed(&stream);
        try writeHead(&w, 0x60, 0x40, "");
        try w.writeAll(block[0 .. block.len - 5 + n]);
        try expectRead(w.buffered(), 3, n, n, error.Truncated);
        var slicer: lz4.SliceDecoder = .{};
        try testing.expectError(error.Truncated, slicer.decode(w.buffered(), room[0..n]));
    };
    for ([_][]const u8{ "", "\x04\x22\x4d", "\x04\x22\x4d\x18", "\x04\x22\x4d\x18\x60" }) |start| {
        try expectRead(start, 9, 9, 0, error.Truncated);
    }
    try expectRead("\x04\x22\x4d\x18\x60\x40\x81", 9, 9, 0, error.BadHeader);
    try expectRead("\x02\x21\x4c\x18\x06\x00\x00\x00\x50hello", 9, 9, 0, error.BadHeader);
}

fn expectRead(stream: []const u8, chunk: usize, limit: u64, bytes: usize, err: ?lz4.DecompressError) !void {
    const decoder = try testing.allocator.create(lz4.Decompressor);
    defer testing.allocator.destroy(decoder);
    var buffer: [64]u8 = undefined;
    var source: support.Source = .init(stream, &buffer, chunk);
    decoder.init(&source.reader, .{ .max_output_bytes = limit });
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const ended = decoder.reader.streamRemaining(&sink.writer);
    try testing.expectEqual(bytes, sink.fullCount());
    try testing.expectEqual(err, decoder.err);
    if (err == null) return testing.expectEqual(bytes, try ended);
    try testing.expectError(error.ReadFailed, ended);
    try testing.expectError(error.ReadFailed, decoder.reader.takeByte());
    try testing.expectError(error.ReadFailed, decoder.reader.peek(170_000));
    try testing.expectEqual(err, decoder.err);
}

test "[edge] - [lz4]: a match longer than the workspace is given out whole before the input is asked for more" {
    const LEN = 200_000;
    var source = std.Random.DefaultPrng.init(98);
    const room = try testing.allocator.alloc(u8, LEN + 100);
    defer testing.allocator.free(room);
    var block: [1000]u8 = undefined;
    const extended = LEN - 1 - 4 - 15;
    block[0..4].* = .{ 0x1F, 'a', 1, 0 };
    @memset(block[4..][0 .. extended / 255], 255);
    const end = 4 + extended / 255 + 1;
    block[end - 1] = extended % 255;
    block[end..][0..6].* = "\x50after".*;
    var source_buffer: [2000]u8 = undefined;
    for ([_]struct { usize, usize }{ .{ 0, 0 }, .{ 0, 4 }, .{ 6, 0 }, .{ 6, 1 }, .{ 6, 5 }, .{ 6, 6 }, .{ 6, 10 } }) |case| {
        const declared, const given = case;
        var stream: [1100]u8 = undefined;
        var w: std.Io.Writer = .fixed(&stream);
        try writeHead(&w, 0x60, 0x50, "");
        try w.writeInt(u32, @intCast(end + declared), .little);
        try w.writeAll(block[0..end]);
        try w.writeAll((block[end..][0..6] ++ "\x00\x00\x00\x00")[0..given]);
        for ([_]usize{ 0, 4, 5, 600, 2000 }) |size| {
            try expectAsPlain(w.buffered(), room, source_buffer[0..size], source.random());
        }
        if (declared == 0) {
            var slicer: lz4.SliceDecoder = .{};
            try testing.expectError(error.BadBlock, slicer.decode(w.buffered(), room));
        }
    }
}

test "[property] - [lz4 block]: a block of any length decodes to its input and is the same from a used workspace" {
    const allocator = testing.allocator;
    const plain = try allocator.alloc(u8, 200_000);
    defer allocator.free(plain);
    const got = try allocator.alloc(u8, plain.len + 9);
    defer allocator.free(got);
    const encoder = try allocator.create(lz4.BlockEncoder);
    defer allocator.destroy(encoder);
    const blocks = try allocator.alloc(u8, 2 * lz4.blockBound(plain.len) + BLOCK);
    defer allocator.free(blocks);
    var decoder: lz4.BlockDecoder = .{};
    const short = [_]usize{ 0, 1, 4, 5, 12, 13, 14, 60, 999, 5000 };
    const lengths = short ++ [_]usize{ 16_384, 16_385, BLOCK - 1, BLOCK, BLOCK + 1, plain.len };
    const used = support.pick(usize, 3000, @sizeOf(lz4.BlockEncoder), @sizeOf(lz4.BlockEncoder));
    for (0..2) |kind| {
        if (kind == 0) mixture(plain) else fill(.noise, 102, plain);
        var last: usize = std.math.maxInt(usize);
        for (PRESETS) |preset| for (lengths) |len| {
            const bound = lz4.blockBound(len);
            var coded: [2][]const u8 = undefined;
            for (&coded, [_]u8{ 0, 0xA5 }, 0..) |*block, garbage, i| {
                const room = blocks[i * (bound + 64) ..][0 .. bound + 64];
                @memset(room, 0xA5);
                @memset(std.mem.asBytes(encoder)[0..used], garbage);
                block.* = room[0..try encoder.compressBlock(plain[0..len], room[0..bound], preset)];
                try testing.expect(std.mem.allEqual(u8, room[bound..], 0xA5));
            }
            try support.expectBytes(coded[0], coded[1]);
            for ([_]usize{ len, len + 9 }) |room| {
                try testing.expectEqual(len, try decoder.decodeBlock(coded[0], got[0..room]));
                try support.expectBytes(plain[0..len], got[0..len]);
            }
            if (len == 0) continue;
            try testing.expectError(error.OutputLimitExceeded, decoder.decodeBlock(coded[0], got[0 .. len - 1]));
            if (len < plain.len or kind != 0) continue;
            try testing.expect(coded[0].len < last);
            last = coded[0].len;
        };
    }
}

test "[edge] - [lz4 block]: an output is too small exactly when it is shorter than the bound" {
    const encoder = try testing.allocator.create(lz4.BlockEncoder);
    defer testing.allocator.destroy(encoder);
    const zeros: [1000]u8 = @splat(0);
    var room: [lz4.blockBound(zeros.len)]u8 = undefined;
    for (PRESETS) |preset| for ([_]usize{ 0, 1, 254, 255, 256, zeros.len }) |len| {
        const bound = lz4.blockBound(len);
        try testing.expect(try encoder.compressBlock(zeros[0..len], room[0..bound], preset) <= bound);
        for ([_]usize{ 0, bound / 2, bound - 1 }) |less| {
            try testing.expectError(error.OutputTooSmall, encoder.compressBlock(zeros[0..len], room[0..less], preset));
        }
    };
    try testing.expectEqual(16, lz4.blockBound(0));
    try testing.expectEqual(BLOCK + 257 + 16, lz4.blockBound(BLOCK));
    try testing.expectEqual(std.math.maxInt(usize), lz4.blockBound(std.math.maxInt(usize)));
}

test "[failure] - [lz4 block]: each odd or damaged block has its length or its documented error" {
    const Case = struct { []const u8, usize, lz4.BlockError!usize };
    const run = "\x1fa\x01\x00\x01";
    const far = "\xf0" ++ support.repeat("\xff", 256) ++ "\xf1" ++ support.repeat("b", 15 + 256 * 255 + 241);
    const cases = [_]Case{
        .{ "\x00", 0, 0 },
        .{ "", 0, error.Truncated },
        .{ "", 5, error.Truncated },
        .{ "\x50hello", 5, 5 },
        .{ run ++ "\x50vwxyz", 26, 26 },
        .{ "\x50hello", 9, 5 },
        .{ "\x50hello", 4, error.OutputLimitExceeded },
        .{ "\x50hel", 5, error.Truncated },
        .{ "\x50hello\x00", 5, error.Truncated },
        .{ "\x50hello\x50world", 10, error.BadOffset },
        .{ "\x1fa\x00\x00\x01\x50vwxyz", 26, error.BadOffset },
        .{ "\x1fa\x02\x00\x01\x50vwxyz", 26, error.BadOffset },
        .{ run ++ "\x40wxyz", 25, 25 },
        .{ run ++ "\x00", 21, 21 },
        .{ "\x10a\x01\x00\x50vwxyz", 10, 10 },
        .{ run, 21, error.Truncated },
        .{ "\x1fa\x01", 21, error.Truncated },
        .{ "\x5fhello", 5, 5 },
        .{ "\xf0" ++ support.repeat("\xff", 40), 64, error.Truncated },
        .{ "\x1fa\x01\x00" ++ support.repeat("\xff", 40), 64, error.Truncated },
        .{ "\x1fa\x01\x00\x15\x50vwxyz", 26, error.OutputLimitExceeded },
        .{ far ++ "\xff\xff\x10x", 15 + 256 * 255 + 241 + 5, 15 + 256 * 255 + 241 + 5 },
    };
    const room = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(room);
    var decoder: lz4.BlockDecoder = .{};
    for (cases) |case| {
        const block, const len, const expected = case;
        try testing.expectEqualDeep(expected, decoder.decodeBlock(block, room[0..len]));
    }
}

test "[unit] - [lz4]: the error sets are the documented ones, and names reach generic code through the types" {
    try support.expectErrorNames(lz4.BlockError, &.{ "Truncated", "BadOffset", "OutputLimitExceeded" });
    try support.expectErrorNames(lz4.SliceError, &.{
        "Truncated",             "BadOffset",        "OutputLimitExceeded", "BadHeader",    "BadBlock",
        "DictionaryUnsupported", "ChecksumMismatch", "ContentSizeMismatch", "TrailingData",
    });
    try support.expectErrorNames(lz4.DecompressError, &.{
        "Truncated",             "BadOffset",        "OutputLimitExceeded", "BadHeader",    "BadBlock",
        "DictionaryUnsupported", "ChecksumMismatch", "ContentSizeMismatch", "TrailingData", "ReadFailed",
        "InputBufferTooSmall",   "PeekTooLarge",
    });
    try testing.expect(lz4.Decompressor.DecompressOptions == lz4.DecompressOptions);
    try testing.expect(lz4.Decompressor.DecompressError == lz4.DecompressError);
}
