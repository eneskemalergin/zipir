//! Public zstd contracts: frames written by libzstd 1.5.7 (frozen fixtures, whose expected plaintext is frozen
//! separately) decode by slice and by reader; zipir's frames round-trip at every preset across ring wraps and flushes
//! and are read by std's zstd decoder; the slice decoder and the reader agree on every truncation and bit flip, at
//! every output room; each damaged structure fails with its documented error, before an output limit the same block
//! passes; and the error sets are exactly the documented ones.

const std = @import("std");
const support = @import("support.zig");
const zipir = @import("zipir");
const zstd = zipir.zstd;
const repeat = support.repeat;

const MIXED = @embedFile("data/synthetic/zstd-mixed.plain");
const MIXED_FRAMES = [_][]const u8{
    @embedFile("data/synthetic/zstd-mixed.1.zst"),
    @embedFile("data/synthetic/zstd-mixed.3.zst"),
    @embedFile("data/synthetic/zstd-mixed.19.zst"),
};
const CORPUS = [_][2][]const u8{
    .{ @embedFile("data/synthetic/zstd-corpus-a.zst"), @embedFile("data/synthetic/zstd-corpus-a.plain") },
    .{ @embedFile("data/synthetic/zstd-corpus-b.zst"), @embedFile("data/synthetic/zstd-corpus-b.plain") },
    .{ @embedFile("data/synthetic/zstd-corpus-c.zst"), @embedFile("data/synthetic/zstd-corpus-c.plain") },
    .{ @embedFile("data/synthetic/zstd-corpus-d.zst"), @embedFile("data/synthetic/zstd-corpus-d.plain") },
    .{ @embedFile("data/synthetic/zstd-corpus-e.zst"), @embedFile("data/synthetic/zstd-corpus-e.plain") },
};
const WRAP_FRAME = @embedFile("data/synthetic/zstd-wrap.3.zst");
const MAGIC = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd };
const SKIPPABLE = [_]u8{ 0x5a, 0x2a, 0x4d, 0x18, 3, 0, 0, 0, 'x', 'y', 'z' };
const FOUR_OF_SIX = "\x66\x00\x03\x80\x10\x01\x00\x01\x00\x01\x00\x05\x06\x07\x01\x00";

fn expectSlice(stream: []const u8, plain: []const u8) !void {
    const allocator = std.testing.allocator;
    const slicer = try allocator.create(zstd.SliceDecoder);
    defer allocator.destroy(slicer);
    slicer.* = .{};
    const out = try allocator.alloc(u8, plain.len + 64);
    defer allocator.free(out);
    try std.testing.expectEqual(plain.len, try slicer.decode(stream, out));
    try std.testing.expectEqualSlices(u8, plain, out[0..plain.len]);
}

fn expectReader(stream: []const u8, plain: []const u8, buffer: usize, chunk: usize) !void {
    const allocator = std.testing.allocator;
    const decoder = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(decoder);
    const input = try allocator.alloc(u8, buffer);
    defer allocator.free(input);
    var source = support.Source.init(stream, input, chunk);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectEqual(@as(u64, plain.len), try support.decompressAll(decoder, &source.reader, &out.writer, .{}));
    try std.testing.expectEqualSlices(u8, plain, out.written());
}

fn sliceError(stream: []const u8, room: usize) anyerror {
    const allocator = std.testing.allocator;
    const slicer = allocator.create(zstd.SliceDecoder) catch |err| return err;
    defer allocator.destroy(slicer);
    slicer.* = .{};
    const out = allocator.alloc(u8, room) catch |err| return err;
    defer allocator.free(out);
    if (slicer.decode(stream, out)) |_| return error.TestUnexpectedResult else |err| return err;
}

fn readerError(stream: []const u8, options: zstd.DecompressOptions) anyerror {
    const allocator = std.testing.allocator;
    const decoder = allocator.create(zstd.Decompressor) catch |err| return err;
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    if (support.decompressAll(decoder, &input, &discard.writer, options)) |_| return error.TestUnexpectedResult else |err| return err;
}

fn frame(comptime body: []const u8) []const u8 {
    return &MAGIC ++ body;
}

test "[integration] - [zstd]: libzstd frames decode to their plaintext by slice and by reader" {
    for (MIXED_FRAMES) |stream| {
        try expectSlice(stream, MIXED);
        try expectReader(stream, MIXED, 65536, 65536);
        try expectReader(stream, MIXED, 17, 5);
    }
    for (CORPUS) |case| {
        try expectSlice(case[0], case[1]);
        try expectReader(case[0], case[1], 17, 3);
    }
}

fn wrapPlain(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (0..16) |k| {
        const r = (k * 7919) % MIXED.len;
        var marker: [8]u8 = undefined;
        try out.appendSlice(allocator, try std.fmt.bufPrint(&marker, "copy {d:0>2}\n", .{k}));
        try out.appendSlice(allocator, MIXED[r..]);
        try out.appendSlice(allocator, MIXED[0..r]);
    }
    return out.toOwnedSlice(allocator);
}

test "[edge] - [zstd reader]: blocks ending anywhere in a 2 MiB ring, with matches into the older segment, decode exactly" {
    const allocator = std.testing.allocator;
    const plain = try wrapPlain(allocator);
    defer allocator.free(plain);
    try std.testing.expectEqual(@as(usize, 2_560_128), plain.len);
    try expectSlice(WRAP_FRAME, plain);
    try expectReader(WRAP_FRAME, plain, 65536, 65536);
    try expectReader(WRAP_FRAME, plain, 17, 5);
}

test "[edge] - [zstd]: concatenated frames with skippable frames between decode as one stream" {
    const allocator = std.testing.allocator;
    const joined = try std.mem.concat(allocator, u8, &.{ &SKIPPABLE, MIXED_FRAMES[0], &SKIPPABLE, CORPUS[1][0], MIXED_FRAMES[2], &SKIPPABLE });
    defer allocator.free(joined);
    const plain = try std.mem.concat(allocator, u8, &.{ MIXED, CORPUS[1][1], MIXED });
    defer allocator.free(plain);
    try expectSlice(joined, plain);
    try expectReader(joined, plain, 4096, 777);
    try expectSlice(&SKIPPABLE, "");
}

fn makePlain(allocator: std.mem.Allocator, len: usize) ![]u8 {
    const plain = try allocator.alloc(u8, len);
    var rng = std.Random.DefaultPrng.init(8878);
    const r = rng.random();
    var i: usize = 0;
    while (i < len) {
        const n = @min(len - i, 1 + r.uintLessThan(usize, 3000));
        switch (r.uintLessThan(u8, 5)) {
            0 => for (plain[i..][0..n], 0..) |*b, k| {
                b.* = "the quick brown fox jumps over a lazy dog\n"[(k + i / 7) % 42];
            },
            1 => @memset(plain[i..][0..n], r.int(u8)),
            2 => r.bytes(plain[i..][0..n]),
            else => {
                const back = 1 + r.uintLessThan(usize, @min(i + 1, 3_000_000));
                for (plain[i..][0..n], 0..) |*b, k| b.* = if (back <= i + k) plain[i + k - back] else 'z';
            },
        }
        i += n;
    }
    return plain;
}

const Pair = struct {
    encoder: *zstd.Compressor,
    decoder: *zstd.Decompressor,
    slicer: *zstd.SliceDecoder,

    fn init() !Pair {
        const allocator = std.testing.allocator;
        const slicer = try allocator.create(zstd.SliceDecoder);
        slicer.* = .{};
        return .{ .encoder = try allocator.create(zstd.Compressor), .decoder = try allocator.create(zstd.Decompressor), .slicer = slicer };
    }

    fn deinit(self: Pair) void {
        std.testing.allocator.destroy(self.encoder);
        std.testing.allocator.destroy(self.decoder);
        std.testing.allocator.destroy(self.slicer);
    }

    fn roundTrip(self: Pair, plain: []const u8, preset: zipir.Preset, flush_every: ?usize) !void {
        const allocator = std.testing.allocator;
        var compressed: std.Io.Writer.Allocating = .init(allocator);
        defer compressed.deinit();
        try self.encoder.init(&compressed.writer, .{ .preset = preset });
        var at: usize = 0;
        while (at < plain.len) {
            const n = @min(plain.len - at, flush_every orelse plain.len);
            try self.encoder.writer.writeAll(plain[at..][0..n]);
            if (flush_every != null) try self.encoder.writer.flush();
            at += n;
        }
        try std.testing.expectEqual(@as(u64, plain.len), try self.encoder.finish());
        const out = try allocator.alloc(u8, plain.len + 64);
        defer allocator.free(out);
        @memset(out[plain.len..], 0xa5);
        try std.testing.expectEqual(plain.len, try self.slicer.decode(compressed.written(), out[0..plain.len]));
        try std.testing.expectEqualSlices(u8, plain, out[0..plain.len]);
        try std.testing.expect(std.mem.allEqual(u8, out[plain.len..], 0xa5));
        var input = std.Io.Reader.fixed(compressed.written());
        var sink = std.Io.Writer.fixed(out);
        try std.testing.expectEqual(@as(u64, plain.len), try support.decompressAll(self.decoder, &input, &sink, .{}));
        try std.testing.expectEqualSlices(u8, plain, sink.buffered());
    }
};

