//! Public contracts of the compressors as `std.Io.Writer`s.

const std = @import("std");
const zipir = @import("zipir");
const support = @import("support.zig");

const Format = zipir.Format;
const FORMATS = [_]Format{ .gzip, .zlib, .deflate, .zstd, .lz4, .snappy };
const PRESETS = [_]zipir.Preset{ .fast, .even, .dense };

fn makePlain(allocator: std.mem.Allocator, len: usize) ![]u8 {
    const plain = try allocator.alloc(u8, len);
    var random = std.Random.DefaultPrng.init(23);
    for (plain, 0..) |*b, i| b.* = switch ((i / 40_000) % 4) {
        0, 1 => if (i % 71 == 70) '\n' else "ACGTN"[(i * 13 + i / 7) % 5],
        2 => random.random().int(u8),
        else => @truncate(i / 300),
    };
    return plain;
}

const Pattern = union(enum) { sizes: usize, random, slices: usize, ints };

fn write(allocator: std.mem.Allocator, encoder: anytype, plain: []const u8, preset: zipir.Preset, pattern: Pattern) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try encoder.init(&out.writer, .{ .preset = preset });
    const w = &encoder.writer;
    var at: usize = 0;
    var random = std.Random.DefaultPrng.init(plain.len);
    while (at < plain.len) {
        const n = switch (pattern) {
            .sizes => |size| @min(size, plain.len - at),
            .random => @min(random.random().intRangeAtMost(usize, 1, 70_000), plain.len - at),
            .slices => |size| @min(size, plain.len - at),
            .ints => @min(4, plain.len - at),
        };
        switch (pattern) {
            .slices => @memcpy(try w.writableSlice(n), plain[at..][0..n]),
            .ints => if (n == 4) try w.writeInt(u32, std.mem.readInt(u32, plain[at..][0..4], .little), .little) else try w.writeAll(plain[at..][0..n]),
            else => try w.writeAll(plain[at..][0..n]),
        }
        at += n;
    }
    try std.testing.expectEqual(@as(u64, plain.len), try encoder.finish());
    return out.toOwnedSlice();
}

fn decode(allocator: std.mem.Allocator, comptime format: Format, stream: []const u8) ![]u8 {
    const decoder = try allocator.create(zipir.Decompressor(format));
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try support.decompressAll(decoder, &input, &out.writer, .{});
    return out.toOwnedSlice();
}

fn expectOutputIndependentOfWrites(allocator: std.mem.Allocator, comptime format: Format, plain: []const u8) !void {
    const encoder = try allocator.create(zipir.Compressor(format));
    defer allocator.destroy(encoder);
    for (PRESETS) |preset| {
        const whole = try write(allocator, encoder, plain, preset, .{ .sizes = plain.len });
        defer allocator.free(whole);
        const decoded = try decode(allocator, format, whole);
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, plain, decoded);
        const patterns = [_]Pattern{ .{ .sizes = 13 }, .{ .sizes = 32767 }, .{ .sizes = 32768 }, .{ .sizes = 32769 }, .{ .sizes = 65536 }, .random, .{ .slices = 32768 }, .{ .slices = 1000 }, .ints };
        for (patterns) |pattern| {
            const got = try write(allocator, encoder, plain, preset, pattern);
            defer allocator.free(got);
            try std.testing.expectEqualSlices(u8, whole, got);
        }
    }
}

test "[property] - [writer]: output depends only on the bytes, whatever the write sizes" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, support.pick(usize, 66_000, 230_000, 1_000_000));
    defer allocator.free(plain);
    inline for (.{ .gzip, .zlib, .deflate }) |format| try expectOutputIndependentOfWrites(allocator, format, plain);
}

test "[property] - [writer]: zstd output depends only on the bytes, whatever the write sizes" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, support.pick(usize, 133_000, 230_000, 1_000_000));
    defer allocator.free(plain);
    try expectOutputIndependentOfWrites(allocator, .zstd, plain);
}

test "[property] - [writer]: LZ4 and Snappy output depends only on the bytes, whatever the write sizes" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, support.pick(usize, 133_000, 230_000, 1_000_000));
    defer allocator.free(plain);
    inline for (.{ .lz4, .snappy }) |format| try expectOutputIndependentOfWrites(allocator, format, plain);
}

