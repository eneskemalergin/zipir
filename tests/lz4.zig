//! Public LZ4 contracts. Frames of every kind the format allows are built here from bare blocks and from the writer's
//! linked ones, with sums by the standard library. The reader and the slice decoder give the bytes and the error of a
//! plain reader that works byte by byte, on whole, damaged and cut-off frames, however the input arrives and at every
//! output room; odd and damaged frames and blocks have the documented error after the bytes before it. The writer's
//! frame depends on its bytes, its options and its flushes alone and stays in its bound. A bare block is the same from
//! a new and a used workspace. The error sets are exactly the documented ones.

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
    least_from_match: usize = std.math.maxInt(usize),
    least_tail: usize = std.math.maxInt(usize),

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
        var match: ?usize = null;
        while (true) {
            const token = try self.byte();
            const literals = self.len;
            for (0..try self.length(token >> 4)) |_| try self.put(try self.byte(), out_end);
            if (self.at == end) {
                if (match) |from| {
                    self.least_from_match = @min(self.least_from_match, self.len - from);
                    self.least_tail = @min(self.least_tail, self.len - literals);
                }
                return;
            }
            const distance = try self.number(u16);
            if (distance == 0 or distance > self.len - oldest) return error.BadOffset;
            match = self.len;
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

const Shape = struct {
    linked: bool = false,
    size: bool = false,
    block_check: bool = false,
    check: bool = false,
    code: u3 = 4,
};

fn writeBlock(w: *std.Io.Writer, block: []const u8, stored: bool, shape: Shape) !void {
    try w.writeInt(u32, @as(u32, @intCast(block.len)) | if (stored) STORED else 0, .little);
    try w.writeAll(block);
    if (shape.block_check) try w.writeInt(u32, sumOf(block), .little);
}

fn writeFrame(w: *std.Io.Writer, plain: []const u8, shape: Shape, longest: usize, random: std.Random) !void {
    var size: [8]u8 = undefined;
    std.mem.writeInt(u64, &size, plain.len, .little);
    var flags: u8 = 0x41;
    if (!shape.linked) flags |= 0x20;
    if (shape.block_check) flags |= 0x10;
    if (shape.size) flags |= 8;
    if (shape.check) flags |= 4;
    var fields: [12]u8 = @splat(0);
    fields[0..8].* = size;
    try writeHead(w, flags, @as(u8, shape.code) << 4, if (shape.size) &fields else fields[8..]);
    var linked: std.Io.Writer.Allocating = .init(testing.allocator);
    defer linked.deinit();
    const writer = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(writer);
    const encoder = try testing.allocator.create(lz4.BlockEncoder);
    defer testing.allocator.destroy(encoder);
    const coded = try testing.allocator.alloc(u8, lz4.blockBound(longest));
    defer testing.allocator.free(coded);
    const preset = PRESETS[random.uintLessThan(usize, if (longest > BLOCK) 2 else 3)];
    try writer.init(&linked.writer, .{ .preset = .even, .checksum = false });
    var seen: usize = linked.written().len;
    var at: usize = 0;
    while (at < plain.len or random.boolean()) {
        if (random.uintLessThan(usize, 4) == 0) {
            const stored = random.boolean();
            try writeBlock(w, if (stored) "" else "\x00", stored, shape);
        }
        const most = if (shape.linked) BLOCK - at % BLOCK else longest;
        const n = @min(random.uintAtMost(usize, longest), plain.len - at, most);
        if (n == 0) continue;
        const part = plain[at..][0..n];
        at += n;
        var block: []const u8 = coded[0..try encoder.compressBlock(part, coded, preset)];
        var stored = random.uintLessThan(usize, 5) == 0;
        if (shape.linked) {
            try writer.writer.writeAll(part);
            try writer.writer.flush();
            const head = std.mem.readInt(u32, linked.written()[seen..][0..4], .little);
            block = linked.written()[seen + 4 ..];
            stored = stored or head & STORED != 0;
            seen = linked.written().len;
        }
        try writeBlock(w, if (stored) part else block, stored, shape);
    }
    try w.writeInt(u32, 0, .little);
    if (shape.check) try w.writeInt(u32, sumOf(plain), .little);
}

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
        if (r.bufferedLen() == 0 and random.boolean()) {
            const sizes = [_]usize{ 10, 5000, BLOCK };
            const most = 1 + random.uintLessThan(usize, sizes[random.uintLessThan(usize, sizes.len)]);
            var slices = [_][]u8{into[at..][0..@min(most, into.len - at)]};
            at += r.readVec(&slices) catch |e| return .{ at, e };
            continue;
        }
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
    const got = try allocator.alloc(u8, room.len + 5000);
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

test "[property] - [lz4]: the slice decoder and the reader agree on every cut and flip, at every output room" {
    try support.expectSliceDecoderPropertyScaled(lz4);
}

test "[property] - [lz4]: whole, damaged and cut-off frames give a plain reader's bytes and error however they arrive" {
    var source = std.Random.DefaultPrng.init(91);
    const random = source.random();
    var plain: [700]u8 = undefined;
    var room: [1 << 17]u8 = undefined;
    var source_buffer: [600]u8 = undefined;
    for (0..support.pick(usize, 36, 2000, 30_000)) |turn| {
        var written: std.Io.Writer.Allocating = .init(testing.allocator);
        defer written.deinit();
        for (0..1 + turn % 3) |_| {
            if (random.uintLessThan(usize, 4) == 0) {
                try written.writer.writeInt(u32, SKIPPABLE + random.int(u4), .little);
                try written.writer.writeInt(u32, 9, .little);
                try written.writer.writeAll("skip this");
            }
            const part = plain[0..random.uintLessThan(usize, plain.len)];
            fill(random.enumValue(Sample), turn, part);
            const shape: Shape = .{
                .linked = random.boolean(),
                .size = random.boolean(),
                .block_check = random.boolean(),
                .check = random.boolean(),
            };
            try writeFrame(&written.writer, part, shape, 1 + random.uintLessThan(usize, 400), random);
        }
        for (0..8) |change| {
            const stream = try testing.allocator.dupe(u8, written.written());
            defer testing.allocator.free(stream);
            if (change >= 2) for (0..1 + change % 2) |_| {
                stream[random.uintLessThan(usize, stream.len)] = random.int(u8);
            };
            const cut = if (change % 3 == 1) random.uintAtMost(usize, stream.len) else stream.len;
            const size = if (random.boolean()) random.uintLessThan(usize, 24) else source_buffer.len;
            try expectAsPlain(stream[0..cut], &room, source_buffer[0..size], random);
            var whole: Plain = .{ .input = stream[0..cut], .output = &room };
            whole.frames() catch {};
            const less = room[0..random.uintAtMost(usize, whole.len)];
            try expectAsPlain(stream[0..cut], less, source_buffer[0..size], random);
        }
    }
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

test "[property] - [lz4]: at every cut of a frame, all that decodes is readable before the input is asked for more" {
    var random_source = std.Random.DefaultPrng.init(93);
    const random = random_source.random();
    const decoder = try testing.allocator.create(lz4.Decompressor);
    defer testing.allocator.destroy(decoder);
    var plain: [900]u8 = undefined;
    var room: [900]u8 = undefined;
    var got: [900]u8 = undefined;
    var source_buffer: [30]u8 = undefined;
    for (0..4) |turn| {
        fill(if (turn % 2 == 0) .text else .copies, turn, &plain);
        var stream: [1500]u8 = undefined;
        var w: std.Io.Writer = .fixed(&stream);
        const shape: Shape = .{ .linked = turn < 2, .size = true, .block_check = turn % 2 == 0, .check = true };
        try writeFrame(&w, &plain, shape, 300, random);
        for (0..w.end) |cut| {
            var model: Plain = .{ .input = stream[0..cut], .output = &room };
            try testing.expectError(error.Truncated, model.frames());
            var source: support.Source = .init(stream[0..w.end], source_buffer[0 .. 4 + cut % 27], 1 + cut % 40);
            source.fail_at = cut;
            decoder.init(&source.reader, .{});
            try decoder.reader.readSliceAll(got[0..model.len]);
            try testing.expect(!source.failed);
            try support.expectBytes(plain[0..model.len], got[0..model.len]);
        }
    }
}

test "[property] - [lz4]: runs with lengths of many bytes read through a source buffer of any size" {
    var source = std.Random.DefaultPrng.init(97);
    const plain = try testing.allocator.alloc(u8, 48_000);
    defer testing.allocator.free(plain);
    for (0..4) |i| {
        const part = plain[12_000 * i ..][0..12_000];
        fill(.copies, i, part[0..600]);
        fill(.zeros, i, part[600..6000]);
        fill(.noise, 97 + i, part[6000..]);
    }
    var written: std.Io.Writer.Allocating = .init(testing.allocator);
    defer written.deinit();
    try writeFrame(&written.writer, plain, .{ .check = true }, 60_000, source.random());
    var source_buffer: [200]u8 = undefined;
    for (0..support.pick(usize, 14, 28, 28)) |i| {
        try expectAsPlain(written.written(), plain, source_buffer[0 .. 4 + 7 * i], source.random());
    }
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

test "[edge] - [lz4]: frames far larger than the workspace read in every way, and a peek of 64 KiB always fits" {
    var random_source = std.Random.DefaultPrng.init(94);
    const random = random_source.random();
    const decoder = try testing.allocator.create(lz4.Decompressor);
    defer testing.allocator.destroy(decoder);
    const plain = try testing.allocator.alloc(u8, 500_000);
    defer testing.allocator.free(plain);
    fill(.copies, 94, plain[0..100_000]);
    fill(.noise, 94, plain[100_000..170_000]);
    for (100_000 + BLOCK - 1..360_000) |i| plain[i] = plain[i - BLOCK + 1];
    fill(.zeros, 94, plain[360_000..430_000]);
    fill(.copies, 95, plain[430_000..]);
    var source_buffer: [5000]u8 = undefined;
    for ([_]bool{ false, false, true }, [_]u3{ 7, 4, 4 }) |linked, code| {
        var written: std.Io.Writer.Allocating = .init(testing.allocator);
        defer written.deinit();
        const shape: Shape = .{ .linked = linked, .size = true, .code = code };
        try writeFrame(&written.writer, plain, shape, if (code == 7) plain.len else BLOCK, random);
        var source: support.Source = .init(written.written(), &source_buffer, 4000);
        decoder.init(&source.reader, .{});
        const r = &decoder.reader;
        var at: usize = 0;
        while (plain.len - at >= BLOCK) {
            try support.expectBytes(plain[at..][0..BLOCK], try r.peek(BLOCK));
            const n = random.uintLessThan(usize, 60_000);
            switch (random.uintLessThan(u8, 3)) {
                0 => r.toss(n),
                1 => try r.discardAll(n),
                else => try support.expectBytes(plain[at..][0..n], try r.take(n)),
            }
            at += n;
        }
        try support.expectBytes(plain[at..], try r.take(plain.len - at));
        try testing.expectError(error.EndOfStream, r.takeByte());

        source = .init(written.written(), &source_buffer, 4000);
        decoder.init(&source.reader, .{});
        if (linked) try r.discardAll(plain.len - 1);
        try testing.expectError(error.ReadFailed, r.peek(r.buffer.len + 1));
        try testing.expectEqual(error.PeekTooLarge, decoder.err.?);
    }

    const room = decoder.reader.buffer.len;
    @memset(plain, 'a');
    plain[room + 10] = '\n';
    var written: std.Io.Writer.Allocating = .init(testing.allocator);
    defer written.deinit();
    try writeFrame(&written.writer, plain, .{ .check = true }, BLOCK, random);
    var fixed: std.Io.Reader = .fixed(written.written());
    decoder.init(&fixed, .{});
    try testing.expectError(error.StreamTooLong, decoder.reader.takeDelimiterInclusive('\n'));
    try decoder.reader.discardAll(100);
    try testing.expectEqual(room - 89, (try decoder.reader.takeDelimiterInclusive('\n')).len);
}

test "[edge] - [lz4]: a stored block that stands alone goes straight to a large read, and small reads are buffered" {
    const decoder = try testing.allocator.create(lz4.Decompressor);
    defer testing.allocator.destroy(decoder);
    const plain = try testing.allocator.alloc(u8, 5 * BLOCK);
    defer testing.allocator.free(plain);
    const got = try testing.allocator.alloc(u8, BLOCK);
    defer testing.allocator.free(got);
    fill(.noise, 141, plain);
    const source_buffer = try testing.allocator.alloc(u8, BLOCK);
    defer testing.allocator.free(source_buffer);
    for ([_]bool{ false, true }) |linked| {
        const shape: Shape = .{ .linked = linked, .block_check = true };
        var written: std.Io.Writer.Allocating = .init(testing.allocator);
        defer written.deinit();
        try writeHead(&written.writer, if (linked) 0x54 else 0x74, 4 << 4, "");
        for (0..5) |i| try writeBlock(&written.writer, plain[i * BLOCK ..][0..BLOCK], true, shape);
        try written.writer.writeInt(u32, 0, .little);
        try written.writer.writeInt(u32, sumOf(plain), .little);
        var source: support.Source = .init(written.written(), source_buffer, BLOCK);
        decoder.init(&source.reader, .{});
        const r = &decoder.reader;
        for (0..3) |i| {
            try r.readSliceAll(got);
            try support.expectBytes(plain[i * BLOCK ..][0..BLOCK], got);
            try testing.expectEqual(linked, r.end != 0);
        }
        try r.readSliceAll(got[0..10]);
        try support.expectBytes(plain[3 * BLOCK ..][0..10], got[0..10]);
        try testing.expect(r.bufferedLen() > 1000);
        try support.expectBytes(plain[3 * BLOCK + 10 ..][0..BLOCK], try r.peek(BLOCK));
        r.toss(BLOCK);
        try r.readSliceAll(got[0 .. BLOCK - 10]);
        try support.expectBytes(plain[4 * BLOCK + 10 ..], got[0 .. BLOCK - 10]);
        try testing.expectError(error.EndOfStream, r.takeByte());
    }
}

test "[edge] - [lz4]: blocks of all four sizes are read when they are full, and one byte more is BadBlock" {
    const stream = try testing.allocator.alloc(u8, (4 << 20) + 16);
    defer testing.allocator.free(stream);
    const output = try testing.allocator.alloc(u8, 4 << 20);
    defer testing.allocator.free(output);
    for (4..8) |code| {
        const most = @as(u32, 1) << @intCast(8 + 2 * code);
        for ([_]u32{ most, most + 1 }) |len| {
            var w: std.Io.Writer = .fixed(stream);
            try writeHead(&w, 0x60, @intCast(code << 4), "");
            try w.writeInt(u32, len | STORED, .little);
            try w.splatByteAll('m', len);
            try w.writeInt(u32, 0, .little);
            var slicer: lz4.SliceDecoder = .{};
            const sliced = slicer.decode(w.buffered(), output);
            if (len == most) try testing.expectEqual(most, try sliced) else try testing.expectError(error.BadBlock, sliced);
            try expectRead(w.buffered(), 1 << 20, most, if (len == most) most else 0, if (len == most) null else error.BadBlock);
        }
    }
}

test "[edge] - [lz4]: every output limit is met to the byte, and the input stands after the last frame" {
    var random_source = std.Random.DefaultPrng.init(95);
    const random = random_source.random();
    const decoder = try testing.allocator.create(lz4.Decompressor);
    defer testing.allocator.destroy(decoder);
    var plain: [500]u8 = undefined;
    var room: [500]u8 = undefined;
    var stream: [1300]u8 = undefined;
    fill(.copies, 96, &plain);
    var w: std.Io.Writer = .fixed(&stream);
    try writeFrame(&w, plain[0..300], .{ .linked = true, .block_check = true, .check = true }, 90, random);
    try writeFrame(&w, plain[300..], .{ .size = true }, 90, random);
    try writeHead(&w, 0x60, 0x40, "");
    try w.writeAll("\x00\x00\x00\x80\x00\x00\x00\x00");
    for (0..plain.len + 1) |limit| {
        var fixed: std.Io.Reader = .fixed(w.buffered());
        decoder.init(&fixed, .{ .max_output_bytes = limit });
        var sink: std.Io.Writer = .fixed(&room);
        const end = decoder.reader.streamRemaining(&sink);
        try support.expectBytes(plain[0..limit], sink.buffered());
        if (limit == plain.len) _ = try end else {
            try testing.expectError(error.ReadFailed, end);
            try testing.expectEqual(error.OutputLimitExceeded, decoder.err.?);
        }
    }
    const len = w.end;
    try w.writeAll("rest");
    for ([_]usize{ 4, 3, 0 }) |left| {
        var fixed: std.Io.Reader = .fixed(stream[0 .. len + left]);
        decoder.init(&fixed, .{ .trailing_data = .leave });
        try decoder.reader.readSliceAll(&room);
        try testing.expectError(error.EndOfStream, decoder.reader.takeByte());
        try testing.expectEqualStrings("rest"[0..left], fixed.buffered());
    }
    var small: [3]u8 = undefined;
    var source: support.Source = .init(stream[0..len], &small, 3);
    decoder.init(&source.reader, .{ .trailing_data = .leave });
    try testing.expectError(error.ReadFailed, decoder.reader.takeByte());
    try testing.expectEqual(error.InputBufferTooSmall, decoder.err.?);
}

fn write(
    encoder: *lz4.Compressor,
    out: *std.Io.Writer,
    plain: []const u8,
    options: lz4.CompressOptions,
    flushes: []const usize,
    sizes: ?std.Random,
) !void {
    try encoder.init(out, options);
    const w = &encoder.writer;
    var at: usize = 0;
    for (0..flushes.len + 1) |i| {
        const end = if (i < flushes.len) flushes[i] else plain.len;
        while (at < end) {
            const random = sizes orelse {
                try w.writeAll(plain[at..end]);
                at = end;
                break;
            };
            const most = @as(usize, 16) << 2 * random.uintLessThan(u5, 8);
            const n = @min(1 + random.uintLessThan(usize, most), end - at);
            if (random.boolean()) _ = try w.writableSliceGreedy(1 + random.uintLessThan(usize, 32_768));
            if (random.boolean() and n <= 32_768) {
                @memcpy(try w.writableSlice(n), plain[at..][0..n]);
            } else try w.writeAll(plain[at..][0..n]);
            at += n;
            if (random.uintLessThan(usize, 4) == 0) at += try writeInto(w, plain[at..end], most);
        }
        if (i < flushes.len) try w.flush();
    }
    if (sizes != null) _ = try w.writableSliceGreedy(32_768);
    try testing.expectEqual(plain.len, try encoder.finish());
}

fn writeInto(w: *std.Io.Writer, plain: []const u8, most: usize) !usize {
    if (plain.len == 0) return 0;
    const room = try w.writableSliceGreedy(1);
    const n = @min(room.len, plain.len, most);
    @memcpy(room[0..n], plain[0..n]);
    w.advance(n);
    return n;
}

fn expectSameFrame(options: lz4.CompressOptions, plain: []const u8, flushes: []const usize, turns: usize) !void {
    const allocator = testing.allocator;
    const encoder = try allocator.create(lz4.Compressor);
    defer allocator.destroy(encoder);
    const room = try allocator.alloc(u8, lz4.compressBound(plain.len) + 4 * flushes.len);
    defer allocator.free(room);
    var whole: std.Io.Writer = .fixed(room);
    try write(encoder, &whole, plain, options, flushes, null);
    const got = try allocator.alloc(u8, plain.len);
    defer allocator.free(got);
    var slicer: lz4.SliceDecoder = .{};
    try testing.expectEqual(plain.len, try slicer.decode(whole.buffered(), got));
    try support.expectBytes(plain, got);
    const flags = whole.buffered()[4];
    try testing.expectEqual(options.preset != .fast, flags & 0x20 == 0);
    try testing.expectEqual(options.checksum, flags & 4 != 0);
    var source = std.Random.DefaultPrng.init(plain.len);
    for (0..turns) |_| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        @memset(std.mem.asBytes(encoder), 0xA5);
        try write(encoder, &out.writer, plain, options, flushes, source.random());
        try support.expectBytes(whole.buffered(), out.written());
    }
}

test "[property] - [lz4 writer]: a frame depends on its bytes alone, whatever the write sizes and requests for room" {
    const plain = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(plain);
    mixture(plain);
    for (PRESETS) |preset| {
        const turns = support.pick(usize, 1, 20, 200);
        for ([_]usize{ 0, 1, 13, 900, BLOCK - 1, BLOCK, BLOCK + 1, 2 * BLOCK, plain.len }) |len| {
            try expectSameFrame(.{ .preset = preset }, plain[0..len], &.{}, if (len <= 900) 3 * turns else turns);
        }
    }
}

test "[property] - [lz4 writer]: a frame depends on where it is flushed, and all before a flush is readable" {
    const plain = try testing.allocator.alloc(u8, 170_000);
    defer testing.allocator.free(plain);
    mixture(plain);
    const flushes = [_]usize{ 0, 1, 300, 300, 40_000, BLOCK, BLOCK + 9, 2 * BLOCK - 1, 2 * BLOCK + 70 };
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    const decoder = try testing.allocator.create(lz4.Decompressor);
    defer testing.allocator.destroy(decoder);
    for (PRESETS) |preset| {
        try expectSameFrame(.{ .preset = preset }, plain, &flushes, support.pick(usize, 1, 20, 200));
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try encoder.init(&out.writer, .{ .preset = preset });
        var at: usize = 0;
        for (flushes[0..6]) |to| {
            try encoder.writer.writeAll(plain[at..to]);
            try encoder.writer.flush();
            at = to;
            var fixed: std.Io.Reader = .fixed(out.written());
            decoder.init(&fixed, .{});
            try decoder.reader.discardAll(to -| 1000);
            try support.expectBytes(plain[to -| 1000..to], try decoder.reader.take(@min(to, 1000)));
            try testing.expectError(error.ReadFailed, decoder.reader.takeByte());
            try testing.expectEqual(error.Truncated, decoder.err.?);
        }
        var behind: [1000]u8 = undefined;
        var sink: std.Io.Writer.Discarding = .init(&behind);
        try encoder.init(&sink.writer, .{ .preset = preset });
        try encoder.writer.writeAll("abc");
        try encoder.writer.flush();
        try testing.expectEqual(7 + 4 + 3, sink.writer.end);
    }
}

test "[edge] - [lz4 writer]: 32 KiB fit in one piece at every fill, and a refused request harms nothing" {
    const plain = try testing.allocator.alloc(u8, 140_000);
    defer testing.allocator.free(plain);
    mixture(plain);
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    const Case = struct { usize, enum { ask_again, finish, flush } };
    for (PRESETS) |preset| for ([_]Case{
        .{ 0, .ask_again },   .{ 50_000, .finish },    .{ 1, .flush },
        .{ BLOCK, .finish },  .{ BLOCK, .ask_again },  .{ 32_769, .flush },
        .{ 98_304, .finish }, .{ 50_000, .ask_again }, .{ BLOCK - 1, .flush },
    }) |case| {
        const fill_to, const then = case;
        const len = fill_to + 32_768;
        const half = if (then == .flush) fill_to / 2 else 0;
        const flushes: []const usize = if (then == .flush) &.{ half, len } else &.{};
        var whole: std.Io.Writer.Allocating = .init(testing.allocator);
        defer whole.deinit();
        try write(encoder, &whole.writer, plain[0..len], .{ .preset = preset }, flushes, null);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try encoder.init(&out.writer, .{ .preset = preset });
        const w = &encoder.writer;
        try w.writeAll(plain[0..half]);
        if (then == .flush) try w.flush();
        try w.writeAll(plain[half..fill_to]);
        try testing.expectError(error.WriteFailed, w.writableSliceGreedy(BLOCK + 32_769 - w.end));
        @memcpy(try w.writableSlice(32_768), plain[fill_to..len]);
        switch (then) {
            .finish => {},
            .flush => {
                try w.flush();
                try testing.expectEqual(0, w.end);
            },
            .ask_again => {
                try testing.expectError(error.WriteFailed, w.rebase(1, w.buffer.len - w.end + 1));
                try w.rebase(0, 32_768);
                try support.expectBytes(plain[len - w.end .. len], w.buffered());
            },
        }
        try testing.expectEqual(len, try encoder.finish());
        try support.expectBytes(whole.written(), out.written());
    };
}

test "[edge] - [lz4 writer]: a request for one byte gives the rest of a block, so a stream needs few of them" {
    const plain = try testing.allocator.alloc(u8, 3 * BLOCK + 1000);
    defer testing.allocator.free(plain);
    mixture(plain);
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    for (PRESETS) |preset| for ([_]usize{ 0, 1, 40_000, BLOCK }) |flushed| {
        var whole: std.Io.Writer.Allocating = .init(testing.allocator);
        defer whole.deinit();
        try write(encoder, &whole.writer, plain, .{ .preset = preset }, &.{flushed}, null);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try encoder.init(&out.writer, .{ .preset = preset });
        try encoder.writer.writeAll(plain[0..flushed]);
        try encoder.writer.flush();
        var at = flushed;
        var requests: usize = 0;
        while (at < plain.len) : (requests += 1) at += try writeInto(&encoder.writer, plain[at..], plain.len);
        try testing.expect(requests <= 5);
        try testing.expectEqual(plain.len, try encoder.finish());
        try support.expectBytes(whole.written(), out.written());
    };
}

test "[failure] - [lz4 writer]: a reader that needs its last 32 KiB in the writer's buffer is refused" {
    const plain = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(plain);
    fill(.text, 5, plain);
    const packer = try testing.allocator.create(zipir.gzip.SliceEncoder);
    defer testing.allocator.destroy(packer);
    const coded = try testing.allocator.alloc(u8, zipir.gzip.compressBound(plain.len));
    defer testing.allocator.free(coded);
    const size = try packer.encode(plain, coded, .{ .preset = .fast });
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    for (PRESETS) |preset| for ([_]usize{ 0, BLOCK - 501 }) |flushed| {
        var sink: std.Io.Writer.Discarding = .init(&.{});
        try encoder.init(&sink.writer, .{ .preset = preset });
        try encoder.writer.writeAll(plain[0..flushed]);
        try encoder.writer.flush();
        var source: std.Io.Reader = .fixed(coded[0..size]);
        var unpacker: std.compress.flate.Decompress = .init(&source, .gzip, &.{});
        try testing.expectError(error.WriteFailed, unpacker.reader.streamRemaining(&encoder.writer));
        _ = try encoder.finish();
    };
}

test "[property] - [lz4 writer]: linked blocks find what the 64 KiB before them hold" {
    const plain = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(plain);
    fill(.noise, 101, plain[0..50_000]);
    for (50_000..plain.len) |i| plain[i] = plain[i - 50_000];
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    for ([_]zipir.Preset{ .even, .dense }) |preset| for ([_][]const usize{ &.{}, &.{ 30_000, 99_000 } }) |flushes| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try write(encoder, &out.writer, plain, .{ .preset = preset }, flushes, null);
        try testing.expect(out.written().len < 52_000);
    };
}

test "[edge] - [lz4 writer]: each preset beats the last in size, and only a flag and the sum go with the check" {
    const plain = try testing.allocator.alloc(u8, 80_000);
    defer testing.allocator.free(plain);
    mixture(plain);
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    var last: usize = plain.len;
    for (PRESETS) |preset| {
        try expectSameFrame(.{ .preset = preset, .checksum = false }, plain, &.{70_000}, 1);
        var frames: [2]std.Io.Writer.Allocating = .{ .init(testing.allocator), .init(testing.allocator) };
        defer for (&frames) |*frame| frame.deinit();
        for (&frames, [_]bool{ true, false }) |*frame, checksum| {
            try write(encoder, &frame.writer, plain, .{ .preset = preset, .checksum = checksum }, &.{}, null);
        }
        const with = frames[0].written();
        const without = frames[1].written();
        try testing.expectEqual(sumOf(plain), std.mem.readInt(u32, with[with.len - 4 ..][0..4], .little));
        try testing.expectEqual(with[4] & ~@as(u8, 4), without[4]);
        try support.expectBytes(with[7 .. with.len - 4], without[7..]);
        try testing.expect(with.len < last);
        last = with.len;
    }
}

test "[property] - [lz4 writer]: the last match starts 12 bytes before a block's end or earlier, and 5 literals follow it" {
    const writer = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(writer);
    var plain: [100]u8 = undefined;
    var room: [plain.len]u8 = undefined;
    var stream: [lz4.compressBound(plain.len)]u8 = undefined;
    for (PRESETS) |preset| for ([_]Sample{ .zeros, .copies }) |kind| {
        fill(kind, 99, &plain);
        if (kind == .copies) @memcpy(plain[50..], plain[0..50]);
        for (0..plain.len + 1) |len| {
            var source = std.Io.Reader.fixed(plain[0..len]);
            var output = std.Io.Writer.fixed(&stream);
            _ = try support.compressAll(writer, &source, &output, .{ .preset = preset });
            var reader: Plain = .{ .input = output.buffered(), .output = &room };
            try reader.frames();
            try support.expectBytes(plain[0..len], room[0..reader.len]);
            try testing.expect(reader.least_from_match >= 12);
            try testing.expect(reader.least_tail >= 5);
            if (len == plain.len) try testing.expect(reader.least_tail < len);
        }
    };
}

test "[edge] - [lz4 writer]: noise fills the bound, which stops at the largest usize" {
    const noise = try testing.allocator.alloc(u8, 2 * BLOCK + 1);
    defer testing.allocator.free(noise);
    fill(.noise, 99, noise);
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    const room = try testing.allocator.alloc(u8, lz4.compressBound(noise.len) + BLOCK);
    defer testing.allocator.free(room);
    @memset(room, 0xA5);
    for (PRESETS) |preset| for ([_]usize{ 0, 1, 300, BLOCK, BLOCK + 1, 2 * BLOCK, noise.len }) |len| {
        var out: std.Io.Writer = .fixed(room[0..lz4.compressBound(len)]);
        try write(encoder, &out, noise[0..len], .{ .preset = preset }, &.{}, null);
        try testing.expectEqual(lz4.compressBound(len), out.end);
        try testing.expect(std.mem.allEqual(u8, room[out.end..], 0xA5));
        @memset(room[0..out.end], 0xA5);
    };
    try testing.expectEqual(std.math.maxInt(usize), lz4.compressBound(std.math.maxInt(usize)));
}

test "[failure] - [lz4 writer]: the writer fails after finish and after a failed output, until init" {
    const plain = try testing.allocator.alloc(u8, 3 * BLOCK);
    defer testing.allocator.free(plain);
    fill(.noise, 100, plain);
    const encoder = try testing.allocator.create(lz4.Compressor);
    defer testing.allocator.destroy(encoder);
    for (PRESETS) |preset| {
        var sink: std.Io.Writer.Discarding = .init(&.{});
        try encoder.init(&sink.writer, .{ .preset = preset });
        try encoder.writer.writeAll("abc");
        try testing.expectEqual(3, try encoder.finish());
        try testing.expectError(error.WriteFailed, encoder.writer.writeAll("more"));
        try testing.expectError(error.WriteFailed, encoder.finish());
        var small: [100]u8 = undefined;
        for ([_]usize{ 6, 7, 90 }) |room| {
            var out: std.Io.Writer = .fixed(small[0..room]);
            encoder.init(&out, .{ .preset = preset }) catch {
                try testing.expect(room < 7);
                try testing.expectError(error.WriteFailed, encoder.writer.writeAll("x"));
                continue;
            };
            try testing.expectError(error.WriteFailed, encoder.writer.writeAll(plain));
            try testing.expectError(error.WriteFailed, encoder.writer.writeAll("x"));
            try testing.expectError(error.WriteFailed, encoder.finish());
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
        .{ "\x50hel", 3, error.Truncated },
        .{ "\x50hel", 2, error.OutputLimitExceeded },
        .{ "\xf0", 5, error.Truncated },
        .{ "\x10a\x01\x00", 5, error.Truncated },
        .{ "\x10a\x01\x00\x00", 4, error.OutputLimitExceeded },
        .{ "\x1fa\x02\x00", 21, error.BadOffset },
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
    try support.expectErrorNames(lz4.CompressError, &.{"WriteFailed"});
    try testing.expect(lz4.Decompressor.DecompressOptions == lz4.DecompressOptions);
    try testing.expect(lz4.Decompressor.DecompressError == lz4.DecompressError);
    try testing.expect(lz4.Compressor.CompressOptions == lz4.CompressOptions);
    try testing.expect(lz4.Compressor.CompressError == lz4.CompressError);
}