test "[property] - [zstd round trip]: every preset round-trips across ring wraps and flushes" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, support.pick(usize, 800_000, 5_000_000, 20_000_000));
    defer allocator.free(plain);
    const pair = try Pair.init();
    defer pair.deinit();
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        const part = plain[0..if (preset == .fast) plain.len else support.pick(usize, 400_000, plain.len, plain.len)];
        try pair.roundTrip(part, preset, null);
        try pair.roundTrip(part, preset, 100_003);
    }
}

test "[property] - [zstd round trip]: a reused compressor writes the same frame as a fresh one at every preset" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 260_000);
    defer allocator.free(plain);
    const reused = try allocator.create(zstd.Compressor);
    defer allocator.destroy(reused);
    const fresh = try allocator.create(zstd.Compressor);
    defer allocator.destroy(fresh);
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        var first: std.Io.Writer.Allocating = .init(allocator);
        defer first.deinit();
        var source = std.Io.Reader.fixed(plain[0..140_000]);
        _ = try support.compressAll(reused, &source, &first.writer, .{ .preset = preset });
        var again: std.Io.Writer.Allocating = .init(allocator);
        defer again.deinit();
        source = std.Io.Reader.fixed(plain[120_000..]);
        _ = try support.compressAll(reused, &source, &again.writer, .{ .preset = preset });
        var alone: std.Io.Writer.Allocating = .init(allocator);
        defer alone.deinit();
        source = std.Io.Reader.fixed(plain[120_000..]);
        _ = try support.compressAll(fresh, &source, &alone.writer, .{ .preset = preset });
        try std.testing.expectEqualSlices(u8, alone.written(), again.written());
    }
}

test "[property] - [zstd round trip]: lines flushed one by one give the same frame whatever the compressor's memory held" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    var lines: std.Io.Writer.Allocating = .init(allocator);
    defer lines.deinit();
    var ends: [400]usize = undefined;
    for (&ends, 0..) |*end, k| {
        try lines.writer.print("{d} {s}\n", .{ k, "ab cd ef gh ij kl"[0 .. k * 7 % 17] });
        end.* = lines.written().len;
    }
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        var frames: [2]std.Io.Writer.Allocating = .{ .init(allocator), .init(allocator) };
        defer for (&frames) |*stream| stream.deinit();
        for (&frames, [_]u8{ 0, 0xFF }) |*stream, held| {
            @memset(std.mem.asBytes(encoder), held);
            try encoder.init(&stream.writer, .{ .preset = preset });
            var from: usize = 0;
            for (ends) |end| {
                try encoder.writer.writeAll(lines.written()[from..end]);
                try encoder.writer.flush();
                from = end;
            }
            _ = try encoder.finish();
        }
        try std.testing.expectEqualSlices(u8, frames[0].written(), frames[1].written());
        try expectSlice(frames[0].written(), lines.written());
    }
}

test "[edge] - [zstd round trip]: frames that end in one block round-trip at every preset and table size" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 131_072);
    defer allocator.free(plain);
    const pair = try Pair.init();
    defer pair.deinit();
    for ([_]usize{ 1, 96, 300, 1_000, 4_096, 16_384, 16_385, 65_536, 131_072 }) |len| {
        for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| try pair.roundTrip(plain[0..len], preset, null);
    }
}

const Header = struct { len: usize, single: bool, size: ?u64 };

fn readHeader(stream: []const u8) Header {
    const fhd = stream[4];
    const single = fhd & 0x20 != 0;
    const code = fhd >> 6;
    const field: usize = if (code == 0) @intFromBool(single) else @as(usize, 1) << @intCast(code);
    const at = 5 + @as(usize, @intFromBool(!single)) + ([4]usize{ 0, 1, 2, 4 })[fhd & 3];
    const size: ?u64 = switch (field) {
        0 => null,
        1 => stream[at],
        2 => @as(u64, std.mem.readInt(u16, stream[at..][0..2], .little)) + 256,
        4 => std.mem.readInt(u32, stream[at..][0..4], .little),
        else => std.mem.readInt(u64, stream[at..][0..8], .little),
    };
    return .{ .len = at + field, .single = single, .size = size };
}

fn encodePledged(allocator: std.mem.Allocator, encoder: *zstd.Compressor, preset: zipir.Preset, plain: []const u8, pledged: u64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try encoder.init(&out.writer, .{ .preset = preset });
    encoder.pledge(pledged);
    try encoder.writer.writeAll(plain);
    try std.testing.expectEqual(@as(u64, plain.len), try encoder.finish());
    return allocator.dupe(u8, out.written());
}

test "[property] - [zstd round trip]: a pledged size is in the frame header at every preset, and the blocks match an unpledged frame's" {
    const allocator = std.testing.allocator;
    const plain = try allocator.alloc(u8, 3_000_000);
    defer allocator.free(plain);
    const mixed = try makePlain(allocator, support.pick(usize, 20_000, plain.len, plain.len));
    defer allocator.free(mixed);
    @memcpy(plain[0..mixed.len], mixed);
    @memset(plain[mixed.len..], 'z');
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        const window: usize = if (preset == .fast) 512 * 1024 else 2 * 1024 * 1024;
        const sizes = [_]usize{ 200, 300_000, window, window + 1, 524_288, 524_289, 2_097_152, 2_097_153, 3_000_000 };
        for (sizes[0..support.pick(usize, 4, sizes.len, sizes.len)]) |len| {
            const pledged = try encodePledged(allocator, encoder, preset, plain[0..len], len);
            defer allocator.free(pledged);
            const loose = try encodeOne(allocator, encoder, preset, plain[0..len]);
            defer allocator.free(loose);
            const head = readHeader(pledged);
            try std.testing.expectEqual(@as(?u64, len), head.size);
            try std.testing.expectEqual(len <= window, head.single);
            try std.testing.expectEqualSlices(u8, loose[readHeader(loose).len..], pledged[head.len..]);
            const twice = support.pick(bool, false, true, true);
            if (head.single or twice) try expectSlice(pledged, plain[0..len]);
            if (!head.single or twice) try expectReader(pledged, plain[0..len], 65_536, 40_000);
        }
    }
}

test "[failure] - [zstd round trip]: writing past a pledged size or finishing short of it is WriteFailed, and a pledge of 0 writes an empty frame" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 300_000);
    defer allocator.free(plain);
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    for ([_][2]usize{ .{ 1_000, 1_001 }, .{ 1_000, 999 }, .{ 200_000, 300_000 }, .{ 300_000, 200_000 } }) |case| {
        sink.clearRetainingCapacity();
        try encoder.init(&sink.writer, .{ .preset = .even });
        encoder.pledge(case[0]);
        const result: anyerror!u64 = if (encoder.writer.writeAll(plain[0..case[1]])) encoder.finish() else |err| err;
        try std.testing.expectError(error.WriteFailed, result);
    }
    const empty = try encodePledged(allocator, encoder, .dense, "", 0);
    defer allocator.free(empty);
    const head = readHeader(empty);
    try std.testing.expect(head.single);
    try std.testing.expectEqual(@as(?u64, 0), head.size);
    try expectSlice(empty, "");
}

test "[failure] - [zstd round trip]: a contiguous request over 32 KiB fits only where the block has room, else it is WriteFailed and changes nothing" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 300_000);
    defer allocator.free(plain);
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try encoder.init(&out.writer, .{ .preset = .even });
    const roomy = try encoder.writer.writableSlice(40_000);
    @memcpy(roomy, plain[0..40_000]);
    try encoder.writer.writeAll(plain[40_000..100_000]);
    for ([_]usize{ 40_000, 131_072, 200_000 }) |len| try std.testing.expectError(error.WriteFailed, encoder.writer.writableSlice(len));
    try encoder.writer.writeAll(plain[100_000..]);
    _ = try encoder.finish();
    try expectSlice(out.written(), plain);
    out.clearRetainingCapacity();
    try encoder.init(&out.writer, .{ .preset = .even });
    try encoder.writer.writeAll(plain[0..131_072]);
    @memcpy(try encoder.writer.writableSlice(40_000), plain[131_072..][0..40_000]);
    try encoder.writer.writeAll(plain[171_072..]);
    _ = try encoder.finish();
    try expectSlice(out.written(), plain);
}

