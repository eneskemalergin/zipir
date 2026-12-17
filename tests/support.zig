//! Bounded input and output adapters and shared checks for the contract suites. A long property takes its size
//! from `pick(unit, full, long)` at the suite's `scale`: `unit` in `zig build test`, the size it was written for at
//! `full`, and a campaign at `long`; `validation/` compiles the suites at `full` and `long`. `bgzfBlock` frames a gzip
//! member of any decoded size as a BGZF block, past what `bgzf.BlockEncoder` takes, for blocks a writer would refuse.
//! `expectBytes` compares by vectors first, since `std.testing.expectEqualSlices` reads one byte at a time.

const std = @import("std");
const zipir = @import("zipir");
const scale = @import("scale").scale;

pub fn pick(comptime T: type, unit: T, full: T, long: T) T {
    return switch (scale) {
        .unit => unit,
        .full => full,
        .long => long,
    };
}

pub inline fn repeat(comptime bytes: []const u8, comptime n: usize) *const [bytes.len * n]u8 {
    return comptime @ptrCast(&@as([n][bytes.len]u8, @splat(bytes[0..bytes.len].*)));
}

pub fn expectBytes(expected: []const u8, actual: []const u8) !void {
    if (!std.mem.eql(u8, expected, actual)) return std.testing.expectEqualSlices(u8, expected, actual);
}

pub const Source = struct {
    reader: std.Io.Reader,
    bytes: []const u8,
    position: usize = 0,
    chunk: usize,
    calls: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    failed: bool = false,
    split_at: usize = std.math.maxInt(usize),

    pub fn init(bytes: []const u8, buffer: []u8, chunk: usize) Source {
        return .{ .reader = .{ .vtable = &.{ .stream = read }, .buffer = buffer, .seek = 0, .end = 0 }, .bytes = bytes, .chunk = chunk };
    }

    fn read(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Source = @alignCast(@fieldParentPtr("reader", reader));
        self.calls += 1;
        if (self.position >= self.fail_at) {
            self.failed = true;
            return error.ReadFailed;
        }
        if (self.position == self.bytes.len) return error.EndOfStream;
        const split_left = if (self.position < self.split_at) self.split_at - self.position else std.math.maxInt(usize);
        const n = limit.minInt(@min(self.chunk, self.bytes.len - self.position, self.fail_at - self.position, split_left));
        const written = try writer.write(self.bytes[self.position..][0..n]);
        self.position += written;
        return written;
    }
};

pub const Sink = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    output: []u8,
    sink: ?[]u8 = null,
    oracle: ?*std.Io.Reader = null,
    count: usize = 0,
    calls: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    mismatch: bool = false,
    max_drain: usize = std.math.maxInt(usize),

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Sink = @alignCast(@fieldParentPtr("writer", writer));
        self.calls += 1;
        const start = self.count;
        for (data, 0..) |bytes, i| {
            const repeats = if (i + 1 == data.len) splat else 1;
            for (0..repeats) |_| {
                var offset: usize = 0;
                while (offset < bytes.len) {
                    if (self.count - start == self.max_drain) return self.count - start;
                    const n = @min(bytes.len - offset, self.output.len, self.max_drain - (self.count - start));
                    if (n == 0 or self.count > self.fail_at or n > self.fail_at - self.count) return error.WriteFailed;
                    @memcpy(self.output[0..n], bytes[offset..][0..n]);
                    std.mem.doNotOptimizeAway(self.output.ptr);
                    if (self.sink) |dest| {
                        if (self.count > dest.len or n > dest.len - self.count) return error.WriteFailed;
                        @memcpy(dest[self.count..][0..n], self.output[0..n]);
                    }
                    if (self.oracle) |oracle| {
                        const expected = oracle.take(n) catch {
                            self.mismatch = true;
                            return error.WriteFailed;
                        };
                        if (!std.mem.eql(u8, expected, self.output[0..n])) {
                            self.mismatch = true;
                            return error.WriteFailed;
                        }
                    }
                    self.count += n;
                    offset += n;
                }
            }
        }
        return self.count - start;
    }
};

pub fn decompressAll(decoder: anytype, reader: *std.Io.Reader, writer: *std.Io.Writer, options: std.meta.Child(@TypeOf(decoder)).DecompressOptions) !u64 {
    decoder.init(reader, options);
    return decoder.reader.streamRemaining(writer) catch |err| switch (err) {
        error.ReadFailed => decoder.err.?,
        error.WriteFailed => error.WriteFailed,
    };
}

pub fn compressAll(encoder: anytype, reader: *std.Io.Reader, writer: *std.Io.Writer, options: std.meta.Child(@TypeOf(encoder)).CompressOptions) !u64 {
    try encoder.init(writer, options);
    _ = try reader.streamRemaining(&encoder.writer);
    return encoder.finish();
}

