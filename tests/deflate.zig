//! Public raw DEFLATE contracts: a DEFLATE stream with no framing around it and no check.

const std = @import("std");
const support = @import("support.zig");
const zipir = @import("zipir");
const deflate = zipir.deflate;

const Compressor = zipir.Compressor(.deflate);
const Decompressor = zipir.Decompressor(.deflate);

fn decode(decoder: *Decompressor, stream: []const u8, expected: []const u8, chunk: usize, options: deflate.DecompressOptions) !void {
    var input_buffer: [17]u8 = undefined;
    var source = support.Source.init(stream, &input_buffer, chunk);
    var oracle = std.Io.Reader.fixed(expected);
    var scratch: [13]u8 = undefined;
    var sink = support.Sink{ .output = &scratch, .oracle = &oracle, .max_drain = 7 };
    try std.testing.expectEqual(@as(u64, expected.len), try support.decompressAll(decoder, &source.reader, &sink.writer, options));
    try std.testing.expect(!sink.mismatch);
    try std.testing.expectEqual(expected.len, sink.count);
}

test "[edge] - [raw deflate]: empty input is one empty final fixed block at every preset" {
    const encoder = try std.testing.allocator.create(Compressor);
    defer std.testing.allocator.destroy(encoder);
    const decoder = try std.testing.allocator.create(Decompressor);
    defer std.testing.allocator.destroy(decoder);
    for ([_]deflate.CompressOptions{ .{ .preset = .fast }, .{}, .{ .preset = .dense } }) |options| {
        var bytes: [2]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        var reader = std.Io.Reader.fixed("");
        try std.testing.expectEqual(@as(u64, 0), try support.compressAll(encoder, &reader, &writer, options));
        try std.testing.expectEqualSlices(u8, "\x03\x00", writer.buffered());
    }
    try decode(decoder, "\x03\x00", "", 1, .{});
}

test "[property] - [raw deflate]: output equals the gzip payload and decodes with std and zipir through short I/O" {
    const encoder = try std.testing.allocator.create(Compressor);
    defer std.testing.allocator.destroy(encoder);
    const gzip_encoder = try std.testing.allocator.create(zipir.Compressor(.gzip));
    defer std.testing.allocator.destroy(gzip_encoder);
    const decoder = try std.testing.allocator.create(Decompressor);
    defer std.testing.allocator.destroy(decoder);
    var plain: [131073]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(1414);
    for (&plain) |*b| b.* = 'a' + rng.random().uintLessThan(u8, 4);
    rng.random().bytes(plain[65536..98304]);
    const raw = try std.testing.allocator.alloc(u8, plain.len + 64);
    defer std.testing.allocator.free(raw);
    const member = try std.testing.allocator.alloc(u8, plain.len + 64);
    defer std.testing.allocator.free(member);
    for ([_]deflate.CompressOptions{ .{ .preset = .fast }, .{}, .{ .preset = .dense } }) |options| {
        for (support.pick([]const usize, &.{ 1, 32769, 65537 }, &.{ 1, 257, 32768, 32769, 65537, 131073 }, &.{ 1, 257, 32767, 32768, 32769, 65535, 65536, 65537, 98304, 131072, 131073 })) |n| {
            const stream = try support.encodeRoundtrip(deflate, encoder, .raw, plain[0..n], options, 997, 17, raw);
            var reader = std.Io.Reader.fixed(plain[0..n]);
            var gzip_writer = std.Io.Writer.fixed(member);
            _ = try support.compressAll(gzip_encoder, &reader, &gzip_writer, options);
            try std.testing.expectEqualSlices(u8, gzip_writer.buffered()[10 .. gzip_writer.buffered().len - 8], stream);
            try decode(decoder, stream, plain[0..n], 257, .{});
        }
    }
}