fn encodeOne(allocator: std.mem.Allocator, encoder: *zstd.Compressor, preset: zipir.Preset, plain: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var source = std.Io.Reader.fixed(plain);
    _ = try support.compressAll(encoder, &source, &out.writer, .{ .preset = preset });
    return allocator.dupe(u8, out.written());
}

test "[property] - [zstd round trip]: small arrays of widened 32-bit floats round-trip, and at fast 128 values are no larger than 129" {
    const allocator = std.testing.allocator;
    var values: [129 * 8]u8 = undefined;
    for (0..129) |k| {
        const v: f32 = 200.0 + 1.37 * @as(f32, @floatFromInt(k)) + 0.011 * @as(f32, @floatFromInt(k * k % 7));
        std.mem.writeInt(u64, values[8 * k ..][0..8], @bitCast(@as(f64, v)), .little);
    }
    const pair = try Pair.init();
    defer pair.deinit();
    for ([_]usize{ 7, 8, 9, 37, 113, 128, 129 }) |count| {
        for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| try pair.roundTrip(values[0 .. 8 * count], preset, null);
    }
    const at_limit = try encodeOne(allocator, pair.encoder, .fast, values[0 .. 8 * 128]);
    defer allocator.free(at_limit);
    const above = try encodeOne(allocator, pair.encoder, .fast, values[0 .. 8 * 129]);
    defer allocator.free(above);
    try std.testing.expect(at_limit.len <= above.len);
}

test "[regression] - [zstd round trip]: a dense block of header lines cut anywhere, where the first letters cost less than no letter" {
    var plain: [2000]u8 = undefined;
    var w: std.Io.Writer = .fixed(&plain);
    for (0..30) |i| try w.print("##contig=<ID=chrUn_JTFH0100{d:0>4}v1_decoy,length={d},assembly=38>\n", .{ 600 + i, 1380 - i - i * 7 % 3 });
    const pair = try Pair.init();
    defer pair.deinit();
    for (20..52) |cut| try pair.roundTrip(w.buffered()[cut..], .dense, null);
}

test "[property] - [zstd round trip]: the standard library's decoder reads every preset's frames" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, support.pick(usize, 300_000, 5_000_000, 20_000_000));
    defer allocator.free(plain);
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const room = try allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer allocator.free(room);
    const out = try allocator.alloc(u8, plain.len);
    defer allocator.free(out);
    for ([_]usize{ 0, 1, 300, 4_096, 131_072, plain.len }) |len| {
        for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
            const stream = try encodeOne(allocator, encoder, preset, plain[0..len]);
            defer allocator.free(stream);
            var input = std.Io.Reader.fixed(stream);
            var sink = std.Io.Writer.fixed(out);
            var theirs: std.compress.zstd.Decompress = .init(&input, room, .{});
            try std.testing.expectEqual(len, try theirs.reader.streamRemaining(&sink));
            try std.testing.expectEqualSlices(u8, plain[0..len], sink.buffered());
        }
    }
}

test "[property] - [zstd round trip]: a dense frame in one block is never larger than an even frame, and reuse matches fresh" {
    const allocator = std.testing.allocator;
    const reused = try allocator.create(zstd.Compressor);
    defer allocator.destroy(reused);
    var rng = std.Random.DefaultPrng.init(3);
    const words = [_][]const u8{ "scan", "spectrum", "intensity", "mz", "retention", "charge", "<peak", "/>", "\n", "value=\"", "\"" };
    for ([_]usize{ 96, 1_000, 4_096, 16_384, 65_536, 131_072 }) |len| {
        const text = try allocator.alloc(u8, len);
        defer allocator.free(text);
        const floats = try allocator.alloc(u8, len);
        defer allocator.free(floats);
        const repeats = try allocator.alloc(u8, len);
        defer allocator.free(repeats);
        var at: usize = 0;
        while (at < len) {
            const w = words[rng.random().uintLessThan(usize, words.len)];
            const k = @min(w.len, len - at);
            @memcpy(text[at..][0..k], w[0..k]);
            at += k;
        }
        for (0..len / 4) |k| {
            const v: f32 = @as(f32, @floatFromInt(k % 97)) * 1.25 + 1000.0;
            std.mem.writeInt(u32, floats[4 * k ..][0..4], @bitCast(v), .little);
        }
        @memset(floats[4 * (len / 4) ..], 0);
        for (repeats, 0..) |*b, k| b.* = "ACGTTGCAAC"[k % 10];
        for ([_][]const u8{ text, floats, repeats }) |plain| {
            const even = try encodeOne(allocator, reused, .even, plain);
            defer allocator.free(even);
            const dense = try encodeOne(allocator, reused, .dense, plain);
            defer allocator.free(dense);
            try std.testing.expect(dense.len <= even.len);
            const fresh = try allocator.create(zstd.Compressor);
            defer allocator.destroy(fresh);
            const again = try encodeOne(allocator, fresh, .dense, plain);
            defer allocator.free(again);
            try std.testing.expectEqualSlices(u8, again, dense);
        }
    }
}

const Blocks = struct { count: usize = 0, raw: usize = 0 };

fn countBlocks(stream: []const u8) Blocks {
    const descriptor = stream[4];
    const single = descriptor & 0x20 != 0;
    const content: usize = switch (descriptor >> 6) {
        0 => @intFromBool(single),
        1 => 2,
        2 => 4,
        else => 8,
    };
    var at: usize = 5 + @as(usize, @intFromBool(!single)) + ([_]usize{ 0, 1, 2, 4 })[descriptor & 3] + content;
    var blocks: Blocks = .{};
    while (true) {
        const head = std.mem.readInt(u24, stream[at..][0..3], .little);
        const kind = (head >> 1) & 3;
        blocks.count += 1;
        blocks.raw += @intFromBool(kind == 0);
        at += 3 + if (kind == 1) 1 else @as(usize, head >> 3);
        if (head & 1 != 0) return blocks;
    }
}

fn fillWords(section: []u8, r: std.Random) void {
    const words = [_][]const u8{ "scan", "spectrum", "intensity", "mz", "retention", "charge", "<peak", "/>", "\n", "value=\"", "\"" };
    var k: usize = 0;
    while (k < section.len) {
        const w = words[r.uintLessThan(usize, words.len)];
        const n = @min(w.len, section.len - k);
        @memcpy(section[k..][0..n], w[0..n]);
        k += n;
    }
}

fn fillLines(section: []u8, width: usize, r: std.Random) void {
    for (section, 0..) |*b, k| {
        b.* = if (k < width or r.uintLessThan(usize, width) < 2) 'a' + r.uintLessThan(u8, 26) else section[k - width];
    }
}

fn encodeFlushed(allocator: std.mem.Allocator, encoder: *zstd.Compressor, preset: zipir.Preset, plain: []const u8, every: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try encoder.init(&out.writer, .{ .preset = preset });
    var at: usize = 0;
    while (at < plain.len) : (at += @min(plain.len - at, every)) {
        try encoder.writer.writeAll(plain[at..][0..@min(plain.len - at, every)]);
        try encoder.writer.flush();
    }
    try std.testing.expectEqual(@as(u64, plain.len), try encoder.finish());
    return allocator.dupe(u8, out.written());
}

fn copyBack(plain: []u8, at: usize, n: usize, distance: usize) void {
    for (plain[at..][0..n], at..) |*b, i| b.* = plain[i - distance];
}

const REPEATS = [3]usize{ 173, 172, 911 };
const LETTERS = [2]*const [16]u8{ "eeeettaaooinsh \n", "00001123456789.," };

fn fillRows(plain: []u8, from: usize, end: usize, letters: *const [16]u8, r: std.Random) void {
    var at = from;
    while (at < end) {
        const n = @min(end - at, 6 + r.uintLessThan(usize, 12));
        copyBack(plain, at, n, REPEATS[r.uintLessThan(usize, 3)]);
        at += n;
        const gap = @min(end - at, r.uintLessThan(usize, 33));
        for (plain[at..][0..gap]) |*b| b.* = letters[r.uintLessThan(usize, 16)];
        at += gap;
    }
}

fn fillStripes(plain: []u8, from: usize, end: usize, r: std.Random) void {
    const grain = 4096;
    var at = from;
    while (at < end) {
        const line = @min(end, from + ((at - from) / grain + 1 + r.uintLessThan(usize, 2)) * grain + 10);
        fillRows(plain, at, @max(at, line - 40), LETTERS[r.uintLessThan(usize, 2)], r);
        copyBack(plain, @max(at, line - 40), @min(40, line - at), REPEATS[2]);
        at = @min(end, line + r.intRangeAtMost(usize, grain - 30, grain + 1500));
        const short = 8 + r.uintLessThan(usize, 4);
        const last = end - at < grain;
        if (last) at = end - @min(80, end - line);
        r.bytes(plain[line..if (last) end else at]);
        if (at == line) return;
        copyBack(plain, at, short, at - line + 60 + r.uintLessThan(usize, 200));
        if (last) return;
        copyBack(plain, at + short, 12, REPEATS[1]);
        at += short + 12;
    }
}

