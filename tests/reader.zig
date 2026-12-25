//! Public contracts of the decompressors as `std.Io.Reader`s, under every way a caller reads.

const std = @import("std");
const zipir = @import("zipir");
const support = @import("support.zig");

const Format = zipir.Format;
const FORMATS = [_]Format{ .gzip, .zlib, .deflate, .zstd, .lz4, .snappy };

fn makePlain(allocator: std.mem.Allocator) ![]u8 {
    return makePlainSized(allocator, 700_001);
}

fn makePlainSized(allocator: std.mem.Allocator, len: usize) ![]u8 {
    const plain = try allocator.alloc(u8, len);
    var random = std.Random.DefaultPrng.init(17);
    for (plain, 0..) |*b, i| b.* = switch (i / (len / 7)) {
        0, 1, 2 => if (i % 61 == 60) '\n' else "ACGTNacgt"[(i * 7 + i / 13) % 9],
        3 => if (i % 60_001 == 60_000) '\n' else 'r',
        4 => random.random().int(u8),
        else => if (i % 97 == 96) '\n' else @as(u8, 'a' + @as(u8, @intCast(i % 26))),
    };
    plain[plain.len - 1] = '\n';
    return plain;
}

fn compress(allocator: std.mem.Allocator, comptime format: Format, plain: []const u8) ![]u8 {
    const encoder = try allocator.create(zipir.Compressor(format));
    defer allocator.destroy(encoder);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var input = std.Io.Reader.fixed(plain);
    _ = try support.compressAll(encoder, &input, &out.writer, .{});
    return out.toOwnedSlice();
}

const Pattern = union(enum) { borrow, copy: usize, lines, skip: usize, limited: usize };

fn readAll(reader: *std.Io.Reader, pattern: Pattern, expected: []const u8) !void {
    var got: usize = 0;
    switch (pattern) {
        .borrow => while (reader.peekGreedy(1)) |chunk| {
            try support.expectBytes(expected[got..][0..chunk.len], chunk);
            got += chunk.len;
            reader.toss(chunk.len);
        } else |err| try std.testing.expectEqual(error.EndOfStream, err),
        .copy => |size| {
            var buffer: [65536]u8 = undefined;
            while (true) {
                const n = try reader.readSliceShort(buffer[0..size]);
                try support.expectBytes(expected[got..][0..n], buffer[0..n]);
                got += n;
                if (n < size) break;
            }
        },
        .lines => while (reader.takeDelimiterInclusive('\n')) |line| {
            try support.expectBytes(expected[got..][0..line.len], line);
            got += line.len;
        } else |err| try std.testing.expectEqual(error.EndOfStream, err),
        .skip => |n| {
            try reader.discardAll(n);
            got = n;
            var buffer: [4096]u8 = undefined;
            while (true) {
                const k = try reader.readSliceShort(&buffer);
                try support.expectBytes(expected[got..][0..k], buffer[0..k]);
                got += k;
                if (k < buffer.len) break;
            }
        },
        .limited => |limit| {
            var buffer: [4096]u8 = undefined;
            while (true) {
                var w = std.Io.Writer.fixed(&buffer);
                const n = reader.stream(&w, .limited(limit)) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                try std.testing.expect(n <= limit);
                try support.expectBytes(expected[got..][0..n], w.buffered());
                got += n;
            }
        },
    }
    try std.testing.expectEqual(expected.len, got);
}

fn expectReadPatterns(allocator: std.mem.Allocator, comptime format: Format, plain: []const u8) !void {
    const stream = try compress(allocator, format, plain);
    defer allocator.free(stream);
    const decoder = try allocator.create(zipir.Decompressor(format));
    defer allocator.destroy(decoder);
    const patterns = [_]Pattern{ .borrow, .{ .copy = 7 }, .{ .copy = 4093 }, .{ .copy = 65536 }, .lines, .{ .skip = plain.len * 10 / 21 }, .{ .limited = 1 }, .{ .limited = 1000 } };
    for (patterns) |pattern| {
        for ([_][2]usize{ .{ 16, 1 }, .{ 17, 5 }, .{ 4096, 4096 }, .{ 65536, 65536 } }) |shape| {
            if (shape[1] < 4096 and pattern != .borrow and pattern != .lines) continue;
            var input: [65536]u8 = undefined;
            var source = support.Source.init(stream, input[0..shape[0]], shape[1]);
            decoder.init(&source.reader, .{});
            try readAll(&decoder.reader, pattern, plain);
            try std.testing.expect(decoder.err == null);
        }
    }
}

test "[integration] - [reader]: every read pattern returns the decoded stream in gzip, zlib, and raw DEFLATE" {
    const allocator = std.testing.allocator;
    const plain = try makePlainSized(allocator, support.pick(usize, 140_001, 700_001, 2_100_001));
    defer allocator.free(plain);
    inline for (.{ .gzip, .zlib, .deflate }) |format| try expectReadPatterns(allocator, format, plain);
}

test "[integration] - [reader]: every read pattern returns the decoded stream in zstd" {
    const allocator = std.testing.allocator;
    const plain = try makePlainSized(allocator, support.pick(usize, 140_001, 700_001, 2_100_001));
    defer allocator.free(plain);
    try expectReadPatterns(allocator, .zstd, plain);
}