test "[property] - [raw deflate]: what is written after a flush decodes without the bytes before it" {
    const encoder = try std.testing.allocator.create(Compressor);
    defer std.testing.allocator.destroy(encoder);
    const decoder = try std.testing.allocator.create(Decompressor);
    defer std.testing.allocator.destroy(decoder);
    const plain = support.repeat("the same bytes before a flush and after it\n", 20);
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        var bytes: [2 * plain.len]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try encoder.init(&writer, .{ .preset = preset });
        try encoder.writer.writeAll(plain);
        try encoder.writer.flush();
        const flushed = writer.end;
        try encoder.writer.writeAll(plain);
        _ = try encoder.finish();
        try decode(decoder, writer.buffered(), support.repeat(plain, 2), 9, .{});
        try decode(decoder, writer.buffered()[flushed..], plain, 9, .{});
    }
}

test "[integration] - [raw deflate decompressor]: streams from std's compressor decode through short I/O" {
    const decoder = try std.testing.allocator.create(Decompressor);
    defer std.testing.allocator.destroy(decoder);
    var plain: [70001]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(1415);
    for (&plain) |*b| b.* = "ACGTN\n"[rng.random().uintLessThan(u8, 6)];
    const compressor = try std.testing.allocator.create(std.compress.flate.Compress);
    defer std.testing.allocator.destroy(compressor);
    const window = try std.testing.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer std.testing.allocator.free(window);
    const stream = try std.testing.allocator.alloc(u8, plain.len + 1024);
    defer std.testing.allocator.free(stream);
    for ([_]std.compress.flate.Compress.Options{ .level_1, .level_6, .level_9 }) |options| {
        var writer = std.Io.Writer.fixed(stream);
        compressor.* = try .init(&writer, window, .raw, options);
        const used = plain[0..support.pick(usize, 40_001, plain.len, plain.len)];
        try compressor.writer.writeAll(used);
        try compressor.finish();
        for ([_]usize{ 1, 17, 4099 }) |chunk| try decode(decoder, writer.buffered(), used, chunk, .{});
    }
}

test "[edge] - [raw deflate decompressor]: bytes after the final block are rejected or left unread" {
    const decoder = try std.testing.allocator.create(Decompressor);
    defer std.testing.allocator.destroy(decoder);
    const stream = "\x03\x00" ++ "bytes after the stream";
    var buffer: [17]u8 = undefined;
    var source = support.Source.init(stream, &buffer, 1);
    var scratch: [1]u8 = undefined;
    var sink = support.Sink{ .output = &scratch };
    try std.testing.expectError(error.TrailingData, support.decompressAll(decoder, &source.reader, &sink.writer, .{}));
    var reader = std.Io.Reader.fixed(stream);
    try std.testing.expectEqual(@as(u64, 0), try support.decompressAll(decoder, &reader, &sink.writer, .{ .trailing_data = .leave }));
    try std.testing.expectEqualStrings("bytes after the stream", try reader.take(stream.len - 2));
}

test "[failure] - [raw deflate decompressor]: every prefix is truncated, and limits and small buffers give documented errors" {
    const decoder = try std.testing.allocator.create(Decompressor);
    defer std.testing.allocator.destroy(decoder);
    const encoder = try std.testing.allocator.create(Compressor);
    defer std.testing.allocator.destroy(encoder);
    var plain: [5000]u8 = undefined;
    for (&plain, 0..) |*b, i| b.* = @truncate(i * 7 / 3);
    var raw: [6000]u8 = undefined;
    var writer = std.Io.Writer.fixed(&raw);
    var reader = std.Io.Reader.fixed(&plain);
    _ = try support.compressAll(encoder, &reader, &writer, .{});
    const stream = writer.buffered();
    var scratch: [64]u8 = undefined;
    var buffer: [17]u8 = undefined;
    for (0..stream.len) |n| {
        var source = support.Source.init(stream[0..n], &buffer, 5);
        var sink = support.Sink{ .output = &scratch };
        try std.testing.expectError(error.Truncated, support.decompressAll(decoder, &source.reader, &sink.writer, .{}));
    }
    var source = support.Source.init(stream, &buffer, 5);
    var sink = support.Sink{ .output = &scratch };
    try std.testing.expectError(error.OutputLimitExceeded, support.decompressAll(decoder, &source.reader, &sink.writer, .{ .max_output_bytes = plain.len - 1 }));
    var small: [15]u8 = undefined;
    source = support.Source.init(stream, &small, 5);
    try std.testing.expectEqual(@as(u64, plain.len), try support.decompressAll(decoder, &source.reader, &sink.writer, .{}));
    source = support.Source.init(stream, &small, 5);
    try std.testing.expectError(error.InputBufferTooSmall, support.decompressAll(decoder, &source.reader, &sink.writer, .{ .trailing_data = .leave }));
    try decode(decoder, stream, &plain, 5, .{ .max_output_bytes = plain.len });
}