pub fn encodeRoundtrip(
    comptime Codec: type,
    encoder: *Codec.Compressor,
    container: std.compress.flate.Container,
    plain: []const u8,
    options: Codec.CompressOptions,
    chunk: usize,
    capacity: usize,
    encoded: []u8,
) ![]const u8 {
    return encodeRoundtripOut(Codec, encoder, container, plain, options, chunk, capacity, 13, 7, encoded);
}

pub fn encodeRoundtripOut(
    comptime Codec: type,
    encoder: *Codec.Compressor,
    container: std.compress.flate.Container,
    plain: []const u8,
    options: Codec.CompressOptions,
    chunk: usize,
    capacity: usize,
    out_capacity: usize,
    max_drain: usize,
    encoded: []u8,
) ![]const u8 {
    var in_buffer: [17]u8 = undefined;
    var source = Source.init(plain, in_buffer[0..capacity], chunk);
    var out_buffer: [64]u8 = undefined;
    var output = Sink{ .output = out_buffer[0..out_capacity], .sink = encoded, .max_drain = max_drain };
    try std.testing.expectEqual(@as(u64, plain.len), try compressAll(encoder, &source.reader, &output.writer, options));
    const stream = encoded[0..output.count];
    var compressed = std.Io.Reader.fixed(stream);
    var oracle = std.Io.Reader.fixed(plain);
    var decoded_buffer: [1031]u8 = undefined;
    var sink = Sink{ .output = &decoded_buffer, .oracle = &oracle };
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder: std.compress.flate.Decompress = .init(&compressed, container, &window);
    try std.testing.expectEqual(@as(u64, plain.len), try decoder.reader.streamRemaining(&sink.writer));
    try std.testing.expect(!sink.mismatch);
    try std.testing.expectEqual(plain.len, sink.count);
    return stream;
}

pub fn expectBoundedFlips(decoder: anytype, stream: []const u8, trials: usize, seed: u64) !void {
    const Decoder = std.meta.Child(@TypeOf(decoder));
    const mutated = try std.testing.allocator.dupe(u8, stream);
    defer std.testing.allocator.free(mutated);
    var rng = std.Random.DefaultPrng.init(seed);
    var scratch: [64]u8 = undefined;
    var buffer: [17]u8 = undefined;
    const limit = 1 << 20;
    for (0..trials) |_| {
        @memcpy(mutated, stream);
        mutated[rng.random().uintLessThan(usize, mutated.len)] ^= @as(u8, 1) << rng.random().int(u3);
        var source = Source.init(mutated, &buffer, 7);
        var sink = Sink{ .output = &scratch };
        if (decompressAll(decoder, &source.reader, &sink.writer, .{ .max_output_bytes = limit })) |n| {
            try std.testing.expect(n <= limit);
        } else |err| try expectDataError(Decoder.DecompressError, err);
    }
}

pub fn expectDataError(comptime Documented: type, err: anyerror) !void {
    switch (err) {
        error.ReadFailed, error.InputBufferTooSmall, error.PeekTooLarge, error.WriteFailed => return err,
        else => {},
    }
    for (std.meta.tags(Documented)) |documented| {
        if (err == documented) return;
    }
    return err;
}

pub fn expectErrorNames(comptime Set: type, expected: []const []const u8) !void {
    const actual = std.meta.fieldNames(Set);
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected) |name| {
        for (actual) |other| {
            if (std.mem.eql(u8, other, name)) break;
        } else return error.MissingError;
    }
}

pub fn expectSliceMatchesReader(
    comptime Namespace: type,
    slicer: *Namespace.SliceDecoder,
    reader_decoder: *Namespace.Decompressor,
    stream: []const u8,
    buffer: []u8,
    scratch: []u8,
) !void {
    const output = buffer[0..scratch.len];
    const after = buffer[scratch.len..@min(buffer.len, scratch.len + 64)];
    @memset(after, 0xa5);
    const sliced = slicer.decode(stream, output);
    try std.testing.expect(std.mem.allEqual(u8, after, 0xa5));
    var input = std.Io.Reader.fixed(stream);
    var sink = std.Io.Writer.fixed(scratch);
    const read = decompressAll(reader_decoder, &input, &sink, .{ .max_output_bytes = output.len });
    if (Namespace == zipir.zstd) {
        if (read) |_| {} else |err| if (err == error.WindowTooLarge) {
            if (sliced) |got| {
                try std.testing.expect(sink.end <= got);
                try std.testing.expectEqualSlices(u8, scratch[0..sink.end], output[0..sink.end]);
            } else |_| {}
            return;
        }
    }
    if (read) |n| {
        const got = try sliced;
        try std.testing.expectEqual(@as(usize, @intCast(n)), got);
        try std.testing.expectEqualSlices(u8, scratch[0..got], output[0..got]);
    } else |err| {
        try std.testing.expectError(err, sliced);
    }
}