test "[property] - [zstd round trip]: parts after a raw part decode to the offsets and tables the parse chose, in their block and the next" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const plain = try allocator.alloc(u8, 48 << 10);
    defer allocator.free(plain);
    const more = support.pick(u64, 0, 500, 20_000);
    var raw: usize = 0;
    for (0..3 + more) |k| {
        var rng = std.Random.DefaultPrng.init(if (k < 3) ([_]u64{ 61, 13_492, 26_919 })[k] else k);
        const r = rng.random();
        r.bytes(plain[0..1000]);
        fillRows(plain, 1000, 8 << 10, LETTERS[0], r);
        fillStripes(plain, 8 << 10, 40 << 10, r);
        fillRows(plain, 40 << 10, 48 << 10, LETTERS[0], r);
        for ([_]zipir.Preset{ .even, .dense }) |preset| {
            var stream: std.Io.Writer.Allocating = .init(allocator);
            defer stream.deinit();
            try encoder.init(&stream.writer, .{ .preset = preset });
            for ([_][]const u8{ plain[0 .. 8 << 10], plain[8 << 10 .. 40 << 10], plain[40 << 10 ..] }) |block| {
                try encoder.writer.writeAll(block);
                try encoder.writer.flush();
            }
            _ = try encoder.finish();
            raw += countBlocks(stream.written()).raw;
            try expectSlice(stream.written(), plain);
        }
    }
    try std.testing.expect(raw > 3);
}

test "[edge] - [zstd round trip]: literal runs at the lengths where their header or their place in the decoder changes round-trip at every preset" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const plain = try allocator.alloc(u8, 16_385 + 64);
    defer allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(4096);
    const r = rng.random();
    for ([_]usize{ 31, 32, 63, 64, 255, 256, 1023, 1024, 4095, 4096, 8160, 8161, 8192, 8193, 16_383, 16_384 }) |run| {
        for (0..3) |kind| {
            if (kind == 0) r.bytes(plain[0..run]) else for (plain[0..run]) |*b| {
                b.* = if (kind == 1) LETTERS[0][r.uintLessThan(usize, 16)] else @clz(r.int(u64));
            }
            copyBack(plain, run, 64, run);
            for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
                const stream = try encodeOne(allocator, encoder, preset, plain[0 .. run + 64]);
                defer allocator.free(stream);
                try expectSlice(stream, plain[0 .. run + 64]);
            }
        }
    }
}

test "[edge] - [zstd round trip]: a block of over 32,511 sequences round-trips at every preset" {
    const allocator = std.testing.allocator;
    const block = 131_072;
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const plain = try allocator.alloc(u8, 2 * block);
    defer allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(32_511);
    const r = rng.random();
    for (plain[0 .. block + 1000], 0..) |*b, i| b.* = (r.int(u8) & 0xFE) | @as(u8, @intCast(i & 1));
    copyBack(plain, block + 1000, 12, block + 1000);
    copyBack(plain, block + 1012, 12, block + 899);
    var at: usize = block + 1024;
    while (at < plain.len) : (at += 8) {
        copyBack(plain, at, 4, block + 1000);
        copyBack(plain, at + 4, 4, block + 899);
    }
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        const stream = try encodeOne(allocator, encoder, preset, plain);
        defer allocator.free(stream);
        try expectSlice(stream, plain);
    }
}

test "[edge] - [zstd round trip]: a literal run over 64 KiB in a part after a raw part round-trips" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const plain = try allocator.alloc(u8, 136_072);
    defer allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(73);
    const r = rng.random();
    r.bytes(plain[0..1000]);
    fillRows(plain, 1000, 16_354, LETTERS[0], r);
    copyBack(plain, 16_354, 40, REPEATS[2]);
    r.bytes(plain[16_394..24_700]);
    copyBack(plain, 24_700, 10, 8500);
    fillRows(plain, 24_710, 40_000, LETTERS[0], r);
    r.bytes(plain[40_000..105_600]);
    copyBack(plain, 105_600, 100, 70_000);
    fillRows(plain, 105_700, plain.len, LETTERS[0], r);
    var raw: usize = 0;
    for ([_]zipir.Preset{ .even, .dense }) |preset| {
        const stream = try encodeOne(allocator, encoder, preset, plain);
        defer allocator.free(stream);
        raw += countBlocks(stream).raw;
        try expectSlice(stream, plain);
    }
    try std.testing.expect(raw > 0);
}

test "[edge] - [zstd round trip]: runs and matches from over 1 MiB back, whose bits fill a read or pass it, round-trip among short ones" {
    const allocator = std.testing.allocator;
    const block = 131_072;
    const plain = try allocator.alloc(u8, 10 * block);
    defer allocator.free(plain);
    @memset(plain, 0);
    var rng = std.Random.DefaultPrng.init(56);
    const r = rng.random();
    r.bytes(plain[0..block]);
    fillRows(plain, 9 * block, plain.len, LETTERS[0], r);
    var at: usize = 9 * block + 500;
    for ([_][2]usize{
        .{ 40, 70 },       .{ 140, 140 },     .{ 600, 600 },     .{ 1_100, 1_100 }, .{ 2_100, 2_100 },  .{ 4_200, 2_100 },
        .{ 2_100, 4_200 }, .{ 4_200, 4_200 }, .{ 8_300, 2_100 }, .{ 2_100, 8_300 }, .{ 9_000, 33_000 }, .{ 1_100, 16_500 },
    }) |pair| {
        r.bytes(plain[at..][0..pair[0]]);
        @memcpy(plain[at + pair[0] ..][0..pair[1]], plain[at - 9 * block ..][0..pair[1]]);
        at += pair[0] + pair[1] + 100;
    }
    const pair = try Pair.init();
    defer pair.deinit();
    for ([_]zipir.Preset{ .even, .dense }) |preset| try pair.roundTrip(plain, preset, null);
}

test "[edge] - [zstd round trip]: items of every short length fill an exact output and touch nothing past it" {
    const pair = try Pair.init();
    defer pair.deinit();
    var plain: [1500]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(1500);
    const r = rng.random();
    for (0..4) |kind| {
        for (0..plain.len) |i| plain[i] = switch (kind) {
            0 => if (i % 8 < 3) r.int(u8) else @truncate(0x40 + i % 8 + i / 1000),
            1 => LETTERS[1][r.uintLessThan(usize, 16)],
            2 => if (i < 5 or r.uintLessThan(u8, 40) == 0) r.int(u8) else plain[i - 5],
            else => 'a',
        };
        if (kind == 3) fillRows(&plain, 911, plain.len, LETTERS[0], r);
        var len: usize = 1 + kind;
        while (len < plain.len) : (len += support.pick(usize, 41, 3, 1)) {
            for ([_]zipir.Preset{ .fast, .dense }) |preset| try pair.roundTrip(plain[plain.len - len ..], preset, null);
        }
    }
}

test "[property] - [zstd round trip]: blocks of text around noise are cut into parts, raw ones among them, and round-trip at even and dense" {
    const allocator = std.testing.allocator;
    const block = 131_072;
    const len = support.pick(usize, 2 * block, 48 * block, 160 * block);
    const plain = try allocator.alloc(u8, len);
    defer allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(21);
    const r = rng.random();
    var at: usize = 0;
    while (at < len) : (at += block) {
        const noise = 12_000 + r.uintLessThan(usize, 18_000);
        const head = plain[at..][0 .. block / 2 + 16];
        const tail = plain[at + head.len + noise .. at + block];
        if (r.boolean()) fillWords(head, r) else fillLines(head, 20, r);
        r.bytes(plain[at + head.len ..][0..noise]);
        switch (r.uintLessThan(u8, 3)) {
            0 => fillWords(tail, r),
            1 => fillLines(tail, 28, r),
            else => fillLines(tail, 33, r),
        }
    }
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const room = try allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer allocator.free(room);
    const out = try allocator.alloc(u8, len);
    defer allocator.free(out);
    var raw: usize = 0;
    for ([_]zipir.Preset{ .even, .dense }) |preset| {
        for ([_]usize{ len, 70_001 }) |every| {
            const stream = try encodeFlushed(allocator, encoder, preset, plain, every);
            defer allocator.free(stream);
            const blocks = countBlocks(stream);
            try std.testing.expect(2 * blocks.count > 3 * (len / block));
            raw += blocks.raw;
            try expectSlice(stream, plain);
            try expectReader(stream, plain, 4096, 70_000);
            var input = std.Io.Reader.fixed(stream);
            var sink = std.Io.Writer.fixed(out);
            var theirs: std.compress.zstd.Decompress = .init(&input, room, .{});
            try std.testing.expectEqual(len, try theirs.reader.streamRemaining(&sink));
            try std.testing.expectEqualSlices(u8, plain, sink.buffered());
        }
    }
    try std.testing.expect(raw > 0);
}