test "[property] - [writer]: a repeated pattern of any length gives the output of the same bytes written out" {
    const allocator = std.testing.allocator;
    const Part = struct { usize, []const u8, usize };
    const parts = [_]Part{ .{ 0, "x", 140_000 }, .{ 900, "ab", 40_000 }, .{ 70, "", 9 }, .{ 65_000, "\x00", 4097 }, .{ 3, "seven b", 1 }, .{ 0, "z", 1 }, .{ 9, "y", 0 } };
    const noise = try makePlain(allocator, 65_000);
    defer allocator.free(noise);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(allocator);
    for (parts) |part| {
        const before, const pattern, const times = part;
        try plain.appendSlice(allocator, noise[0..before]);
        for (0..times) |_| try plain.appendSlice(allocator, pattern);
    }
    inline for (.{ zipir.gzip, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }, 0..) |codec, k| {
        const encoder = try allocator.create(codec.Compressor);
        defer allocator.destroy(encoder);
        var streams: [2]std.Io.Writer.Allocating = @splat(.init(allocator));
        defer for (&streams) |*stream| stream.deinit();
        for (&streams, 0..) |*stream, way| {
            try encoder.init(&stream.writer, .{ .preset = PRESETS[k % 2] });
            const w = &encoder.writer;
            if (way == 0) try w.writeAll(plain.items) else for (parts) |part| {
                const before, const pattern, const times = part;
                var data = [_][]const u8{ noise[0..before], pattern };
                try w.writeSplatAll(&data, times);
            }
            _ = try encoder.finish();
        }
        try support.expectBytes(streams[0].written(), streams[1].written());
    }
}

test "[property] - [writer]: one-byte writes and window-sized inputs give the same output" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 98_305);
    defer allocator.free(plain);
    const encoder = try allocator.create(zipir.Compressor(.gzip));
    defer allocator.destroy(encoder);
    for ([_]usize{ 0, 1, 32767, 32768, 32769, 65536, 98304, 98305 }) |len| {
        const whole = try write(allocator, encoder, plain[0..len], .even, .{ .sizes = len + 1 });
        defer allocator.free(whole);
        const bytes = try write(allocator, encoder, plain[0..len], .even, .{ .sizes = 1 });
        defer allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, whole, bytes);
        const decoded = try decode(allocator, .gzip, whole);
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, plain[0..len], decoded);
    }
}

test "[property] - [compress bound]: a stream fits a buffer of its bound, and noise fills the whole of it" {
    const allocator = std.testing.allocator;
    const few = [_]usize{ 0, 1, 4_096, 65_536, 131_073 };
    const all = [_]usize{ 0, 1, 2, 255, 4_096, 32_767, 32_768, 32_769, 65_535, 65_536, 65_537, 98_305, 131_071, 131_072, 131_073, 196_608, 262_144, 1_048_577 };
    const sizes = support.pick([]const usize, &few, &all, &all);
    const mixed = try makePlain(allocator, sizes[sizes.len - 1]);
    defer allocator.free(mixed);
    const noise = try allocator.alloc(u8, mixed.len);
    defer allocator.free(noise);
    var random = std.Random.DefaultPrng.init(122);
    random.fill(noise);
    inline for (FORMATS) |format| {
        const compressBound = @field(zipir, @tagName(format)).compressBound;
        try std.testing.expectEqual(std.math.maxInt(usize), compressBound(std.math.maxInt(usize)));
        const encoder = try allocator.create(zipir.Compressor(format));
        defer allocator.destroy(encoder);
        for (sizes) |len| {
            const room = try allocator.alloc(u8, compressBound(len));
            defer allocator.free(room);
            for (PRESETS) |preset| for ([_][]const u8{ noise[0..len], mixed[0..len] }) |plain| {
                var out: std.Io.Writer = .fixed(room);
                try encoder.init(&out, .{ .preset = preset });
                try encoder.writer.writeAll(plain);
                try std.testing.expectEqual(@as(u64, len), try encoder.finish());
                const full = switch (format) {
                    .gzip, .zlib, .deflate => len == 65_536,
                    .zstd => len >= 1 and len <= 65_791,
                    .lz4, .snappy => true,
                };
                if (full and plain.ptr == noise.ptr) try std.testing.expectEqual(room.len, out.end);
            };
        }
    }
}