test "[integration] - [reader]: every read pattern returns the decoded stream in LZ4 and Snappy" {
    const allocator = std.testing.allocator;
    const plain = try makePlainSized(allocator, support.pick(usize, 140_001, 700_001, 2_100_001));
    defer allocator.free(plain);
    inline for (.{ .lz4, .snappy }) |format| try expectReadPatterns(allocator, format, plain);
}

test "[integration] - [reader]: one-byte copies return a stream" {
    const allocator = std.testing.allocator;
    const whole = try makePlain(allocator);
    defer allocator.free(whole);
    const plain = whole[0..150_000];
    const stream = try compress(allocator, .gzip, plain);
    defer allocator.free(stream);
    const decoder = try allocator.create(zipir.Decompressor(.gzip));
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream);
    decoder.init(&input, .{});
    try readAll(&decoder.reader, .{ .copy = 1 }, plain);
}

test "[edge] - [reader]: a peek of 128 KiB always fits and a larger one that cannot fit fails cleanly" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    const stream = try compress(allocator, .gzip, plain);
    defer allocator.free(stream);
    const decoder = try allocator.create(zipir.Decompressor(.gzip));
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream);
    decoder.init(&input, .{});
    const r = &decoder.reader;
    try r.discardAll(200_003);
    try std.testing.expectEqualSlices(u8, plain[200_003..][0..131072], try r.peek(131072));
    var at: usize = 200_003 + r.bufferedLen() - 5;
    r.toss(r.bufferedLen() - 5);
    try std.testing.expectEqualSlices(u8, plain[at..][0..131077], try r.peek(131077));
    at += r.bufferedLen() - 5;
    r.toss(r.bufferedLen() - 5);
    try std.testing.expectEqualSlices(u8, plain[at..][0..5], r.buffered());
    try std.testing.expectError(error.ReadFailed, r.peek(163840));
    try std.testing.expectEqual(@as(?zipir.gzip.DecompressError, error.PeekTooLarge), decoder.err);
}

test "[edge] - [reader]: a zstd peek of 128 KiB fits at every ring position of a frame with a small window" {
    const allocator = std.testing.allocator;
    const plain = try makePlainSized(allocator, 600_000);
    defer allocator.free(plain);
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(allocator);
    try stream.appendSlice(allocator, "\x28\xb5\x2f\xfd\x00\x30");
    var random = std.Random.DefaultPrng.init(11);
    var at: usize = 0;
    while (at < plain.len) {
        const size = @min(random.random().intRangeAtMost(usize, 1, 65536), plain.len - at);
        var head: [3]u8 = undefined;
        std.mem.writeInt(u24, &head, @intCast(size << 3 | @intFromBool(at + size == plain.len)), .little);
        try stream.appendSlice(allocator, &head);
        try stream.appendSlice(allocator, plain[at..][0..size]);
        at += size;
    }
    const decoder = try allocator.create(zipir.Decompressor(.zstd));
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream.items);
    decoder.init(&input, .{});
    const r = &decoder.reader;
    var got: usize = 0;
    var step: usize = 0;
    while (got < plain.len) : (step += 1) {
        const n = @min(if (step % 3 == 0) 131072 else 1 + (step * 7919) % 4096, plain.len - got);
        try std.testing.expectEqualSlices(u8, plain[got..][0..n], try r.take(n));
        got += n;
    }
    try std.testing.expect(decoder.err == null);
}