fn frameBound(preset: zipir.Preset, len: usize) usize {
    const blocks = len / 131_072 + 1;
    const parts: usize = if (preset == .fast) 1 else 16;
    return 9 + 4 + 3 * parts * blocks;
}

test "[edge] - [zstd round trip]: a frame is at most its input plus its fixed bytes at every preset, on noise and on mixed input" {
    const allocator = std.testing.allocator;
    const block = 131_072;
    const sizes = support.pick([]const usize, &.{ 0, 1, 4_097, block, block + 1, 524_289 }, &.{ 0, 1, 4_095, 4_096, 4_097, block - 1, block, block + 1, 2 * block, 262_145, 524_288, 524_289, 2_097_152, 2_097_153 }, &.{ 0, 1, 4_095, 4_096, 4_097, block - 1, block, block + 1, 2 * block, 262_145, 524_288, 524_289, 2_097_152, 2_097_153, 16_777_217 });
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    var rng = std.Random.DefaultPrng.init(131);
    const r = rng.random();
    for (sizes) |len| {
        const noise = try allocator.alloc(u8, len);
        defer allocator.free(noise);
        r.bytes(noise);
        const mixed = try allocator.alloc(u8, len);
        defer allocator.free(mixed);
        var at: usize = 0;
        while (at < len) {
            const n = @min(len - at, 1 + r.uintLessThan(usize, block));
            const part = mixed[at..][0..n];
            switch (r.uintLessThan(u8, 3)) {
                0 => r.bytes(part),
                1 => fillWords(part, r),
                else => if (at >= n) @memcpy(part, mixed[at - n ..][0..n]) else fillWords(part, r),
            }
            at += n;
        }
        for ([_][]const u8{ noise, mixed }) |plain| {
            for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
                const stream = try encodeOne(allocator, encoder, preset, plain);
                defer allocator.free(stream);
                try std.testing.expect(stream.len <= len + frameBound(if (plain.ptr == noise.ptr) .fast else preset, len));
                try expectSlice(stream, plain);
            }
        }
    }
}

fn fillReads(section: []u8, genome: []const u8, r: std.Random) void {
    var at: usize = 0;
    var read: usize = 0;
    while (at < section.len) : (read += 1) {
        var line: [240]u8 = undefined;
        var n = (std.fmt.bufPrint(&line, "@run7.{d} lane 3\n", .{read}) catch unreachable).len;
        const from = r.uintLessThan(usize, genome.len - 100);
        for (genome[from..][0..100]) |base| {
            line[n] = if (r.uintLessThan(u8, 100) == 0) "ACGT"[r.uintLessThan(usize, 4)] else base;
            n += 1;
        }
        @memcpy(line[n..][0..3], "\n+\n");
        n += 3;
        for (0..100) |_| {
            line[n] = "FFFFFF:,#"[r.uintLessThan(usize, 9)];
            n += 1;
        }
        line[n] = '\n';
        n += 1;
        const take = @min(n, section.len - at);
        @memcpy(section[at..][0..take], line[0..take]);
        at += take;
    }
}

test "[property] - [zstd round trip]: on numbered lines dense takes the 5-byte key and writes under half of even, both frames round-trip" {
    const allocator = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    for (1..60_001) |k| try text.writer.print("{d}\n", .{k});
    const plain = text.written();
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const even = try encodeOne(allocator, encoder, .even, plain);
    defer allocator.free(even);
    const dense = try encodeOne(allocator, encoder, .dense, plain);
    defer allocator.free(dense);
    try expectSlice(even, plain);
    try expectSlice(dense, plain);
    try std.testing.expect(2 * dense.len < even.len);
}

test "[property] - [zstd round trip]: short reads, records after them, and reads again round-trip at dense with the same frame from a reused compressor" {
    const allocator = std.testing.allocator;
    const reads = support.pick(usize, 36 << 12, 6 << 20, 14 << 20);
    const records = support.pick(usize, 0, 10 << 20, 26 << 20);
    const more = support.pick(usize, 0, 4 << 20, 6 << 20);
    const plain = try allocator.alloc(u8, reads + records + more);
    defer allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(4);
    const r = rng.random();
    var genome: [60_000]u8 = undefined;
    for (&genome) |*base| base.* = "ACGT"[r.uintLessThan(usize, 4)];
    fillReads(plain[0..reads], &genome, r);
    fillLines(plain[reads..][0..records], 33, r);
    fillReads(plain[reads + records ..], &genome, r);
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    for (support.pick([]const usize, &.{ 1 << 12, 1 << 14 }, &.{ 1 << 15, 40 << 20 }, &.{ 1 << 15, 40 << 20 })) |block| {
        @memset(std.mem.asBytes(encoder), 0);
        const first = try encodeFlushed(allocator, encoder, .dense, plain, block);
        defer allocator.free(first);
        try expectSlice(first, plain);
        try expectReader(first, plain, 4096, 70_000);
        const again = try encodeFlushed(allocator, encoder, .dense, plain, block);
        defer allocator.free(again);
        try std.testing.expectEqualSlices(u8, first, again);
        if (support.pick(bool, true, false, false)) continue;
        @memset(std.mem.asBytes(encoder), 0xFF);
        const other = try encodeFlushed(allocator, encoder, .dense, plain, block);
        defer allocator.free(other);
        try std.testing.expectEqualSlices(u8, first, other);
        const even = try encodeFlushed(allocator, encoder, .even, plain, block);
        defer allocator.free(even);
        try std.testing.expect(first.len < even.len);
    }
}

test "[property] - [zstd round trip]: a reused compressor gives the same bytes as a fresh one around a small frame" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 260_000);
    defer allocator.free(plain);
    const reused = try allocator.create(zstd.Compressor);
    defer allocator.destroy(reused);
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        for ([_][]const u8{ plain[40_000..40_096], plain[0..140_000], plain[1_000..17_000], plain[40_000..40_096] }) |piece| {
            var got: std.Io.Writer.Allocating = .init(allocator);
            defer got.deinit();
            var source = std.Io.Reader.fixed(piece);
            _ = try support.compressAll(reused, &source, &got.writer, .{ .preset = preset });
            const fresh = try allocator.create(zstd.Compressor);
            defer allocator.destroy(fresh);
            var want: std.Io.Writer.Allocating = .init(allocator);
            defer want.deinit();
            source = std.Io.Reader.fixed(piece);
            _ = try support.compressAll(fresh, &source, &want.writer, .{ .preset = preset });
            try std.testing.expectEqualSlices(u8, want.written(), got.written());
        }
    }
}

fn fillSmall(kind: usize, plain: []u8, r: std.Random) void {
    const period = 1 + r.uintLessThan(usize, 700);
    var value: f64 = 400;
    for (plain, 0..) |*byte, k| byte.* = switch (kind) {
        0 => "ACGT"[r.uintLessThan(usize, 4)],
        1 => blk: {
            if (k % 8 == 0) value += @as(f64, @floatFromInt(r.uintLessThan(u32, 4000))) / 1024;
            break :blk std.mem.asBytes(&value)[k % 8];
        },
        2 => if (k < period or r.uintLessThan(u16, 400) == 0) "0123456789abcdef, \n"[r.uintLessThan(usize, 19)] else plain[k - period],
        3 => if (r.uintLessThan(u8, 40) == 0 or k == 0) r.int(u8) else plain[k - 1],
        4 => "the quick brown fox jumps over a lazy dog\n"[(k * 7 / (1 + r.uintLessThan(usize, 2) * k % 5)) % 42],
        else => r.int(u8),
    };
}