test "[property] - [slice encoder]: a slice gives the stream's bytes, in an output of exactly their length" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, support.pick(usize, 66_000, 300_000, 1_000_000));
    defer allocator.free(plain);
    inline for (FORMATS) |format| {
        const namespace = @field(zipir, @tagName(format));
        const output = try allocator.alloc(u8, namespace.compressBound(plain.len));
        defer allocator.free(output);
        const encoder = try allocator.create(namespace.SliceEncoder);
        defer allocator.destroy(encoder);
        const compressor = try allocator.create(namespace.Compressor);
        defer allocator.destroy(compressor);
        for (PRESETS) |preset| for ([_]usize{ 0, 300, plain.len }) |len| {
            var stream: std.Io.Writer.Allocating = .init(allocator);
            defer stream.deinit();
            try compressor.init(&stream.writer, .{ .preset = preset });
            if (format == .zstd) compressor.pledge(len);
            try compressor.writer.writeAll(plain[0..len]);
            _ = try compressor.finish();
            const whole = stream.written();
            for ([_]usize{ output.len, whole.len }) |room| {
                const n = try encoder.encode(plain[0..len], output[0..room], .{ .preset = preset });
                try support.expectBytes(whole, output[0..n]);
            }
            for ([_]usize{ 0, whole.len - 1 }) |room| {
                try std.testing.expectError(error.OutputTooSmall, encoder.encode(plain[0..len], output[0..room], .{ .preset = preset }));
            }
        };
    }
}

test "[edge] - [writer]: a contiguous request of 32 KiB fits at every fill" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 131_072 + 32_768);
    defer allocator.free(plain);
    const cases = .{
        .{ .deflate, [_]usize{ 0, 1, 32767, 32768, 32769, 50000, 65535 } },
        .{ .zstd, [_]usize{ 0, 98_304, 98_305, 131_071, 131_072 } },
        .{ .lz4, [_]usize{ 0, 32_769, 65_535, 65_536, 131_072 } },
        .{ .snappy, [_]usize{ 0, 32_768, 32_769, 65_535, 65_536 } },
    };
    inline for (cases) |case| {
        const encoder = try allocator.create(zipir.Compressor(case[0]));
        defer allocator.destroy(encoder);
        for (case[1], 0..) |fill, i| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try encoder.init(&out.writer, .{});
            try encoder.writer.writeAll(plain[0..fill]);
            const slice = try encoder.writer.writableSlice(32768);
            try std.testing.expectEqual(@as(usize, 32768), slice.len);
            @memcpy(slice, plain[fill..][0..32768]);
            if (i % 2 == 1) try encoder.writer.flush();
            _ = try encoder.finish();
            const decoded = try decode(allocator, case[0], out.written());
            defer allocator.free(decoded);
            try std.testing.expectEqualSlices(u8, plain[0 .. fill + 32768], decoded);
        }
    }
}

test "[edge] - [writer]: room asked for at a full block and left unused changes no byte" {
    const allocator = std.testing.allocator;
    const plain = try allocator.alloc(u8, 3 * 131_072);
    defer allocator.free(plain);
    const mixed = try makePlain(allocator, support.pick(usize, 10_000, plain.len, plain.len));
    defer allocator.free(mixed);
    @memcpy(plain[0..mixed.len], mixed);
    @memset(plain[mixed.len..], 'z');
    const sizes = [_]usize{ 32_768, 65_536, 131_072, 262_144, 393_216 };
    inline for (FORMATS) |format| {
        const encoder = try allocator.create(zipir.Compressor(format));
        defer allocator.destroy(encoder);
        for (support.pick([]const usize, if (format == .zstd) sizes[2..4] else sizes[1..3], &sizes, &sizes)) |len| {
            for (PRESETS) |preset| {
                const whole = try write(allocator, encoder, plain[0..len], preset, .{ .sizes = len });
                defer allocator.free(whole);
                for (support.pick([]const usize, &.{ 0, 1, 32_768 }, &.{ 0, 1, 5000, 32_768 }, &.{ 0, 1, 5000, 32_768 })) |room| {
                    var out: std.Io.Writer.Allocating = .init(allocator);
                    defer out.deinit();
                    try encoder.init(&out.writer, .{ .preset = preset });
                    var source = std.Io.Reader.fixed(plain[0..len]);
                    if (room == 0) _ = try source.streamRemaining(&encoder.writer) else try encoder.writer.writeAll(plain[0..len]);
                    _ = try encoder.writer.writableSliceGreedy(room);
                    _ = try encoder.finish();
                    try std.testing.expectEqualSlices(u8, whole, out.written());
                }
            }
        }
    }
}