test "[fuzz] - [raw deflate decompressor]: bounded bit flips end in success or a documented error within the limit" {
    const decoder = try std.testing.allocator.create(Decompressor);
    defer std.testing.allocator.destroy(decoder);
    const copies = @embedFile("data/synthetic/copy-boundaries.gz");
    try support.expectBoundedFlips(decoder, copies[10 .. copies.len / 2 - 8], support.pick(usize, 10, 2000, 200_000), 91240);
    const short = @embedFile("data/synthetic/short6.gz");
    try support.expectBoundedFlips(decoder, short[10 .. short.len - 8], support.pick(usize, 200, 2000, 200_000), 91241);
}

test "[unit] - [raw deflate]: the public error set names exactly the documented errors" {
    const expected = [_][]const u8{ "BadBlock", "BadDistance", "BadHuffman", "BadStored", "BadSymbol", "InputBufferTooSmall", "OutputLimitExceeded", "PeekTooLarge", "ReadFailed", "TrailingData", "Truncated" };
    try support.expectErrorNames(deflate.DecompressError, &expected);
}

test "[unit] - [raw deflate slice decoder]: the slice error set leaves out the reader's errors" {
    const expected = [_][]const u8{ "BadBlock", "BadDistance", "BadHuffman", "BadStored", "BadSymbol", "OutputLimitExceeded", "TrailingData", "Truncated" };
    try support.expectErrorNames(deflate.SliceError, &expected);
    try std.testing.expect(@typeInfo(@typeInfo(@TypeOf(deflate.SliceDecoder.decode)).@"fn".return_type.?).error_union.error_set == deflate.SliceError);
}

test "[property] - [raw deflate slice decoder]: every stream, truncation, and bit flip decodes as the reader does" {
    try support.expectSliceDecoderPropertyScaled(deflate);
}

test "[edge] - [raw deflate slice decoder]: an empty slice that points into the other slice does not overlap it" {
    const allocator = std.testing.allocator;
    const slicer = try allocator.create(deflate.SliceDecoder);
    defer allocator.destroy(slicer);
    const encoder = try allocator.create(Compressor);
    defer allocator.destroy(encoder);
    inline for (.{ "", "A" }) |plain| {
        var buffer: [64]u8 = undefined;
        var sink = std.Io.Writer.fixed(&buffer);
        var source = std.Io.Reader.fixed(plain);
        _ = try support.compressAll(encoder, &source, &sink, .{});
        const stream = sink.buffered();
        if (plain.len == 0) {
            try std.testing.expectEqual(@as(usize, 0), try slicer.decode(stream, buffer[1..1]));
        } else {
            try std.testing.expectError(error.OutputLimitExceeded, slicer.decode(stream, buffer[1..1]));
        }
        try std.testing.expectError(error.Truncated, slicer.decode(buffer[1..1], &buffer));
        try std.testing.expectError(error.Truncated, slicer.decode(buffer[1..1], buffer[1..1]));
    }
}