test "[property] - [zstd round trip]: small dense frames are the same whatever the compressor's memory held, and up to 4 KiB at most 8 bytes larger than even's" {
    const allocator = std.testing.allocator;
    var rng = std.Random.DefaultPrng.init(132);
    const r = rng.random();
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const plain = try allocator.alloc(u8, 16_386);
    defer allocator.free(plain);
    const few = [_]usize{ 1, 2, 3, 4, 7, 11, 33, 65, 255, 256, 257, 767, 1_300 };
    const many = few ++ [_]usize{ 5, 9, 16, 31, 32, 64, 128, 511, 512, 513, 768, 1_023, 1_024, 1_025, 4_095, 4_096, 4_097, 16_383, 16_384, 16_385, 16_386 };
    for (0..6) |kind| for (support.pick([]const usize, &few, &many, &many)) |len| {
        fillSmall(kind, plain[0..len], r);
        @memset(std.mem.asBytes(encoder), 0xFF);
        const dense = try encodeOne(allocator, encoder, .dense, plain[0..len]);
        defer allocator.free(dense);
        try expectSlice(dense, plain[0..len]);
        @memset(std.mem.asBytes(encoder), 0);
        const again = try encodeOne(allocator, encoder, .dense, plain[0..len]);
        defer allocator.free(again);
        try std.testing.expectEqualSlices(u8, dense, again);
        if (len > 4_096) continue;
        const even = try encodeOne(allocator, encoder, .even, plain[0..len]);
        defer allocator.free(even);
        try std.testing.expect(dense.len <= even.len + 8);
    };
}

test "[property] - [zstd round trip]: at dense a small piece of random bases costs two bits a base, not short matches" {
    const allocator = std.testing.allocator;
    var rng = std.Random.DefaultPrng.init(4);
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    var bases: [4_096]u8 = undefined;
    fillSmall(0, &bases, rng.random());
    for (support.pick([]const usize, &.{ 256, 4_096 }, &.{ 256, 1_024, 4_096 }, &.{ 256, 1_024, 4_096 })) |len| {
        const dense = try encodeOne(allocator, encoder, .dense, bases[0..len]);
        defer allocator.free(dense);
        try expectSlice(dense, bases[0..len]);
        try std.testing.expect(dense.len <= len / 4 + len / 200 + 40);
    }
}

test "[property] - [zstd round trip]: times at even steps take under half their size at even and dense, whatever stands before them" {
    const allocator = std.testing.allocator;
    const plain = try allocator.alloc(u8, 20_000 + 300_000);
    defer allocator.free(plain);
    const pair = try Pair.init();
    defer pair.deinit();
    for ([_][2]usize{ .{ 0, 9000 }, .{ 3, 33_000 }, .{ 300, 131_072 }, .{ 0, 300_000 }, .{ 20_000, 60_000 } }) |case| {
        const before, const len = case;
        var prng = std.Random.DefaultPrng.init(before + len);
        prng.random().bytes(plain[0..before]);
        for (0..len / 8) |k| std.mem.writeInt(u64, plain[before + 8 * k ..][0..8], 1_765_584_000_000_000 + 10_000_000 * @as(u64, k), .little);
        const input = plain[0 .. before + len / 8 * 8];
        for ([_]zipir.Preset{ .even, .dense }) |preset| {
            try pair.roundTrip(input, preset, null);
            const coded = try encodeOne(allocator, pair.encoder, preset, input);
            defer allocator.free(coded);
            try std.testing.expect((coded.len - before) * 2 < len);
        }
    }
}

test "[edge] - [zstd round trip]: empty, one byte, and block-boundary inputs round-trip" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, 300_000);
    defer allocator.free(plain);
    const pair = try Pair.init();
    defer pair.deinit();
    for (support.pick([]const usize, &.{ 0, 1, 16, 131_072, 131_073 }, &.{ 0, 1, 15, 16, 131_071, 131_072, 131_073, 262_144, 262_146 }, &.{ 0, 1, 15, 16, 131_071, 131_072, 131_073, 262_144, 262_146 })) |len| {
        for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| try pair.roundTrip(plain[0..len], preset, null);
    }
    try pair.roundTrip(plain[0..300_000], .even, 131_072);
    try pair.roundTrip(plain[0..support.pick(usize, 5_000, 300_000, 300_000)], .fast, 1);
}

test "[edge] - [zstd round trip]: a frame past 4 GiB round-trips at every preset" {
    const allocator = std.testing.allocator;
    const lead = support.pick(u64, 1 << 20, (4 << 30) - (8 << 20), (4 << 30) - (8 << 20));
    const tail = try makePlain(allocator, support.pick(usize, 40_000, 12 << 20, 12 << 20));
    defer allocator.free(tail);
    const zeros: [1 << 17]u8 = @splat(0);
    const pair = try Pair.init();
    defer pair.deinit();
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        var compressed: std.Io.Writer.Allocating = .init(allocator);
        defer compressed.deinit();
        try pair.encoder.init(&compressed.writer, .{ .preset = preset });
        for (0..lead / zeros.len) |_| try pair.encoder.writer.writeAll(&zeros);
        try pair.encoder.writer.writeAll(tail);
        try std.testing.expectEqual(lead + tail.len, try pair.encoder.finish());
        var input = std.Io.Reader.fixed(compressed.written());
        pair.decoder.init(&input, .{});
        for (0..lead / zeros.len) |_| try std.testing.expect(std.mem.eql(u8, &zeros, try pair.decoder.reader.take(zeros.len)));
        var at: usize = 0;
        while (at < tail.len) {
            const n = @min(tail.len - at, zeros.len);
            try std.testing.expectEqualSlices(u8, tail[at..][0..n], try pair.decoder.reader.take(n));
            at += n;
        }
        try std.testing.expectError(error.EndOfStream, pair.decoder.reader.takeByte());
    }
}

test "[integration] - [zstd reader]: peeks of up to 128 KiB return the stream across ring wraps" {
    const allocator = std.testing.allocator;
    const plain = try makePlain(allocator, support.pick(usize, 1_400_000, 3_000_000, 12_000_000));
    defer allocator.free(plain);
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const decoder = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(decoder);
    for ([_]?usize{ null, 100_003 }) |flush_every| {
        var compressed: std.Io.Writer.Allocating = .init(allocator);
        defer compressed.deinit();
        try encoder.init(&compressed.writer, .{ .preset = .fast });
        var from: usize = 0;
        while (from < plain.len) {
            const n = @min(plain.len - from, flush_every orelse plain.len);
            try encoder.writer.writeAll(plain[from..][0..n]);
            if (flush_every != null) try encoder.writer.flush();
            from += n;
        }
        _ = try encoder.finish();
        var input = std.Io.Reader.fixed(compressed.written());
        decoder.init(&input, .{});
        var at: usize = 0;
        var k: usize = 0;
        while (at < plain.len) : (k += 1) {
            const want = @min(plain.len - at, ([_]usize{ 1, 4093, 65_537, 131_072, 100_003 })[k % 5]);
            const got = try decoder.reader.peek(want);
            try std.testing.expectEqualSlices(u8, plain[at..][0..want], got);
            const step = @min(want, 1 + (k * 7919) % 90_001);
            decoder.reader.toss(step);
            at += step;
        }
        try std.testing.expectError(error.EndOfStream, decoder.reader.peekByte());
    }
}

test "[property] - [zstd]: the slice decoder and the reader agree on every truncation and bit flip" {
    try support.expectSliceDecoderPropertyScaled(zstd);
}

test "[failure] - [zstd]: a block that is damaged in its literals and cut behind them names the damage, by slice and by reader" {
    const allocator = std.testing.allocator;
    const plain = try allocator.alloc(u8, 3000);
    defer allocator.free(plain);
    var prng = std.Random.DefaultPrng.init(146);
    var back: usize = 0;
    for (plain, 0..) |*letter, i| {
        if (i % 40 == 0) back = 1 + prng.random().uintLessThan(usize, @max(i, 1));
        letter.* = if (i >= 200 and i % 40 < 12) plain[i - back] else "etaoin shrdlu\n"[prng.random().uintLessThan(usize, 14)];
    }
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    const stream = try encodeOne(allocator, encoder, .even, plain);
    defer allocator.free(stream);
    const slicer = try allocator.create(zstd.SliceDecoder);
    defer allocator.destroy(slicer);
    const reader = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(reader);
    const buffer = try allocator.alloc(u8, 2 * plain.len);
    defer allocator.free(buffer);
    var damaged: usize = 0;
    for (0..60) |k| {
        const at = 9 + k * 7;
        stream[at] ^= @as(u8, 1) << @intCast(k % 8);
        defer stream[at] ^= @as(u8, 1) << @intCast(k % 8);
        for ([_]usize{ 1, 5, 20, 60, 100, stream.len / 3 }) |missing| {
            const cut = stream[0 .. stream.len - missing];
            try support.expectSliceMatchesReader(zstd, slicer, reader, cut, buffer[0..plain.len], buffer[plain.len..]);
            if (slicer.decode(cut, buffer[0..plain.len])) |_| return error.TestUnexpectedResult else |err| damaged += @intFromBool(err == error.BadHuffman);
        }
    }
    try std.testing.expect(damaged > 20);
}