test "[edge] - [reader]: a line longer than the buffer is StreamTooLong, and the reader goes on where it was" {
    const allocator = std.testing.allocator;
    const longest = 700_000;
    const text = try allocator.alloc(u8, longest + 70_000);
    defer allocator.free(text);
    var random = std.Random.DefaultPrng.init(31);
    for (text, 0..) |*byte, i| byte.* = if (i / 130_000 % 2 == 0) "abcdefghijk"[i % 11] else random.random().int(u8) | 128;
    for ([_]usize{ 0, 9, 60_000 }) |at| text[longest + at] = '\n';
    inline for (.{ zipir.gzip, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }) |codec| {
        const end: usize = if (codec == zipir.zstd) longest else 300_000;
        const plain = text[longest - end ..];
        const sixth = plain[5];
        plain[5] = '\n';
        defer plain[5] = sixth;
        const encoder = try allocator.create(codec.Compressor);
        defer allocator.destroy(encoder);
        const decoder = try allocator.create(codec.Decompressor);
        defer allocator.destroy(decoder);
        const copied = try allocator.alloc(u8, plain.len);
        defer allocator.free(copied);
        var turn: usize = 0;
        for ([_]usize{ 0, 3000, 100_000 }) |flush_every| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try encoder.init(&out.writer, .{ .preset = .fast });
            var written: usize = 0;
            while (written < plain.len) {
                const n = if (flush_every == 0) plain.len else @min(flush_every, plain.len - written);
                try encoder.writer.writeAll(plain[written..][0..n]);
                if (flush_every == 3000) try encoder.writer.flush();
                written += n;
                if (flush_every != 100_000 or written == plain.len) continue;
                _ = try encoder.finish();
                try encoder.init(&out.writer, .{ .preset = .fast });
            }
            _ = try encoder.finish();
            var buffer: [9000]u8 = undefined;
            var input: support.Source = .init(out.written(), buffer[0..if (flush_every == 3000) 40 else 9000], 4000);
            decoder.init(&input.reader, .{});
            const r = &decoder.reader;
            try support.expectBytes(plain[0..6], try r.takeDelimiterInclusive('\n'));
            var at: usize = 6;
            while (at <= end) {
                if (r.takeDelimiterInclusive('\n')) |line| {
                    try support.expectBytes(plain[at .. end + 1], line);
                    at = end + 1;
                } else |e| {
                    try std.testing.expectEqual(error.StreamTooLong, e);
                    try std.testing.expectError(error.StreamTooLong, r.peekDelimiterExclusive('\n'));
                    try std.testing.expect(decoder.err == null);
                    const held = r.buffered();
                    try std.testing.expect(held.len >= 65_536);
                    try support.expectBytes(plain[at..][0..held.len], held);
                    turn += 1;
                    const n = switch (turn % 3) {
                        0 => held.len / 2 + 1,
                        1 => @min(held.len + 5000, end - at),
                        else => held.len,
                    };
                    if (turn % 3 == 1) try r.readSliceAll(copied[0..n]) else @memcpy(copied[0..n], try r.take(n));
                    try support.expectBytes(plain[at..][0..n], copied[0..n]);
                    at += n;
                }
            }
            try support.expectBytes(plain[end + 1 .. end + 10], try r.takeDelimiterInclusive('\n'));
            try r.discardAll(60_001 - 10);
            try support.expectBytes(plain[end + 60_001 ..], (try r.takeDelimiter('\n')).?);
            try std.testing.expectEqual(@as(?[]u8, null), try r.takeDelimiter('\n'));

            input = .init(out.written(), &buffer, 4000);
            decoder.init(&input.reader, .{});
            _ = try r.peek(1);
            const all = @min(r.buffer.len, plain.len);
            const held = r.peek(all) catch |e| held: {
                try std.testing.expectEqual(error.ReadFailed, e);
                try std.testing.expectEqualStrings("PeekTooLarge", @errorName(decoder.err.?));
                try std.testing.expect(r.bufferedLen() >= 65_536 and r.bufferedLen() < all);
                break :held r.buffered();
            };
            try support.expectBytes(plain[0..held.len], held);
        }
    }
}

test "[edge] - [reader]: a zstd line longer than the whole buffer is read on, however much of it is taken at a time" {
    const allocator = std.testing.allocator;
    const decoder = try allocator.create(zipir.zstd.Decompressor);
    defer allocator.destroy(decoder);
    const block = 1 << 17;
    const letters = "abcdefghijkl";
    var stream: [6 + 4 * letters.len]u8 = undefined;
    stream[0..6].* = "\x28\xb5\x2f\xfd\x00\x38".*;
    for (letters, 0..) |letter, i| stream[6 + 4 * i ..][0..4].* = .{ if (i + 1 == letters.len) 0x03 else 0x02, 0x00, 0x10, letter };
    for ([_]usize{ 40_000, 100_000, 131_072, 200_000, 300_000, 1 << 30 }) |most| {
        var input: std.Io.Reader = .fixed(&stream);
        decoder.init(&input, .{});
        const r = &decoder.reader;
        var at: usize = 0;
        while (true) {
            const e = if (r.takeDelimiterInclusive('\n')) |_| error.Line else |e| e;
            if (e == error.EndOfStream) break;
            try std.testing.expectEqual(error.StreamTooLong, e);
            try std.testing.expect(r.bufferedLen() >= block);
            const taken = try r.take(@min(most, r.bufferedLen()));
            for ([_]usize{ 0, taken.len / 2, taken.len - 1 }) |k| try std.testing.expectEqual(letters[(at + k) / block], taken[k]);
            at += taken.len;
        }
        try std.testing.expectEqual(letters.len * block, at + r.bufferedLen());
        try std.testing.expect(decoder.err == null);
    }
}

test "[failure] - [reader]: bytes before a fault are delivered, then the fault, which stays" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    const one = try compress(allocator, .gzip, plain[0..300_000]);
    defer allocator.free(one);
    const two = try compress(allocator, .gzip, plain[300_000..]);
    defer allocator.free(two);
    const joined = try std.mem.concat(allocator, u8, &.{ one, two });
    defer allocator.free(joined);
    const decoder = try allocator.create(zipir.Decompressor(.gzip));
    defer allocator.destroy(decoder);
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    joined[joined.len - 8] ^= 1;
    var input = std.Io.Reader.fixed(joined);
    decoder.init(&input, .{});
    try std.testing.expectError(error.ReadFailed, decoder.reader.streamRemaining(&sink.writer));
    try std.testing.expectEqual(@as(?zipir.gzip.DecompressError, error.CrcMismatch), decoder.err);
    try std.testing.expectEqualSlices(u8, plain, sink.written());
    try std.testing.expectError(error.ReadFailed, decoder.reader.peekGreedy(1));
    sink.clearRetainingCapacity();
    input = std.Io.Reader.fixed(joined[0 .. one.len + two.len / 2]);
    decoder.init(&input, .{});
    try std.testing.expectError(error.ReadFailed, decoder.reader.streamRemaining(&sink.writer));
    try std.testing.expectEqual(@as(?zipir.gzip.DecompressError, error.Truncated), decoder.err);
    try std.testing.expect(sink.written().len >= 300_000);
    try std.testing.expectEqualSlices(u8, plain[0..sink.written().len], sink.written());
}