test "[integration] - [writer]: flush makes everything written so far decodable" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 150_000);
    defer allocator.free(plain);
    inline for (FORMATS) |format| {
        const encoder = try allocator.create(zipir.Compressor(format));
        defer allocator.destroy(encoder);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try encoder.init(&out.writer, .{});
        try encoder.writer.writeAll(plain[0..70_000]);
        try encoder.writer.flush();
        const at_flush = out.written().len;
        const decoder = try allocator.create(zipir.Decompressor(format));
        defer allocator.destroy(decoder);
        var partial = std.Io.Reader.fixed(out.written()[0..at_flush]);
        decoder.init(&partial, .{});
        try decoder.reader.discardAll(70_000);
        if (format == .snappy) {
            try std.testing.expectError(error.EndOfStream, decoder.reader.peekByte());
        } else {
            try std.testing.expectError(error.ReadFailed, decoder.reader.peekByte());
            try std.testing.expect(decoder.err.? == error.Truncated);
        }
        try encoder.writer.flush();
        try encoder.writer.writeAll(plain[70_000..]);
        try std.testing.expectEqual(@as(u64, plain.len), try encoder.finish());
        const decoded = try decode(allocator, format, out.written());
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, plain, decoded);
    }
}

const Output = struct {
    writer: std.Io.Writer,
    flushed: bool = false,

    fn init(buffer: []u8) Output {
        return .{ .writer = .{ .vtable = &.{ .drain = std.Io.Writer.fixedDrain, .flush = flush }, .buffer = buffer } };
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *Output = @alignCast(@fieldParentPtr("writer", w));
        self.flushed = true;
    }
};

test "[integration] - [writer]: flush and finish hand every byte on and leave flushing the output to the caller" {
    const allocator = std.testing.allocator;
    const plain = support.repeat("handed on, not flushed\n", 20);
    var stream: [4 * plain.len]u8 = undefined;
    inline for (.{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }) |Codec| {
        const encoder = try allocator.create(Codec.Compressor);
        defer allocator.destroy(encoder);
        const decoder = try allocator.create(Codec.Decompressor);
        defer allocator.destroy(decoder);
        var output: Output = .init(&stream);
        try encoder.init(&output.writer, .{});
        try encoder.writer.writeAll(plain);
        try encoder.writer.flush();
        var input = std.Io.Reader.fixed(output.writer.buffered());
        decoder.init(&input, .{});
        try std.testing.expectEqualStrings(plain, try decoder.reader.take(plain.len));
        _ = try encoder.finish();
        try std.testing.expect(!output.flushed);
    }
}

test "[failure] - [writer]: every call fails after finish and after a failed output, until the next init, in every format" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(5);
    const noise = try allocator.alloc(u8, 400_000);
    defer allocator.free(noise);
    random.fill(noise);
    inline for (.{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }) |Codec| {
        const encoder = try allocator.create(Codec.Compressor);
        defer allocator.destroy(encoder);
        const w = &encoder.writer;
        for ([_]bool{ true, false, true }) |whole| {
            var stream: [70_000]u8 = undefined;
            var output = std.Io.Writer.fixed(stream[0..if (whole) 200 else 30]);
            try encoder.init(&output, .{});
            if (whole) {
                try w.writeAll("abc");
                _ = try encoder.finish();
            } else try std.testing.expectError(error.WriteFailed, w.writeAll(noise));
            const end = output.end;
            output.buffer = &stream;
            for (0..2) |_| {
                try std.testing.expectError(error.WriteFailed, w.flush());
                try std.testing.expectError(error.WriteFailed, w.writeAll("more"));
                try std.testing.expectError(error.WriteFailed, w.writableSlice(1));
                try std.testing.expectError(error.WriteFailed, encoder.finish());
            }
            try std.testing.expectEqual(end, output.end);
        }
        var room: [200]u8 = undefined;
        var output = std.Io.Writer.fixed(&room);
        try encoder.init(&output, .{});
        try w.writeAll("abc");
        const end = output.end;
        var full = std.Io.Writer.fixed(&.{});
        if (encoder.init(&full, .{})) |_| try std.testing.expectError(error.WriteFailed, encoder.finish()) else |e| {
            try std.testing.expectEqual(error.WriteFailed, e);
            full.buffer = room[end..];
            try std.testing.expectError(error.WriteFailed, w.flush());
            try std.testing.expectError(error.WriteFailed, encoder.finish());
        }
        try std.testing.expectEqual(end, output.end);
    }
}