test "[fuzz] - [zstd]: any bit flipped in a checksummed frame fails or decodes the same bytes" {
    const allocator = std.testing.allocator;
    const stream = CORPUS[4][0];
    const plain = CORPUS[4][1];
    const damaged = try allocator.dupe(u8, stream);
    defer allocator.free(damaged);
    const slicer = try allocator.create(zstd.SliceDecoder);
    defer allocator.destroy(slicer);
    slicer.* = .{};
    const out = try allocator.alloc(u8, plain.len + 64);
    defer allocator.free(out);
    const every_bit = support.pick(bool, false, true, true);
    const stride = support.pick(usize, 3, 1, 1);
    for (0..damaged.len) |at| {
        if (at % stride != 0) continue;
        for (0..8) |bit| {
            if (!every_bit and bit != at / stride % 8) continue;
            damaged[at] ^= @as(u8, 1) << @intCast(bit);
            if (slicer.decode(damaged, out)) |n| {
                try std.testing.expectEqualSlices(u8, plain, out[0..n]);
            } else |err| try support.expectDataError(zstd.SliceError, err);
            damaged[at] ^= @as(u8, 1) << @intCast(bit);
        }
    }
    const decoder = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(decoder);
    try support.expectBoundedFlips(decoder, MIXED_FRAMES[2], support.pick(usize, 40, 2000, 20000), 7);
}

fn expectSameResult(a: anyerror!u64, a_bytes: []const u8, b: anyerror!u64, b_bytes: []const u8) !void {
    if (a) |n| {
        try std.testing.expectEqual(n, try b);
        try std.testing.expectEqualSlices(u8, a_bytes[0..@intCast(n)], b_bytes[0..@intCast(n)]);
    } else |err| try std.testing.expectError(err, b);
}

test "[property] - [zstd]: a damaged frame decodes the same whatever the output and workspace held before" {
    const allocator = std.testing.allocator;
    const damaged = try allocator.dupe(u8, MIXED_FRAMES[1]);
    defer allocator.free(damaged);
    const slicer = try allocator.create(zstd.SliceDecoder);
    defer allocator.destroy(slicer);
    slicer.* = .{};
    var readers: [2]*zstd.Decompressor = undefined;
    var outputs: [2][]u8 = undefined;
    for (&readers, &outputs, [2]u8{ 0x00, 0xff }) |*r, *o, fill| {
        r.* = try allocator.create(zstd.Decompressor);
        @memset(std.mem.asBytes(r.*), fill);
        o.* = try allocator.alloc(u8, MIXED.len + 64);
    }
    defer for (readers, outputs) |r, o| {
        allocator.destroy(r);
        allocator.free(o);
    };
    var prng = std.Random.DefaultPrng.init(1093);
    for (0..support.pick(usize, 10, 2000, 20000)) |_| {
        const at = prng.random().uintLessThan(usize, damaged.len);
        const mask = @as(u8, 1) << prng.random().int(u3);
        damaged[at] ^= mask;
        var sliced: [2]anyerror!u64 = undefined;
        var read: [2]anyerror!u64 = undefined;
        for (0..2) |k| {
            @memset(outputs[k], if (k == 0) 0x00 else 0xff);
            sliced[k] = if (slicer.decode(damaged, outputs[k])) |n| n else |err| err;
        }
        try expectSameResult(sliced[0], outputs[0], sliced[1], outputs[1]);
        for (0..2) |k| {
            @memset(outputs[k], if (k == 0) 0x00 else 0xff);
            var input = std.Io.Reader.fixed(damaged);
            var sink = std.Io.Writer.fixed(outputs[k]);
            read[k] = support.decompressAll(readers[k], &input, &sink, .{ .max_output_bytes = MIXED.len });
        }
        try expectSameResult(read[0], outputs[0], read[1], outputs[1]);
        damaged[at] ^= mask;
    }
}

test "[failure] - [zstd]: every cut of a frame is Truncated" {
    const allocator = std.testing.allocator;
    const stream = CORPUS[4][0];
    const slicer = try allocator.create(zstd.SliceDecoder);
    defer allocator.destroy(slicer);
    slicer.* = .{};
    const decoder = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(decoder);
    var out: [64 * 1024]u8 = undefined;
    var discard: std.Io.Writer.Discarding = .init(&.{});
    for (0..stream.len) |cut| {
        try std.testing.expectError(error.Truncated, slicer.decode(stream[0..cut], &out));
        var input = std.Io.Reader.fixed(stream[0..cut]);
        try std.testing.expectError(error.Truncated, support.decompressAll(decoder, &input, &discard.writer, .{}));
    }
}

test "[failure] - [zstd]: each damaged header and block field fails with its error" {
    const raw_a = "\x09\x00\x00A";
    const cases = comptime .{
        .{ "\x28\xb5\x2f\xfe\x20\x01" ++ raw_a, error.BadHeader },
        .{ frame("\x28\x01" ++ raw_a), error.BadHeader },
        .{ frame("\x21\x07\x01" ++ raw_a), error.DictionaryUnsupported },
        .{ frame("\x20\x01\x07\x00\x00"), error.BadBlock },
        .{ frame("\x20\x02" ++ raw_a), error.ContentSizeMismatch },
        .{ frame("\x20\x01\x08\x00\x00A" ++ raw_a), error.ContentSizeMismatch },
        .{ frame("\x00\x00\x09\x20\x00" ++ repeat("A", 1025)), error.BadBlock },
        .{ frame("\x24\x01" ++ raw_a ++ "\x00\x00\x00\x00"), error.ChecksumMismatch },
        .{ frame("\x20\x01" ++ raw_a) ++ "junk", error.TrailingData },
        .{ frame("\x20\x10\x4d\x00\x00\x00\x01\x80\xfa\xff\x0f\x00\x00\x01"), error.BadSequences },
        .{ frame("\x20\x10\x5d\x00\x00\x00\x01\x80\x10\xfe\xff\xff\xff\xff\xff\xff"), error.BadSequences },
        .{ frame("\x20\x10\x15\x00\x00\x0c\x00"), error.BadLiterals },
        .{ frame("\x20\x10\x25\x00\x00\x02\x00\x00\x00"), error.BadLiterals },
        .{ frame("\x20\x10\x1d\x00\x00\x28AB"), error.BadLiterals },
        .{ frame("\x20\x10\x1d\x00\x00\x89A\x00"), error.BadLiterals },
        .{ frame("\x20\x10\x2d\x00\x00\x56\x80\x00AB"), error.BadLiterals },
        .{ frame("\x20\x14\x75\x00\x00\x42\x81\x02\x07\xfa\xff\x0f\x00\x00\x00\x01\x00\x00\x00"), error.BadHuffman },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(@as(anyerror, case[1]), sliceError(case[0], 64));
        try std.testing.expectEqual(@as(anyerror, case[1]), readerError(case[0], .{}));
    }
    try std.testing.expectEqual(error.Truncated, sliceError("", 64));
    try std.testing.expectEqual(error.Truncated, readerError("", .{}));
}

test "[edge] - [zstd]: the format's errata and permissive-decoder frames decode or fail as zstd -d does" {
    const failures = comptime .{
        .{ frame("\x20\x05\x01\x00\x00"), error.ContentSizeMismatch },
        .{ frame("\x20\x00\x04\x00\x00\x01\x00\x00"), error.BadBlock },
        .{ frame("\x20\x00\x15\x00\x00\x00\x00"), error.BadBlock },
        .{ frame("\x00\x00\x55\x00\x00\x72\x80\x01\x04\x20\x7e\x1f\x02\xaa\x00"), error.BadHuffman },
        .{ frame("\x00\x00\x45\x00\x00\x08\x00\x02\x00\x2f\x43\x0b\xae"), error.BadOffset },
    };
    inline for (failures) |case| {
        try std.testing.expectEqual(@as(anyerror, case[1]), sliceError(case[0], 64));
        try std.testing.expectEqual(@as(anyerror, case[1]), readerError(case[0], .{}));
    }
    const tiny_fse = repeat("\xf3", 5) ++ repeat("\xf1", 5) ++ repeat("\xf0", 5) ++ repeat("\xec", 5) ++ repeat("\xeb", 5) ++
        repeat("\xc6", 4) ++ "\xc5\xc7\xf0\x9d\x43\x00\x00\x00\xe0\xe0";
    const valid = comptime .{
        .{ frame("\x00\x00\x1d\x00\x00\x00\x80\x00"), "" },
        .{ frame("\x00\x00\x15\x00\x00\x00\x00"), "" },
        .{ frame("\x00\x00\x1d\x00\x00\x08A\x00"), "A" },
        .{ frame("\x00\x00\x85\x00\x00" ++ FOUR_OF_SIX), "\x00\x01\x01\x00\x01\x01" },
        .{ &SKIPPABLE, "" },
        .{ frame("\x21\x00\x01\x09\x00\x00A"), "A" },
        .{ frame("\x20\x27\xc5\x00\x00\x80\xf3\xf1\xf0\xec\xeb\xc6\xc5\xc7\xf0\x9d\x43\x00\x00\x00\xe0\xe0\x06\x58\x01\x00\x60\x3e\x52"), tiny_fse },
    };
    inline for (valid) |case| {
        try expectSlice(case[0], case[1]);
        try expectReader(case[0], case[1], 17, 3);
    }
}