test "[failure] - [reader]: a failed reader keeps its first reason, however it is asked again, and gives no byte past the fault" {
    const allocator = std.testing.allocator;
    const plain = try makePlainSized(allocator, 300_000);
    defer allocator.free(plain);
    inline for (CODECS) |codec| {
        const encoder = try allocator.create(codec.Compressor);
        defer allocator.destroy(encoder);
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try encoder.init(&out.writer, .{});
        try encoder.writer.writeAll(plain);
        _ = try encoder.finish();
        const decoder = try allocator.create(codec.Decompressor);
        defer allocator.destroy(decoder);
        const r = &decoder.reader;
        for ([_]usize{ 0, 10, 60_000, 99_990, 100_000 }) |skip| {
            var input = std.Io.Reader.fixed(out.written());
            decoder.init(&input, .{ .max_output_bytes = 100_000 });
            var at: usize = 0;
            while (at < skip) {
                const n = @min(skip - at, (r.peekGreedy(1) catch break).len);
                r.toss(n);
                at += n;
            }
            var first: ?codec.DecompressError = null;
            for ([_]usize{ 65_536, 1, 65_536, 100_001, 131_072, 1, 300_000 }) |ask| {
                if (r.peek(ask)) |_| {} else |e| {
                    try std.testing.expectEqual(error.ReadFailed, e);
                    first = first orelse decoder.err.?;
                }
                try std.testing.expectEqual(first, decoder.err);
                try std.testing.expect(at + r.bufferedLen() <= 100_000);
                try support.expectBytes(plain[at..][0..r.bufferedLen()], r.buffered());
            }
            try std.testing.expectEqual(error.OutputLimitExceeded, first.?);
        }
        for ([_]usize{ 0, 1 }) |cut| {
            var input = std.Io.Reader.fixed(out.written()[0 .. out.written().len - cut]);
            decoder.init(&input, .{ .max_output_bytes = if (cut == 0) 100_000 else plain.len });
            var at: usize = 0;
            var piece: [5000]u8 = undefined;
            var data = [_][]u8{&piece};
            while (r.readVec(&data)) |n| : (at += n) {
                try support.expectBytes(plain[at..][0..n], piece[0..n]);
            } else |e| {
                try std.testing.expectEqual(error.ReadFailed, e);
                try std.testing.expectEqual(if (cut == 0) error.OutputLimitExceeded else error.Truncated, decoder.err.?);
            }
        }
    }
}

test "[failure] - [reader]: a source that fails at any byte gives ReadFailed after the bytes before it, in every format" {
    const allocator = std.testing.allocator;
    const plain = support.repeat("a source may fail at any byte\n", 4);
    inline for (.{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy }) |Codec| {
        const encoder = try allocator.create(Codec.Compressor);
        defer allocator.destroy(encoder);
        const decoder = try allocator.create(Codec.Decompressor);
        defer allocator.destroy(decoder);
        var stream: std.Io.Writer.Allocating = .init(allocator);
        defer stream.deinit();
        const members = if (Codec == zipir.zlib or Codec == zipir.deflate) 1 else 2;
        for (0..members) |_| {
            try encoder.init(&stream.writer, .{});
            try encoder.writer.writeAll(plain);
            _ = try encoder.finish();
        }
        for (0..stream.written().len) |at| {
            var buffer: [100]u8 = undefined;
            var source = support.Source.init(stream.written(), &buffer, 1 + at % 60);
            source.fail_at = at;
            decoder.init(&source.reader, .{});
            var got: [members * plain.len]u8 = undefined;
            var output = std.Io.Writer.fixed(&got);
            try std.testing.expectError(error.ReadFailed, decoder.reader.streamRemaining(&output));
            try std.testing.expectEqual(@as(anyerror, error.ReadFailed), decoder.err.?);
            try std.testing.expect(std.mem.startsWith(u8, support.repeat(plain, members), output.buffered()));
        }
    }
}

test "[integration] - [reader]: a workspace restarts after an end, an error, and an abandoned stream" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    inline for (FORMATS) |format| {
        const stream = try compress(allocator, format, plain);
        defer allocator.free(stream);
        const decoder = try allocator.create(zipir.Decompressor(format));
        defer allocator.destroy(decoder);
        var input = std.Io.Reader.fixed(stream[0..100]);
        decoder.init(&input, .{});
        try std.testing.expectError(error.ReadFailed, decoder.reader.discardRemaining());
        input = std.Io.Reader.fixed(stream);
        decoder.init(&input, .{});
        try decoder.reader.discardAll(250_000);
        for (0..2) |_| {
            input = std.Io.Reader.fixed(stream);
            decoder.init(&input, .{});
            try readAll(&decoder.reader, .borrow, plain);
        }
    }
}