const SLICE_SIZES = [_]usize{ 0, 1, 2, 17, 288, 289, 290, 1000, 5000, 16_383, 16_384, 40_000, 200_000 };
const SLICE_SIZES_UNIT = [_]usize{ 0, 1, 2, 17, 288, 289, 290, 16_383, 16_384, 40_000, 140_000 };
const SLICE_SIZES_LONG = SLICE_SIZES ++ [_]usize{ 65_535, 65_536, 131_072, 131_073, 500_000 };

pub fn expectSliceDecoderPropertyScaled(comptime Namespace: type) !void {
    try expectSliceDecoderProperty(
        Namespace,
        std.testing.allocator,
        pick([]const usize, &SLICE_SIZES_UNIT, &SLICE_SIZES, &SLICE_SIZES_LONG),
        pick(usize, 1, 64, 1024),
    );
}

pub fn expectSliceDecoderProperty(comptime Namespace: type, allocator: std.mem.Allocator, sizes: []const usize, positions: usize) !void {
    const slicer = try allocator.create(Namespace.SliceDecoder);
    defer allocator.destroy(slicer);
    const reader_decoder = try allocator.create(Namespace.Decompressor);
    defer allocator.destroy(reader_decoder);
    const encoder = try allocator.create(Namespace.Compressor);
    defer allocator.destroy(encoder);
    const plain = try allocator.alloc(u8, std.mem.max(usize, sizes));
    defer allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(0x511ce);
    for (plain, 0..) |*b, i| b.* = if (i % 5000 < 3500) "ACGTN\n"[(i * 7 + i / 13) % 6] else rng.random().int(u8);
    const output = try allocator.alloc(u8, plain.len + 364);
    defer allocator.free(output);
    const scratch = try allocator.alloc(u8, plain.len + 300);
    defer allocator.free(scratch);
    var stream_buffer: std.Io.Writer.Allocating = .init(allocator);
    defer stream_buffer.deinit();
    for (sizes) |size| {
        for ([_]Namespace.CompressOptions{ .{ .preset = .fast }, .{ .preset = .even }, .{ .preset = .dense } }) |options| {
            stream_buffer.clearRetainingCapacity();
            var source = std.Io.Reader.fixed(plain[0..size]);
            _ = try compressAll(encoder, &source, &stream_buffer.writer, options);
            const stream = stream_buffer.written();
            try std.testing.expectEqual(size, try slicer.decode(stream, output[0..size]));
            try std.testing.expectEqualSlices(u8, plain[0..size], output[0..size]);
            const room = [_]usize{ size / 3, size -| 1, size, size + 300 };
            for (room) |len| try expectSliceMatchesReader(Namespace, slicer, reader_decoder, stream, output, scratch[0..len]);
            const small = stream.len <= 400;
            const damaged = try allocator.dupe(u8, stream);
            defer allocator.free(damaged);
            for (0..if (small) stream.len else positions) |k| {
                const at = if (small) k else rng.random().uintLessThan(usize, stream.len);
                for (room) |len| try expectSliceMatchesReader(Namespace, slicer, reader_decoder, stream[0..at], output, scratch[0..len]);
                for ([_]u8{ 0x01, 0x80 }) |bit| {
                    damaged[at] ^= bit;
                    for (room) |len| try expectSliceMatchesReader(Namespace, slicer, reader_decoder, damaged, output, scratch[0..len]);
                    damaged[at] ^= bit;
                }
            }
        }
    }
}

pub fn bgzfBlock(out: []u8, plain: []const u8, extra: []const u8, bsize_delta: i32) ![]u8 {
    const member_buffer = try std.testing.allocator.alloc(u8, plain.len + plain.len / 8 + 1024);
    defer std.testing.allocator.free(member_buffer);
    var reader = std.Io.Reader.fixed(plain);
    var writer = std.Io.Writer.fixed(member_buffer);
    const encoder = try std.testing.allocator.create(zipir.Compressor(.gzip));
    defer std.testing.allocator.destroy(encoder);
    _ = try compressAll(encoder, &reader, &writer, .{});
    const body = writer.buffered()[10..];
    const xlen = extra.len + 6;
    const size = 12 + xlen + body.len;
    if (size > out.len or size > 1 << 16) return error.NoSpaceLeft;
    @memcpy(out[0..10], "\x1f\x8b\x08\x04\x00\x00\x00\x00\x00\xff");
    std.mem.writeInt(u16, out[10..12], @intCast(xlen), .little);
    @memcpy(out[12..][0..extra.len], extra);
    @memcpy(out[12 + extra.len ..][0..4], "BC\x02\x00");
    std.mem.writeInt(u16, out[16 + extra.len ..][0..2], @intCast(@as(i32, @intCast(size)) - 1 + bsize_delta), .little);
    @memcpy(out[12 + xlen ..][0..body.len], body);
    return out[0..size];
}