const FourStreams = struct {
    room: [1200]u8 = undefined,

    const Case = struct { table: []const u8, width: usize, symbol: u8, from: usize, end: usize };

    const ONE_BIT = "\x80\x10";
    const TWELVE_BITS = "\x8b\xcb\xa9\x87\x65\x43\x21";

    fn make(self: *FourStreams, table: []const u8, width: usize, symbols: usize, first: usize) []const u8 {
        const counts = [4]usize{ first, symbols, symbols, symbols };
        var section: usize = table.len + 6;
        for (counts) |n| section += n * width / 8 + 1;
        var w = std.Io.Writer.fixed(&self.room);
        w.writeAll(&MAGIC ++ "\x40\x00") catch unreachable;
        w.writeInt(u16, @intCast(4 * symbols - 256), .little) catch unreachable;
        w.writeInt(u24, @intCast(1 | 2 << 1 | (3 + section + 1) << 3), .little) catch unreachable;
        w.writeInt(u24, @intCast(2 | 1 << 2 | 4 * symbols << 4 | section << 14), .little) catch unreachable;
        w.writeAll(table) catch unreachable;
        for (counts[0..3]) |n| w.writeInt(u16, @intCast(n * width / 8 + 1), .little) catch unreachable;
        for (counts) |n| for (0..n * width / 8 + 1) |byte| {
            var bits: u8 = 0;
            for (0..8) |bit| {
                const at = 8 * byte + bit;
                if (at % width == 0 and at <= n * width) bits |= @as(u8, 1) << @intCast(bit);
            }
            w.writeByte(bits) catch unreachable;
        };
        w.writeByte(0) catch unreachable;
        return w.buffered();
    }
};

test "[edge] - [zstd]: four literal streams of codes of 1 and of 12 bits decode, and a stream too short for its symbols is BadHuffman" {
    const pair = try Pair.init();
    defer pair.deinit();
    var streams: FourStreams = .{};
    var out: [1024]u8 = undefined;
    for ([_]FourStreams.Case{
        .{ .table = FourStreams.ONE_BIT, .width = 1, .symbol = 1, .from = support.pick(usize, 78, 64, 64), .end = 85 },
        .{ .table = FourStreams.TWELVE_BITS, .width = 12, .symbol = 12, .from = support.pick(usize, 80, 64, 64), .end = 85 },
        .{ .table = FourStreams.TWELVE_BITS, .width = 1, .symbol = 0, .from = support.pick(usize, 230, 200, 200), .end = 232 },
    }) |case| {
        for (case.from..case.end) |symbols| {
            const whole = streams.make(case.table, case.width, symbols, symbols);
            try std.testing.expectEqual(4 * symbols, try pair.slicer.decode(whole, &out));
            try std.testing.expect(std.mem.allEqual(u8, out[0 .. 4 * symbols], case.symbol));
            for (0..symbols) |first| {
                const short = streams.make(case.table, case.width, symbols, first);
                try std.testing.expectError(error.BadHuffman, pair.slicer.decode(short, &out));
                var input = std.Io.Reader.fixed(short);
                var discard: std.Io.Writer.Discarding = .init(&.{});
                try std.testing.expectError(error.BadHuffman, support.decompressAll(pair.decoder, &input, &discard.writer, .{}));
            }
        }
    }
}

test "[failure] - [zstd]: a block's damage is reported before an output limit its literals alone pass" {
    const cases = comptime .{
        .{ frame("\x00\x38\x2d\x00\x00\x45\x06\x41\x01\x03"), 64, error.BadSequences },
        .{ frame("\x00\x00\x45\x00\x00\x08\x00\x02\x00\x2f\x43\x0b\xae"), 0, error.BadOffset },
        .{ frame("\x00\x00\x55\x00\x00\x72\x80\x01\x04\x20\x7e\x1f\x02\xaa\x00"), 3, error.BadHuffman },
        .{ frame("\x00\x00\x85\x00\x00" ++ FOUR_OF_SIX), 3, error.OutputLimitExceeded },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(@as(anyerror, case[2]), sliceError(case[0], case[1]));
        try std.testing.expectEqual(@as(anyerror, case[2]), readerError(case[0], .{ .max_output_bytes = case[1] }));
    }
}

test "[failure] - [zstd]: a window above the reader's cap is WindowTooLarge and the slice decoder takes it" {
    const block = "\x09\x00\x00A";
    inline for (.{ "\x00\x70", "\x00\xaf" }) |head| {
        try std.testing.expectEqual(error.WindowTooLarge, readerError(comptime frame(head ++ block), .{}));
        try expectSlice(comptime frame(head ++ block), "A");
    }
    try std.testing.expectEqual(error.WindowTooLarge, sliceError(comptime frame("\x00\xb0" ++ block), 64));
}

test "[failure] - [zstd]: output limits stop the slice decoder and the reader" {
    try std.testing.expectEqual(error.OutputLimitExceeded, sliceError(MIXED_FRAMES[1], MIXED.len - 1));
    try std.testing.expectEqual(error.OutputLimitExceeded, readerError(MIXED_FRAMES[1], .{ .max_output_bytes = MIXED.len - 1 }));
    const allocator = std.testing.allocator;
    const decoder = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(MIXED_FRAMES[0]);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectError(error.OutputLimitExceeded, support.decompressAll(decoder, &input, &out.writer, .{ .max_output_bytes = 1000 }));
    try std.testing.expectEqualSlices(u8, MIXED[0..1000], out.written());
}

test "[edge] - [zstd]: trailing data stays in the input with .leave" {
    const stream = comptime frame("\x20\x01\x09\x00\x00A") ++ "XYZ";
    const allocator = std.testing.allocator;
    const decoder = try allocator.create(zstd.Decompressor);
    defer allocator.destroy(decoder);
    var input = std.Io.Reader.fixed(stream);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expectEqual(@as(u64, 1), try support.decompressAll(decoder, &input, &out.writer, .{ .trailing_data = .leave }));
    try std.testing.expectEqualStrings("A", out.written());
    try std.testing.expectEqualStrings("XYZ", input.buffered());
}

test "[unit] - [zstd]: the error sets are the documented ones" {
    const slice = [_][]const u8{ "Truncated", "BadHeader", "WindowTooLarge", "DictionaryUnsupported", "BadBlock", "BadLiterals", "BadHuffman", "BadSequences", "BadOffset", "ContentSizeMismatch", "ChecksumMismatch", "TrailingData", "OutputLimitExceeded" };
    try support.expectErrorNames(zstd.SliceError, &slice);
    try support.expectErrorNames(zstd.DecompressError, &(slice ++ [_][]const u8{ "InputBufferTooSmall", "PeekTooLarge", "ReadFailed" }));
}

test "[property] - [zstd encode]: a dense frame does not depend on what the workspace held behind its input" {
    const allocator = std.testing.allocator;
    const encoder = try allocator.create(zstd.Compressor);
    defer allocator.destroy(encoder);
    for ([_]u64{ 634_129, 2_916_914, 4_375_127, 10_416_788 }) |seed| {
        var plain: [400]u8 = undefined;
        var x = seed *% 0x9E3779B97F4A7C15;
        for (&plain) |*b| {
            x = x *% 6364136223846793005 +% 1442695040888963407;
            b.* = 'a' + @as(u8, @intCast((x >> 33) % 20));
        }
        const from: usize = @intCast((x >> 40) % (plain.len - 12));
        @memcpy(plain[plain.len - 4 ..], plain[from..][0..4]);
        var frames: [2][1024]u8 = undefined;
        var sizes: [2]usize = undefined;
        for ([_]u8{ plain[from + 4], plain[from + 4] ^ 0x80 }, &frames, &sizes) |held, *out, *size| {
            var output: std.Io.Writer = .fixed(out);
            const before: [plain.len + 64]u8 = @splat(held);
            try encoder.init(&output, .{ .preset = .fast });
            try encoder.writer.writeAll(&before);
            _ = try encoder.finish();
            output = .fixed(out);
            try encoder.init(&output, .{ .preset = .dense });
            try encoder.writer.writeAll(&plain);
            _ = try encoder.finish();
            size.* = output.end;
        }
        try support.expectBytes(frames[0][0..sizes[0]], frames[1][0..sizes[1]]);
    }
}