test "[edge] - [reader]: the input stands after the stream when trailing data is left" {
    const allocator = std.testing.allocator;
    const plain = "trailing data is kept\n";
    inline for (.{ .gzip, .zlib, .deflate, .zstd, .lz4 }) |format| {
        const stream = try compress(allocator, format, plain);
        defer allocator.free(stream);
        const joined = try std.mem.concat(allocator, u8, &.{ stream, "XYZ" });
        defer allocator.free(joined);
        const decoder = try allocator.create(zipir.Decompressor(format));
        defer allocator.destroy(decoder);
        var input = std.Io.Reader.fixed(joined);
        decoder.init(&input, .{ .trailing_data = .leave });
        try readAll(&decoder.reader, .borrow, plain);
        try std.testing.expectEqualSlices(u8, "XYZ", input.buffered());
        input = std.Io.Reader.fixed(joined);
        decoder.init(&input, .{});
        var discard: std.Io.Writer.Discarding = .init(&.{});
        try std.testing.expectError(error.ReadFailed, decoder.reader.streamRemaining(&discard.writer));
        try std.testing.expect(decoder.err.? == error.TrailingData);
        const least: usize = switch (format) {
            .lz4 => 4,
            .zstd => 8,
            else => 16,
        };
        for ([_]usize{ least - 1, least }) |capacity| {
            var buffer: [16]u8 = undefined;
            var source = support.Source.init(joined, buffer[0..capacity], 3);
            decoder.init(&source.reader, .{ .trailing_data = .leave });
            if (capacity < least) {
                try std.testing.expectError(error.ReadFailed, decoder.reader.discardRemaining());
                try std.testing.expect(decoder.err.? == error.InputBufferTooSmall);
            } else {
                try readAll(&decoder.reader, .borrow, plain);
                try std.testing.expectEqualStrings("XYZ", try source.reader.take(3));
            }
        }
    }
}

test "[property] - [detect]: every format with a signature is named from its first bytes, and still read whole" {
    const allocator = std.testing.allocator;
    const plain = support.repeat("zipir names the format of these bytes\n", 40);
    inline for (FORMATS) |format| {
        const encoder = try allocator.create(zipir.Compressor(format));
        defer allocator.destroy(encoder);
        const decoder = try allocator.create(zipir.Decompressor(format));
        defer allocator.destroy(decoder);
        const named: ?Format = if (format == .deflate) null else format;
        for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
            var stream: [2 * plain.len]u8 = undefined;
            var sink: std.Io.Writer = .fixed(&stream);
            var input = std.Io.Reader.fixed(plain);
            _ = try support.compressAll(encoder, &input, &sink, .{ .preset = preset });
            for ([_][2]usize{ .{ 4, 1 }, .{ 5, 2 }, .{ 4096, 4096 } }) |shape| {
                var buffer: [4096]u8 = undefined;
                var source = support.Source.init(sink.buffered(), buffer[0..shape[0]], shape[1]);
                source.fail_at = 4;
                try std.testing.expectEqual(named, try zipir.detect(&source.reader));
                source.fail_at = std.math.maxInt(usize);
                decoder.init(&source.reader, .{});
                try readAll(&decoder.reader, .borrow, plain);
            }
        }
    }
}

test "[edge] - [detect]: skippable frames are looked behind, and too few or strange bytes have no format" {
    const zstd = "\x28\xb5\x2f\xfd";
    const lz4 = "\x04\x22\x4d\x18";
    const skipped = "\x50\x2a\x4d\x18\x03\x00\x00\x00abc\x5f\x2a\x4d\x18\x00\x00\x00\x00";
    const cases = [_]struct { []const u8, ?Format }{
        .{ "", null },
        .{ "\x1f", null },
        .{ "\x1f\x8b", .gzip },
        .{ "\x78\x9c", .zlib },
        .{ "\x78\x9d", null },
        .{ "\x88\x1c", null },
        .{ zstd, .zstd },
        .{ zstd[0..3], null },
        .{ lz4, .lz4 },
        .{ "\xff\x06\x00\x00", .snappy },
        .{ "\xff\x07\x00\x00", null },
        .{ skipped ++ zstd, .zstd },
        .{ skipped ++ lz4, .lz4 },
        .{ skipped ++ lz4[0..3], .zstd },
        .{ skipped ++ "text", .zstd },
        .{ skipped, .zstd },
        .{ skipped[0..5], .zstd },
        .{ "\x50\x2a\x4d\x18\xff\xff\xff\xff" ++ lz4, .zstd },
        .{ "\x4f\x2a\x4d\x18\x00\x00\x00\x00" ++ lz4, null },
    };
    for (cases) |case| {
        var input = std.Io.Reader.fixed(case[0]);
        try std.testing.expectEqual(case[1], try zipir.detect(&input));
        try std.testing.expectEqualStrings(case[0], input.buffered());
        var buffer: [64]u8 = undefined;
        var source = support.Source.init(case[0], &buffer, 1);
        try std.testing.expectEqual(case[1], try zipir.detect(&source.reader));
        for (0..4) |room| {
            source = .init(case[0], buffer[0..room], 1);
            const short = try zipir.detect(&source.reader);
            try std.testing.expect(short == null or (room >= 2 and short == case[1]));
        }
    }
    var buffer: [18]u8 = undefined;
    var source = support.Source.init(skipped ++ lz4, &buffer, 7);
    try std.testing.expectEqual(@as(?Format, .zstd), try zipir.detect(&source.reader));
    source = .init(lz4, &buffer, 1);
    source.fail_at = 3;
    try std.testing.expectError(error.ReadFailed, zipir.detect(&source.reader));
}