test "[failure] - [writer]: an output that is full at any byte of a stream makes the writer fail, in every format" {
    const allocator = std.testing.allocator;
    const plain = support.repeat("full at any byte\n", 6);
    var stream: [4 * plain.len]u8 = undefined;
    inline for (.{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }) |Codec| {
        const encoder = try allocator.create(Codec.Compressor);
        defer allocator.destroy(encoder);
        var output = std.Io.Writer.fixed(&stream);
        try writeWhole(encoder, &output, plain);
        const len = output.end;
        for (0..len + 1) |room| {
            output = std.Io.Writer.fixed(stream[0..room]);
            const written = writeWhole(encoder, &output, plain);
            if (room < len) try std.testing.expectError(error.WriteFailed, written) else try written;
        }
    }
}

fn writeWhole(encoder: anytype, output: *std.Io.Writer, plain: []const u8) !void {
    try encoder.init(output, .{});
    try encoder.writer.writeAll(plain);
    _ = try encoder.finish();
}

test "[property] - [writer]: room asked for with bytes to keep comes behind those bytes, or not at all" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 200_000);
    defer allocator.free(plain);
    inline for (.{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }) |Codec| {
        const encoder = try allocator.create(Codec.Compressor);
        defer allocator.destroy(encoder);
        for ([_]usize{ 5_000, 20_000, 32_768 }) |n| for ([_]usize{ 1, 20_000, 32_768 }) |kept| {
            var discard: std.Io.Writer.Discarding = .init(&.{});
            try encoder.init(&discard.writer, .{ .preset = .fast });
            const w = &encoder.writer;
            var at: usize = 0;
            while (at + n <= plain.len) : (at += n) {
                const room = w.writableSliceGreedyPreserve(kept, n) catch |e| {
                    try std.testing.expectEqual(error.WriteFailed, e);
                    break;
                };
                try std.testing.expect(std.mem.endsWith(u8, w.buffer[0..w.end], plain[at -| kept..at]));
                @memcpy(room[0..n], plain[at..][0..n]);
                w.advance(n);
            }
        };
    }
}

test "[property] - [writer]: BGZF output depends only on the bytes, and its errors are named" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 300_000);
    defer allocator.free(plain);
    const encoder = try allocator.create(zipir.bgzf.Compressor);
    defer allocator.destroy(encoder);
    var whole: std.Io.Writer.Allocating = .init(allocator);
    defer whole.deinit();
    try encoder.init(&whole.writer, .{ .split = .lines, .preset = .fast });
    try encoder.writer.writeAll(plain);
    _ = try encoder.finish();
    for ([_]usize{ 1, 4099, 65536, 130561 }) |size| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try encoder.init(&out.writer, .{ .split = .lines, .preset = .fast });
        var at: usize = 0;
        while (at < plain.len) : (at += size) try encoder.writer.writeAll(plain[at..@min(plain.len, at + size)]);
        _ = try encoder.finish();
        try std.testing.expectEqualSlices(u8, whole.written(), out.written());
    }
    var none: [0]zipir.bgzf.IndexEntry = .{};
    var index: zipir.bgzf.IndexBuilder = .init(&none);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try encoder.init(&discard.writer, .{ .index = &index });
    try std.testing.expectError(error.WriteFailed, encoder.writer.writeAll(plain));
    try std.testing.expectEqual(@as(?zipir.bgzf.CompressError, error.IndexFull), encoder.err);
}

test "[property] - [writer]: a source that fills the room it is given is called once per 16 KiB at most" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 200_000);
    defer allocator.free(plain);
    const most = plain.len / (16 << 10) + 4;
    var output: [4096]u8 = undefined;
    inline for (.{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }) |codec| {
        const writes_blocks = codec == zipir.bgzf or codec == zipir.zstd or codec == zipir.lz4 or codec == zipir.snappy;
        const encoder = try allocator.create(codec.Compressor);
        defer allocator.destroy(encoder);
        for ([_]zipir.Preset{ .fast, .even }, [_]usize{ 1, 4096 }) |preset, least| {
            var sink: support.Sink = .{ .output = &output };
            try encoder.init(&sink.writer, .{ .preset = preset });
            var at: usize = 0;
            var calls: usize = 0;
            while (at < plain.len) : (calls += 1) {
                const room = try encoder.writer.writableSliceGreedy(least);
                const n = @min(room.len, plain.len - at);
                @memcpy(room[0..n], plain[at..][0..n]);
                encoder.writer.advance(n);
                at += n;
            }
            _ = try encoder.finish();
            try std.testing.expect(calls <= most and (sink.calls <= 2 * most or !writes_blocks));
        }
    }
}