const CODECS = .{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.bgzf, zipir.zstd, zipir.lz4, zipir.snappy };

test "[property] - [reader]: at every cut of a stream, all that decodes is readable before the input is asked for more" {
    const allocator = std.testing.allocator;
    var plain: [3000]u8 = undefined;
    var random = std.Random.DefaultPrng.init(3131);
    for (&plain, 0..) |*b, i| b.* = switch (i / 600) {
        0, 3 => "ACGTNacgt\n"[(i * 7 + i / 13) % 10],
        1 => random.random().int(u8),
        else => 'r',
    };
    inline for (CODECS) |Codec| {
        const encoder = try allocator.create(Codec.Compressor);
        defer allocator.destroy(encoder);
        const decoder = try allocator.create(Codec.Decompressor);
        defer allocator.destroy(decoder);
        var stream: [4000]u8 = undefined;
        var sent = std.Io.Writer.fixed(&stream);
        try encoder.init(&sent, .{});
        for ([_]usize{ 0, 600, 1200, 2990 }, [_]usize{ 600, 1200, 2990, 3000 }) |from, to| {
            try encoder.writer.writeAll(plain[from..to]);
            try encoder.writer.flush();
        }
        _ = try encoder.finish();
        for (0..sent.end) |cut| {
            var held = std.Io.Reader.fixed(stream[0..cut]);
            decoder.init(&held, .{});
            var out: [plain.len]u8 = undefined;
            var sink = std.Io.Writer.fixed(&out);
            _ = decoder.reader.streamRemaining(&sink) catch {};
            var buffer: [40]u8 = undefined;
            var source = support.Source.init(&stream, &buffer, 1 + cut % 40);
            source.fail_at = cut;
            decoder.init(&source.reader, .{});
            var got: [plain.len]u8 = undefined;
            try decoder.reader.readSliceAll(got[0..sink.end]);
            try std.testing.expect(!source.failed);
            try std.testing.expectEqualSlices(u8, plain[0..sink.end], got[0..sink.end]);
        }
    }
}

test "[property] - [reader]: what each flush sent is readable before the next, and a single stream's end needs no more input" {
    const allocator = std.testing.allocator;
    const plain = try makePlainSized(allocator, 70_000);
    defer allocator.free(plain);
    var got: [40_000]u8 = undefined;
    inline for (CODECS) |Codec| {
        const encoder = try allocator.create(Codec.Compressor);
        defer allocator.destroy(encoder);
        const decoder = try allocator.create(Codec.Decompressor);
        defer allocator.destroy(decoder);
        for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
            var sent: std.Io.Writer.Allocating = .init(allocator);
            defer sent.deinit();
            var buffer: [64]u8 = undefined;
            var source = support.Source.init("", &buffer, 50);
            try encoder.init(&sent.writer, .{ .preset = preset });
            decoder.init(&source.reader, .{ .trailing_data = .leave });
            var at: usize = 0;
            for ([_]usize{ 1, 2, 3, 5, 8, 13, 40, 300, 1, 4000, 7, 40_000, 1, 20_000 }) |len| {
                try encoder.writer.writeAll(plain[at..][0..len]);
                try encoder.writer.flush();
                source.bytes = sent.written();
                source.fail_at = source.bytes.len;
                try decoder.reader.readSliceAll(got[0..len]);
                try std.testing.expect(!source.failed);
                try std.testing.expectEqualSlices(u8, plain[at..][0..len], got[0..len]);
                at += len;
            }
            try encoder.writer.writeAll("end");
            _ = try encoder.finish();
            source.bytes = sent.written();
            source.fail_at = if (Codec == zipir.zlib or Codec == zipir.deflate) source.bytes.len else std.math.maxInt(usize);
            try std.testing.expectEqualStrings("end", try decoder.reader.take(3));
            try std.testing.expectError(error.EndOfStream, decoder.reader.takeByte());
        }
    }
}

test "[failure] - [reader]: max_header_bytes bounds the optional gzip header" {
    var member: [10 + 100 + 13]u8 = undefined;
    @memcpy(member[0..10], &[_]u8{ 0x1f, 0x8b, 8, 8, 0, 0, 0, 0, 0, 0xff });
    @memset(member[10..109], 'n');
    member[109] = 0;
    @memcpy(member[110..], &[_]u8{ 0x01, 0x00, 0x00, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 0 });
    const decoder = try std.testing.allocator.create(zipir.Decompressor(.gzip));
    defer std.testing.allocator.destroy(decoder);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var input = std.Io.Reader.fixed(&member);
    try std.testing.expectEqual(@as(u64, 0), try support.decompressAll(decoder, &input, &discard.writer, .{ .max_header_bytes = 100 }));
    input = std.Io.Reader.fixed(&member);
    try std.testing.expectError(error.HeaderTooLong, support.decompressAll(decoder, &input, &discard.writer, .{ .max_header_bytes = 99 }));
}

fn compressBgzf(allocator: std.mem.Allocator, plain: []const u8) ![]u8 {
    const writer = try allocator.create(zipir.bgzf.Compressor);
    defer allocator.destroy(writer);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var input = std.Io.Reader.fixed(plain);
    try writer.init(&out.writer, .{ .split = .lines, .preset = .fast });
    _ = try input.streamRemaining(&writer.writer);
    _ = try writer.finish();
    return out.toOwnedSlice();
}

test "[integration] - [reader]: BGZF reads in every pattern, and peeks of 64 KiB always fit" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    const stream = try compressBgzf(allocator, plain);
    defer allocator.free(stream);
    const decoder = try allocator.create(zipir.bgzf.Decompressor);
    defer allocator.destroy(decoder);
    const patterns = [_]Pattern{ .borrow, .{ .copy = 7 }, .{ .copy = 65536 }, .lines, .{ .skip = 333_333 }, .{ .limited = 1000 } };
    for (patterns) |pattern| {
        var input: [4096]u8 = undefined;
        var source = support.Source.init(stream, &input, 4096);
        decoder.init(&source.reader, .{ .require_eof_marker = true });
        try readAll(&decoder.reader, pattern, plain);
        try std.testing.expect(decoder.framing.eof_marker);
    }
    var input = std.Io.Reader.fixed(stream);
    decoder.init(&input, .{});
    const r = &decoder.reader;
    var at: usize = 0;
    while (at + 65536 <= plain.len) {
        try std.testing.expectEqualSlices(u8, plain[at..][0..65536], try r.peek(65536));
        const step = 65536 - 3 * (at % 1000);
        r.toss(step);
        at += step;
    }
}

const Outcome = struct {
    bytes: []u8,
    err: ?anyerror,

    fn deinit(self: Outcome, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};

fn decodeThrough(comptime D: type, allocator: std.mem.Allocator, decoder: *D, stream: []const u8, buffer: []u8, chunk: usize) !Outcome {
    var source = support.Source.init(stream, buffer, chunk);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    decoder.init(&source.reader, .{});
    const err: ?anyerror = if (decoder.reader.streamRemaining(&out.writer)) |_| null else |e| switch (e) {
        error.ReadFailed => decoder.err.?,
        error.WriteFailed => return e,
    };
    return .{ .bytes = try out.toOwnedSlice(), .err = err };
}

fn expectSmallBuffersDecodeAlike(comptime D: type, allocator: std.mem.Allocator, stream: []const u8) !?anyerror {
    const decoder = try allocator.create(D);
    defer allocator.destroy(decoder);
    var large: [65536]u8 = undefined;
    const reference = try decodeThrough(D, allocator, decoder, stream, &large, 4096);
    defer reference.deinit(allocator);
    var small: [28]u8 = undefined;
    for ([_]usize{ 0, 1, 2, 4, 6, 7, 8, 9, 15, 16, 27, 28 }) |capacity| {
        for ([_]usize{ 1, 7 }) |chunk| {
            const got = try decodeThrough(D, allocator, decoder, stream, small[0..capacity], chunk);
            defer got.deinit(allocator);
            try support.expectBytes(reference.bytes, got.bytes);
            try std.testing.expectEqual(reference.err, got.err);
        }
    }
    return reference.err;
}

fn expectSmallBuffersOnDamage(allocator: std.mem.Allocator, comptime format: ?Format, part: []const u8) !void {
    const D = if (format) |f| zipir.Decompressor(f) else zipir.bgzf.Decompressor;
    const stream = if (format) |f| try compress(allocator, f, part) else try compressBgzf(allocator, part);
    defer allocator.free(stream);
    try std.testing.expectEqual(@as(?anyerror, null), try expectSmallBuffersDecodeAlike(D, allocator, stream));
    stream[stream.len / 2] ^= 0x10;
    try std.testing.expect(try expectSmallBuffersDecodeAlike(D, allocator, stream) != null);
    stream[stream.len / 2] ^= 0x10;
    stream[stream.len - (if (format == null) 30 else 2)] ^= 0x01;
    try std.testing.expect(try expectSmallBuffersDecodeAlike(D, allocator, stream) != null);
}

test "[property] - [reader]: input readers of every small buffer size decode as a large one does" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    const part = plain[260_000..][0..support.pick(usize, 23_000, 40_000, 40_000)];
    inline for ([_]?Format{ .gzip, .zlib, .deflate, null }) |format| {
        try expectSmallBuffersOnDamage(allocator, format, part);
    }
}

test "[property] - [reader]: zstd readers of every small buffer size decode as a large one does" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    try expectSmallBuffersOnDamage(allocator, .zstd, plain[260_000..300_000]);
}

test "[edge] - [reader]: skippable frames are passed over with an input buffer of any size, in zstd and LZ4" {
    const allocator = std.testing.allocator;
    inline for (.{ .zstd, .lz4 }, .{ 8, 4 }) |format, least| {
        const D = zipir.Decompressor(format);
        const frame = try compress(allocator, format, "what stands behind");
        defer allocator.free(frame);
        const stream = try std.mem.concat(allocator, u8, &.{ "\x50\x2a\x4d\x18\x05\x00\x00\x00hello", "\x5f\x2a\x4d\x18\x00\x00\x00\x00", frame });
        defer allocator.free(stream);
        try std.testing.expectEqual(@as(?anyerror, null), try expectSmallBuffersDecodeAlike(D, allocator, stream));
        const decoder = try allocator.create(D);
        defer allocator.destroy(decoder);
        var buffer: [least]u8 = undefined;
        for (0..least + 1) |capacity| {
            var input: support.Source = .init(stream, buffer[0..capacity], 5);
            decoder.init(&input.reader, .{ .trailing_data = .leave });
            if (capacity == least) {
                try std.testing.expectEqualStrings("what stands behind", try decoder.reader.take(18));
            } else {
                try std.testing.expectError(error.ReadFailed, decoder.reader.take(1));
                try std.testing.expectEqual(error.InputBufferTooSmall, decoder.err.?);
            }
        }
    }
}

test "[property] - [reader]: LZ4 and Snappy readers of every small buffer size decode as a large one does" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    inline for (.{ .lz4, .snappy }) |format| try expectSmallBuffersOnDamage(allocator, format, plain[260_000..300_000]);
}

test "[failure] - [reader]: a damaged BGZF block's bytes are never readable" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator);
    defer allocator.free(plain);
    const stream = try compressBgzf(allocator, plain);
    defer allocator.free(stream);
    var fixed = std.Io.Reader.fixed(stream);
    var scanner = zipir.bgzf.scan(&fixed, .{});
    var third: zipir.bgzf.Block = undefined;
    var before: u64 = 0;
    for (0..3) |k| {
        third = (try scanner.next()).?;
        if (k < 2) before += third.data_size;
    }
    stream[@intCast(third.coffset + third.size - 8)] ^= 1;
    const decoder = try allocator.create(zipir.bgzf.Decompressor);
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream);
    decoder.init(&input, .{});
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.ReadFailed, decoder.reader.streamRemaining(&sink.writer));
    try std.testing.expect(decoder.err.? == error.CrcMismatch);
    try std.testing.expectEqualSlices(u8, plain[0..@intCast(before)], sink.written());
}

test "[property] - [reader]: input and output are called about once per buffer, however a stream is read" {
    const allocator = std.testing.allocator;
    const plain = try makePlainSized(allocator, 200_000);
    defer allocator.free(plain);
    var held: [4096]u8 = undefined;
    var copied: [100]u8 = undefined;
    inline for (CODECS) |codec| {
        const encoder = try allocator.create(codec.Compressor);
        defer allocator.destroy(encoder);
        var coded: std.Io.Writer.Allocating = .init(allocator);
        defer coded.deinit();
        try encoder.init(&coded.writer, .{ .preset = .fast });
        try encoder.writer.writeAll(plain);
        _ = try encoder.finish();
        const stream = coded.written();
        const decoder = try allocator.create(codec.Decompressor);
        defer allocator.destroy(decoder);
        for (std.enums.values(enum { stream, borrow, copy, discard })) |way| {
            var source: support.Source = .init(stream, &held, stream.len);
            var output: [16 << 10]u8 = undefined;
            var sink: support.Sink = .{ .output = &output };
            decoder.init(&source.reader, .{});
            const r = &decoder.reader;
            var got: usize = 0;
            var pieces: usize = 0;
            switch (way) {
                .stream => got = try r.streamRemaining(&sink.writer),
                .borrow => while (r.peekGreedy(1)) |bytes| : (pieces += 1) {
                    got += bytes.len;
                    r.toss(bytes.len);
                } else |e| try std.testing.expectEqual(error.EndOfStream, e),
                .copy => while (true) {
                    const n = try r.readSliceShort(&copied);
                    got += n;
                    if (n < copied.len) break;
                },
                .discard => got = try r.discardRemaining(),
            }
            try std.testing.expectEqual(plain.len, got);
            const most = 2 * stream.len / held.len + 8;
            try std.testing.expect(source.calls <= most and sink.calls <= most + 8 and pieces <= most + 8);
        }
    }
}

test "[edge] - [reader]: a tiny zstd block behind a full window does not move the window, whatever is unread" {
    const allocator = std.testing.allocator;
    const zstd = zipir.zstd;
    const decoder = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(decoder);
    const window = 1 << 23;
    const tiny = 20_000;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(allocator);
    try stream.appendSlice(allocator, "\x28\xb5\x2f\xfd\x00\x68");
    for (0..window >> 17) |_| try stream.appendSlice(allocator, &.{ 0x02, 0x00, 0x10, 'a' });
    for (0..tiny) |_| try stream.appendSlice(allocator, &.{ 0x0a, 0x00, 0x00, 'b' });
    try stream.appendSlice(allocator, &.{ 0x0b, 0x00, 0x00, 'c' });
    for ([_]usize{ 100, 65_536, 131_072 }) |look| {
        var input: std.Io.Reader = .fixed(stream.items);
        decoder.init(&input, .{});
        const r = &decoder.reader;
        try r.discardAll(window - look / 2);
        var moves: usize = 0;
        var left: usize = look / 2 + tiny + 1;
        while (left > 0) {
            const before = r.seek;
            const view = try r.peek(@min(look, left));
            moves += @intFromBool(r.seek != before);
            try std.testing.expectEqual(@as(u8, if (left == 1) 'c' else if (left <= tiny + 1) 'b' else 'a'), view[0]);
            r.toss(1);
            left -= 1;
        }
        try std.testing.expect(moves <= 4);
    }
}
