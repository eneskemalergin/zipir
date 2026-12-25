//! Coverage-guided fuzz targets over zipir's public parsers and codecs. Without `--fuzz` each target runs its seed
//! inputs once; with `-Doptimize=ReleaseSafe --fuzz=N` it runs a campaign, and a found input is saved under
//! `.zig-cache/f/` while the run still exits 0, so `fuzz.sh` checks for it. Properties: a decoder given any bytes, read
//! sizes, and buffer sizes ends in success within its output limit or a documented error; the slice decoder and the
//! reader agree (every format, and any bytes placed as one zstd block); a BGZF block decodes as its gzip member does
//! (pair tables against none); zipir and std's flate give the same bytes where both decode; every compressor
//! round-trips, and so do zstd frames of several blocks. Where a target takes its buffers from `edges`, they end at a
//! page without access, so a byte read or written past one ends the run in every build mode. `-Dplanted` builds only a
//! target with a planted crash, which `fuzz.sh --self-check` requires a campaign to find. The structure-aware tar
//! target is `fuzz_tar.zig`. Every seed is written as `std.testing.Smith` reads it, a slice as its length and bytes and
//! each choice as eight bytes (`encodeSeed`, `encodeChoices`).

const std = @import("std");
const zipir = @import("zipir");
const support = @import("support");
const fixtures = @import("fixtures");
const planted_build = @import("fuzz_options").planted;

test {
    _ = &plantedCrash;
    _ = @import("fuzz_tar.zig");
}

const Smith = std.testing.Smith;
const LIMIT = 1 << 20;
const bgzf = zipir.bgzf;
const repeat = support.repeat;

const STREAMS = &[_][]const u8{
    fixtures.short6,
    fixtures.long_codes,
    fixtures.repeat_zero,
    fixtures.fixed_codes,
    fixtures.empty_single,
    fixtures.final_stored,
};

const ZSTD_FRAMES = &[_][]const u8{
    fixtures.zstd_corpus_a,
    fixtures.zstd_corpus_b,
    fixtures.zstd_corpus_c,
    fixtures.zstd_corpus_d,
    fixtures.zstd_corpus_e,
};

const LZ4_FRAMES = &[_][]const u8{
    "\x04\x22\x4d\x18\x44\x40\x5e\x01\x00\x00\x80\x41\x00\x00\x00\x00\x4d\x9a\x65\x10",
    "\x50\x2a\x4d\x18\x01\x00\x00\x00s\x04\x22\x4d\x18\x44\x40\x5e\x00\x00\x00\x00\x05\x5d\xcc\x02",
};

const SNAPPY_STREAMS = &[_][]const u8{
    "\xff\x06\x00\x00sNaPpY\x01\x05\x00\x00\xb3\xad\x60\x3e\x41",
    "\xff\x06\x00\x00sNaPpY\xfe\x01\x00\x00p",
};

const Edge = struct {
    const SIZE = 1 << 18;
    bytes: []u8 = &.{},

    fn tail(self: *Edge, len: usize) ![]u8 {
        if (self.bytes.len == 0) {
            const pages = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), SIZE + std.heap.page_size_max);
            try std.process.protectMemory(@alignCast(pages[SIZE..]), .{});
            self.bytes = pages[0..SIZE];
        }
        return self.bytes[SIZE - len ..];
    }

    fn copy(self: *Edge, bytes: []const u8) ![]u8 {
        const to = try self.tail(bytes.len);
        @memcpy(to, bytes);
        return to;
    }
};

var edges: [3]Edge = @splat(.{});

fn input(smith: *Smith, buffer: []u8) ![]u8 {
    return edges[0].copy(buffer[0..smith.slice(buffer)]);
}

fn encodeSeed(comptime bytes: []const u8, comptime choices: []const u64) []const u8 {
    const encoded = comptime encoded: {
        var out: [4 + bytes.len + 8 * choices.len]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], @intCast(bytes.len), .little);
        @memcpy(out[4..][0..bytes.len], bytes);
        for (choices, 0..) |choice, i| std.mem.writeInt(u64, out[4 + bytes.len + 8 * i ..][0..8], choice, .little);
        break :encoded out;
    };
    return &encoded;
}

fn encodeChoices(comptime choices: []const u64) []const u8 {
    const encoded = comptime encoded: {
        var out: [8 * choices.len]u8 = undefined;
        for (choices, 0..) |choice, i| std.mem.writeInt(u64, out[8 * i ..][0..8], choice, .little);
        break :encoded out;
    };
    return &encoded;
}

fn encodeSeeds(comptime streams: []const []const u8, comptime choices: []const u64) [streams.len][]const u8 {
    comptime {
        var seeds: [streams.len][]const u8 = undefined;
        for (streams, &seeds) |stream, *seed| seed.* = encodeSeed(stream[0..@min(stream.len, 8192)], choices);
        return seeds;
    }
}

fn readerShape(smith: *Smith) [2]usize {
    const sizes = [_]usize{ 16, 17, 64, 4096 };
    return .{ sizes[smith.index(sizes.len)], @as(usize, smith.valueRangeAtMost(u32, 1, 64)) };
}

fn decodeAny(comptime Decoder: type, decoder: *Decoder, bytes: []const u8, smith: *Smith) !void {
    const shape = readerShape(smith);
    var source = support.Source.init(bytes, try edges[1].tail(shape[0]), shape[1]);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    if (support.decompressAll(decoder, &source.reader, &sink.writer, .{ .max_output_bytes = LIMIT })) |n| {
        try std.testing.expect(n <= LIMIT);
    } else |err| try support.expectDataError(Decoder.DecompressError, err);
}

fn decoders(_: void, smith: *Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const bytes = try input(smith, &buffer);
    const codecs = .{ zipir.gzip, zipir.zlib, zipir.deflate, bgzf, zipir.zstd, zipir.lz4, zipir.snappy };
    switch (smith.index(codecs.len)) {
        inline 0...codecs.len - 1 => |k| {
            const decoder = try std.testing.allocator.create(codecs[k].Decompressor);
            defer std.testing.allocator.destroy(decoder);
            try decodeAny(codecs[k].Decompressor, decoder, bytes, smith);
        },
        else => unreachable,
    }
}

test "[fuzz] - [decompressors]: any bytes end within the limit or in a documented error" {
    const seeds = comptime encodeSeeds(STREAMS, &.{ 0, 3, 64 }) ++ encodeSeeds(STREAMS, &.{ 0, 2, 64 }) ++ encodeSeeds(ZSTD_FRAMES, &.{ 4, 3, 64 }) ++
        encodeSeeds(&.{fixtures.zlib_a}, &.{ 1, 0, 1 }) ++ encodeSeeds(&.{fixtures.raw_a}, &.{ 2, 0, 1 }) ++ encodeSeeds(&.{&bgzf.EOF_MARKER}, &.{ 3, 1, 5 }) ++
        encodeSeeds(LZ4_FRAMES, &.{ 5, 0, 1 }) ++ encodeSeeds(SNAPPY_STREAMS, &.{ 6, 0, 1 });
    try std.testing.fuzz({}, decoders, .{ .corpus = &seeds });
}

fn slices(_: void, smith: *Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const bytes = try input(smith, &buffer);
    const room = @as(usize, smith.valueRangeAtMost(u32, 0, 20_000));
    const output = try edges[1].tail(room);
    const scratch = try edges[2].tail(room);
    inline for (.{ zipir.gzip, zipir.zlib, zipir.deflate, zipir.zstd, zipir.lz4, zipir.snappy }) |Namespace| {
        const slicer = try std.testing.allocator.create(Namespace.SliceDecoder);
        defer std.testing.allocator.destroy(slicer);
        const reader = try std.testing.allocator.create(Namespace.Decompressor);
        defer std.testing.allocator.destroy(reader);
        try support.expectSliceMatchesReader(Namespace, slicer, reader, bytes, output, scratch);
    }
}

test "[fuzz] - [slice decoders]: any bytes decode as the reader decodes them" {
    const seeds = comptime encodeSeeds(STREAMS, &.{20_000}) ++ encodeSeeds(STREAMS, &.{100}) ++
        encodeSeeds(&.{ fixtures.zlib_a, fixtures.raw_a }, &.{64}) ++
        encodeSeeds(ZSTD_FRAMES, &.{20_000}) ++ encodeSeeds(ZSTD_FRAMES, &.{100}) ++
        encodeSeeds(LZ4_FRAMES, &.{64}) ++ encodeSeeds(SNAPPY_STREAMS, &.{64});
    try std.testing.fuzz({}, slices, .{ .corpus = &seeds });
}

fn zstdBlocks(_: void, smith: *Smith) anyerror!void {
    var stream: [9 + 4096]u8 = undefined;
    @memcpy(stream[0..6], "\x28\xb5\x2f\xfd\x00\x38");
    const body: u32 = smith.slice(stream[9..]);
    std.mem.writeInt(u24, stream[6..9], @intCast(5 | (body << 3)), .little);
    const room = @as(usize, smith.valueRangeAtMost(u32, 0, 1 << 17));
    const output = try edges[1].tail(room);
    const scratch = try edges[2].tail(room);
    const slicer = try std.testing.allocator.create(zipir.zstd.SliceDecoder);
    defer std.testing.allocator.destroy(slicer);
    const reader = try std.testing.allocator.create(zipir.zstd.Decompressor);
    defer std.testing.allocator.destroy(reader);
    try support.expectSliceMatchesReader(zipir.zstd, slicer, reader, try edges[0].copy(stream[0 .. 9 + body]), output, scratch);
}

test "[fuzz] - [zstd blocks]: any bytes as one compressed block decode by slice as the reader decodes them" {
    try std.testing.fuzz({}, zstdBlocks, .{ .corpus = &.{
        encodeSeed("\x80\xf3\xf1\xf0\xec\xeb\xc6\xc5\xc7\xf0\x9d\x43\x00\x00\x00\xe0\xe0\x06\x58\x01\x00\x60\x3e\x52", &.{1 << 17}),
        encodeSeed("\x72\x80\x01\x04\x20\x7e\x1f\x02\xaa\x00", &.{3}),
        encodeSeed("\x00\x01\x80\xfa\xff\x0f\x00\x00\x01", &.{64}),
        encodeSeed("\x45\x06\x41\x01\x03", &.{64}),
        encodeSeed("\x00\x01\x80\x10\xfe\xff\xff\xff\xff\xff\xff", &.{1 << 17}),
        encodeSeed("\x42\x81\x02\x07\xfa\xff\x0f\x00\x00\x00\x01\x00\x00\x00", &.{1 << 17}),
    } });
}

fn blocks(_: void, smith: *Smith) anyerror!void {
    const plain = try std.testing.allocator.alloc(u8, bgzf.BLOCK_INPUT);
    defer std.testing.allocator.free(plain);
    const encoder = try std.testing.allocator.create(bgzf.BlockEncoder);
    defer std.testing.allocator.destroy(encoder);
    const decoder = try std.testing.allocator.create(bgzf.BlockDecoder);
    defer std.testing.allocator.destroy(decoder);
    const gzip = try std.testing.allocator.create(zipir.gzip.Decompressor);
    defer std.testing.allocator.destroy(gzip);
    const block = try std.testing.allocator.create([bgzf.MAX_BLOCK]u8);
    defer std.testing.allocator.destroy(block);
    const out = (try edges[1].tail(bgzf.MAX_BLOCK))[0..bgzf.MAX_BLOCK];
    const kept = (try edges[2].tail(bgzf.MAX_BLOCK))[0..bgzf.MAX_BLOCK];

    const text = plain[0..smith.slice(plain[0..4096])];
    var len = text.len;
    for (0..@as(usize, smith.valueRangeAtMost(u32, 0, 15))) |_| {
        if (len + text.len > plain.len) break;
        @memcpy(plain[len..][0..text.len], text);
        len += text.len;
    }
    const presets = [_]zipir.Preset{ .fast, .even, .dense };
    const size = try encoder.compressBlock(plain[0..len], block, presets[smith.index(presets.len)]);
    for (0..@as(usize, smith.valueRangeAtMost(u32, 0, 3))) |_| {
        block[smith.index(size)] ^= @as(u8, 1) << smith.value(u3);
    }
    const bytes = try edges[0].copy(block[0..size]);

    @memset(kept, 0xa5);
    const into = decoder.decodeBlockInto(bytes, out);
    const copied = decoder.decodeBlock(bytes, kept);
    if (into) |n| {
        try std.testing.expectEqual(n, try copied);
        try std.testing.expectEqualSlices(u8, out[0..n], kept[0..n]);
    } else |err| {
        try std.testing.expectError(err, copied);
        for (kept) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
        try support.expectDataError(bgzf.DecompressError, err);
    }

    var source = std.Io.Reader.fixed(bytes);
    var sink = std.Io.Writer.fixed(kept);
    const member = support.decompressAll(gzip, &source, &sink, .{ .max_output_bytes = bgzf.MAX_BLOCK });
    if (into) |n| {
        try std.testing.expectEqual(@as(u64, n), try member);
        try std.testing.expectEqualSlices(u8, out[0..n], sink.buffered());
    } else |err| switch (err) {
        error.BlockSizeMismatch, error.BadBlockSize, error.NotBgzf, error.BlockTooLarge, error.BadHeader => {},
        else => if (member) |_| return error.GzipAcceptedWhatBgzfRejected else |_| {},
    }
}

test "[fuzz] - [bgzf blocks]: a block decodes as its gzip member, in both block calls, damaged or not" {
    try std.testing.fuzz({}, blocks, .{ .corpus = &.{
        encodeSeed("ACGT\n", &.{ 15, 0, 0 }),
        encodeSeed(repeat("A", 300), &.{ 3, 1, 1, 20, 2 }),
        encodeSeed("", &.{ 0, 2, 0 }),
    } });
}

fn tables(_: void, smith: *Smith) anyerror!void {
    var plain: [20_000]u8 = undefined;
    const text = plain[0..smith.slice(plain[0..2000])];
    var len = text.len;
    while (len + text.len <= plain.len and text.len != 0 and smith.boolWeighted(1, 3)) {
        @memcpy(plain[len..][0..text.len], text);
        len += text.len;
    }
    const encoder = try std.testing.allocator.create(zipir.deflate.Compressor);
    defer std.testing.allocator.destroy(encoder);
    var stream_buffer: [24_000]u8 = undefined;
    var sink = std.Io.Writer.fixed(&stream_buffer);
    var source = std.Io.Reader.fixed(plain[0..len]);
    const presets = [_]zipir.Preset{ .fast, .even, .dense };
    _ = try support.compressAll(encoder, &source, &sink, .{ .preset = presets[smith.index(presets.len)] });
    const stream = try edges[0].copy(sink.buffered());
    for (0..@as(usize, smith.valueRangeAtMost(u32, 0, 2))) |_| {
        if (stream.len != 0) stream[smith.index(@min(stream.len, 64))] ^= @as(u8, 1) << smith.value(u3);
    }

    const slicer = try std.testing.allocator.create(zipir.deflate.SliceDecoder);
    defer std.testing.allocator.destroy(slicer);
    const ours = try edges[1].tail(len + @as(usize, smith.valueRangeAtMost(u32, 0, 300)));
    const n = slicer.decode(stream, ours) catch |err| return support.expectDataError(zipir.deflate.SliceError, err);

    var std_input = std.Io.Reader.fixed(stream);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var std_decoder: std.compress.flate.Decompress = .init(&std_input, .raw, &window);
    var theirs: [20_001]u8 = undefined;
    var std_sink = std.Io.Writer.fixed(&theirs);
    const m = std_decoder.reader.streamRemaining(&std_sink) catch return;
    try std.testing.expectEqual(m, n);
    try std.testing.expectEqualSlices(u8, std_sink.buffered(), ours[0..n]);
}

test "[fuzz] - [deflate tables]: zipir and std's flate decode to the same bytes where both succeed" {
    try std.testing.fuzz({}, tables, .{ .corpus = &.{
        encodeSeed("ACGT\nACGA\n", &.{ 1, 1, 0, 0, 0, 300 }),
        encodeSeed(repeat("abc", 40), &.{ 0, 2, 1, 9, 5, 0 }),
        encodeSeed("", &.{ 1, 0, 0 }),
        encodeSeed(repeat("ACGTTGCA\n", 222), &(@as([9]u64, @splat(1)) ++ [_]u64{ 1, 0, 0 })),
    } });
}

fn bgzfFiles(_: void, smith: *Smith) anyerror!void {
    const sizes = [_]usize{ 0, 1, 1000, 32_768, 65_280, 65_535, 65_536, 65_537, 98_304, 131_072 };
    const count = @as(usize, smith.valueRangeAtMost(u32, 1, 6));
    var lens: [6]usize = undefined;
    var total: usize = 0;
    for (lens[0..count]) |*len| {
        len.* = if (smith.boolWeighted(3, 1)) sizes[smith.index(sizes.len)] else @as(usize, smith.valueRangeAtMost(u32, 0, 140_000));
        total += len.*;
    }
    const plain = try std.testing.allocator.alloc(u8, total);
    defer std.testing.allocator.free(plain);
    const seed = smith.value(u64);
    var rng = std.Random.DefaultPrng.init(seed);
    const symbols = @as(u8, smith.valueRangeAtMost(u8, 1, 255));
    for (plain) |*byte| byte.* = rng.random().uintLessThan(u8, symbols);

    const file = try std.testing.allocator.alloc(u8, count * (1 << 16) + bgzf.EOF_MARKER.len);
    defer std.testing.allocator.free(file);
    var len: usize = 0;
    var at: usize = 0;
    var oversized = false;
    for (lens[0..count]) |n| {
        const framed = support.bgzfBlock(file[len..], plain[at..][0..n], "", 0) catch |err| switch (err) {
            error.NoSpaceLeft => return,
            else => return err,
        };
        len += framed.len;
        at += n;
        oversized = oversized or n > bgzf.MAX_BLOCK;
    }
    @memcpy(file[len..][0..bgzf.EOF_MARKER.len], &bgzf.EOF_MARKER);
    len += bgzf.EOF_MARKER.len;
    const damaged = smith.boolWeighted(3, 1);
    if (damaged) file[smith.index(len)] ^= @as(u8, 1) << smith.value(u3);
    const bytes = file[0..len];

    const decoder = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(decoder);
    const shape = readerShape(smith);
    var buffer: [4096]u8 = undefined;
    var source = support.Source.init(bytes, buffer[0..shape[0]], shape[1]);
    const out = try std.testing.allocator.alloc(u8, total + 1);
    defer std.testing.allocator.free(out);
    var sink = std.Io.Writer.fixed(out);
    const got = support.decompressAll(decoder, &source.reader, &sink, .{});
    if (got) |n| {
        try std.testing.expect(!oversized or damaged);
        if (!damaged) {
            try std.testing.expectEqual(@as(u64, total), n);
            try std.testing.expectEqualSlices(u8, plain, sink.buffered());
        }
    } else |err| {
        try support.expectDataError(bgzf.DecompressError, err);
        if (!damaged) try std.testing.expectEqual(error.BlockTooLarge, err);
        if (!damaged) try std.testing.expect(oversized);
    }

    if (!damaged and !oversized) {
        const gzip = try std.testing.allocator.create(zipir.gzip.Decompressor);
        defer std.testing.allocator.destroy(gzip);
        var whole = std.Io.Reader.fixed(bytes);
        var gzip_sink = std.Io.Writer.fixed(out);
        try std.testing.expectEqual(@as(u64, total), try support.decompressAll(gzip, &whole, &gzip_sink, .{}));
        try std.testing.expectEqualSlices(u8, plain, gzip_sink.buffered());
    }
}

test "[fuzz] - [bgzf files]: blocks of any decoded size decode whole, or an oversized one is BlockTooLarge" {
    try std.testing.fuzz({}, bgzfFiles, .{ .corpus = &.{
        encodeChoices(&.{ 3, 1, 2, 1, 3, 1, 4, 7, 4, 0, 1, 5 }),
        encodeChoices(&.{ 2, 0, 70_000, 1, 1, 9, 2, 0, 3, 64 }),
        encodeChoices(&.{ 1, 1, 8, 11, 2, 0, 0, 1 }),
        encodeChoices(&.{ 2, 1, 2, 1, 0, 5, 2, 1, 40, 3, 2, 17 }),
    } });
}

const Visitor = struct {
    pub fn entry(_: *Visitor, _: zipir.tar.Entry) !zipir.tar.Action {
        return .read;
    }
    pub fn data(_: *Visitor, _: []const u8) !void {}
    pub fn entryEnd(_: *Visitor) !void {}
};

fn archives(_: void, smith: *Smith) anyerror!void {
    var buffer: [16_384]u8 = undefined;
    const bytes = try input(smith, &buffer);
    var name: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var link: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var visitor: Visitor = .{};
    var reader: zipir.tar.Reader(Visitor) = .init(&visitor, .{ .name = &name, .link = &link });
    const split = @as(usize, smith.valueRangeAtMost(u32, 1, 1024));
    var at: usize = 0;
    while (at < bytes.len) : (at += split) {
        reader.writer.writeAll(bytes[at..@min(bytes.len, at + split)]) catch break;
    }
    _ = reader.finish() catch |err| try support.expectDataError(zipir.tar.Error, err);
    readIndex(bytes, smith.value(u32)) catch |err| try support.expectDataError(bgzf.DecompressError, err);
    scanBlocks(bytes) catch |err| try support.expectDataError(bgzf.DecompressError, err);
}

fn readIndex(bytes: []const u8, file_size: u64) !void {
    var source = std.Io.Reader.fixed(bytes);
    var index = try bgzf.IndexReader.init(&source, file_size);
    while (try index.next()) |_| {}
}

fn scanBlocks(bytes: []const u8) !void {
    var source = std.Io.Reader.fixed(bytes);
    var scanner = bgzf.scan(&source, .{});
    while (try scanner.next()) |_| {}
}

test "[fuzz] - [tar, gzi, bgzf scan]: any bytes end in entries or a documented error" {
    try std.testing.fuzz({}, archives, .{ .corpus = &.{
        encodeSeed(fixtures.tar_ustar[0..@min(fixtures.tar_ustar.len, 16_384)], &.{ 512, 0 }),
        encodeSeed(fixtures.tar_pax[0..@min(fixtures.tar_pax.len, 16_384)], &.{ 100, 0 }),
        encodeSeed(&bgzf.EOF_MARKER, &.{ 1, 28 }),
    } });
}

fn roundTrips(_: void, smith: *Smith) anyerror!void {
    var plain: [70_000]u8 = undefined;
    const text = plain[0..smith.slice(plain[0..3000])];
    var len = text.len;
    while (len + text.len <= plain.len and text.len != 0 and smith.boolWeighted(1, 4)) {
        @memcpy(plain[len..][0..text.len], text);
        len += text.len;
    }
    const presets = [_]zipir.Preset{ .fast, .even, .dense };
    const preset = presets[smith.index(presets.len)];
    const chunk = @as(usize, smith.valueRangeAtMost(u32, 1, 70_000));
    const encoded = try std.testing.allocator.alloc(u8, len + len / 8 + 1024);
    defer std.testing.allocator.free(encoded);
    const decoded = try std.testing.allocator.alloc(u8, len + 1);
    defer std.testing.allocator.free(decoded);
    const formats = @typeInfo(zipir.Format).@"enum".fields.len;
    switch (smith.index(formats + 1)) {
        inline 0...formats - 1 => |k| {
            const format: zipir.Format = @enumFromInt(k);
            const encoder = try std.testing.allocator.create(zipir.Compressor(format));
            defer std.testing.allocator.destroy(encoder);
            var sink = std.Io.Writer.fixed(encoded);
            try encoder.init(&sink, .{ .preset = preset });
            var at: usize = 0;
            while (at < len) : (at += chunk) try encoder.writer.writeAll(plain[at..@min(len, at + chunk)]);
            try std.testing.expectEqual(@as(u64, len), try encoder.finish());
            const decoder = try std.testing.allocator.create(zipir.Decompressor(format));
            defer std.testing.allocator.destroy(decoder);
            var source = std.Io.Reader.fixed(sink.buffered());
            var out = std.Io.Writer.fixed(decoded);
            try std.testing.expectEqual(@as(u64, len), try support.decompressAll(decoder, &source, &out, .{}));
            try std.testing.expectEqualSlices(u8, plain[0..len], out.buffered());
        },
        else => {
            const encoder = try std.testing.allocator.create(bgzf.Compressor);
            defer std.testing.allocator.destroy(encoder);
            var sink = std.Io.Writer.fixed(encoded);
            try encoder.init(&sink, .{ .preset = preset, .split = if (smith.value(bool)) .lines else .fill });
            var at: usize = 0;
            while (at < len) : (at += chunk) try encoder.writer.writeAll(plain[at..@min(len, at + chunk)]);
            _ = try encoder.finish();
            const decoder = try std.testing.allocator.create(bgzf.Decompressor);
            defer std.testing.allocator.destroy(decoder);
            var source = std.Io.Reader.fixed(sink.buffered());
            var out = std.Io.Writer.fixed(decoded);
            try std.testing.expectEqual(@as(u64, len), try support.decompressAll(decoder, &source, &out, .{}));
            try std.testing.expectEqualSlices(u8, plain[0..len], out.buffered());
        },
    }
}

test "[fuzz] - [compressors]: any plaintext, preset, and write size round-trips in every format" {
    try std.testing.fuzz({}, roundTrips, .{ .corpus = &.{
        encodeSeed(repeat("ACGT\n", 20), &.{ 1, 1, 0, 0, 7, 0 }),
        encodeSeed(repeat("\x00\xff", 100), &.{ 0, 1, 64, 1 }),
        encodeSeed("", &.{ 2, 1, 2 }),
        encodeSeed(repeat("ACGT\n", 20), &.{ 1, 0, 2, 70_000, 3 }),
        encodeSeed(repeat("ACGT\n", 20), &.{ 0, 1, 33, 6, 1 }),
        encodeSeed(repeat("ACGT\n", 20), &.{ 1, 0, 2, 70_000, 4 }),
        encodeSeed(repeat("ACGT\n", 20), &.{ 1, 0, 1, 70_000, 5 }),
    } });
}

fn bareBlocks(comptime Namespace: type, smith: *Smith, bytes: []const u8) !void {
    const decoder: Namespace.BlockDecoder = .{};
    const room = @as(usize, smith.valueRangeAtMost(u32, 0, 70_000));
    if (decoder.decodeBlock(try edges[0].copy(bytes), try edges[1].tail(room))) |n| {
        try std.testing.expect(n <= room);
    } else |err| try support.expectDataError(Namespace.BlockError, err);

    var plain: [70_000]u8 = undefined;
    @memcpy(plain[0..bytes.len], bytes);
    var len = bytes.len;
    while (len + bytes.len <= plain.len and bytes.len != 0 and smith.boolWeighted(1, 4)) {
        @memcpy(plain[len..][0..bytes.len], bytes);
        len += bytes.len;
    }
    const encoder = try std.testing.allocator.create(Namespace.BlockEncoder);
    defer std.testing.allocator.destroy(encoder);
    const presets = [_]zipir.Preset{ .fast, .even, .dense };
    const coded = try edges[2].tail(Namespace.blockBound(len));
    const size = try encoder.compressBlock(try edges[0].copy(plain[0..len]), coded, presets[smith.index(presets.len)]);
    const output = try edges[1].tail(len);
    try std.testing.expectEqual(len, try decoder.decodeBlock(try edges[0].copy(coded[0..size]), output));
    try std.testing.expectEqualSlices(u8, plain[0..len], output);
}

fn bareLz4AndSnappy(_: void, smith: *Smith) anyerror!void {
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    if (smith.value(bool)) try bareBlocks(zipir.lz4, smith, bytes) else try bareBlocks(zipir.snappy, smith, bytes);
}

test "[fuzz] - [bare blocks]: any bytes as an LZ4 or Snappy block end in a documented error or within the room, and as data come back" {
    try std.testing.fuzz({}, bareLz4AndSnappy, .{ .corpus = &.{
        encodeSeed("\x1f\x61\x01\x00\x20\x50\x61\x61\x61\x61\x61", &.{ 1, 70_000, 1, 0, 1 }),
        encodeSeed("\x31\x00\x61\xbe\x01\x00", &.{ 0, 70_000, 0, 2 }),
        encodeSeed(repeat("ACGT\n", 40), &.{ 1, 100, 1, 1, 0, 2 }),
        encodeSeed("", &.{ 0, 0, 0 }),
    } });
}

const SECTIONS_LIMIT = 3 * 131_072 + 4_096;
const SECTION_MAX = 48_000;

fn zstdSections(_: void, smith: *Smith) anyerror!void {
    const allocator = std.testing.allocator;
    const plain = try allocator.alloc(u8, SECTIONS_LIMIT);
    defer allocator.free(plain);
    var phrase_buffer: [48]u8 = undefined;
    const phrase = try input(smith, &phrase_buffer);
    var rng = std.Random.DefaultPrng.init(smith.value(u64));
    const r = rng.random();
    var len: usize = 0;
    while (len < plain.len) {
        const section = plain[len..][0..@min(plain.len - len, 1 + @as(usize, smith.valueRangeAtMost(u32, 0, SECTION_MAX)))];
        switch (smith.index(4)) {
            0 => r.bytes(section),
            1 => for (section, 0..) |*b, k| {
                b.* = if (phrase.len == 0) 0 else phrase[k % phrase.len];
            },
            2 => {
                const width = @as(usize, smith.valueRangeAtMost(u32, 4, 40));
                for (section, 0..) |*b, k| {
                    b.* = if (k < width or r.uintLessThan(usize, width) < 2) 'a' + r.uintLessThan(u8, 26) else section[k - width];
                }
            },
            else => {
                const back = 1 + @as(usize, smith.valueRangeAtMost(u32, 0, 300_000));
                for (section, 0..) |*b, k| b.* = if (back <= len + k) plain[len + k - back] else 0;
            },
        }
        len += section.len;
        if (!smith.boolWeighted(1, 15)) break;
    }
    const preset: zipir.Preset = if (smith.value(bool)) .dense else .even;
    const chunk = @as(usize, smith.valueRangeAtMost(u32, 1_000, 200_000));
    const flush = smith.value(bool);
    const encoded = try allocator.alloc(u8, len + len / 8 + 4096);
    defer allocator.free(encoded);
    const decoded = try allocator.alloc(u8, len + 64);
    defer allocator.free(decoded);
    const encoder = try allocator.create(zipir.zstd.Compressor);
    defer allocator.destroy(encoder);
    var sink = std.Io.Writer.fixed(encoded);
    try encoder.init(&sink, .{ .preset = preset });
    var at: usize = 0;
    while (at < len) : (at += chunk) {
        try encoder.writer.writeAll(plain[at..@min(len, at + chunk)]);
        if (flush) try encoder.writer.flush();
    }
    try std.testing.expectEqual(@as(u64, len), try encoder.finish());
    const slicer = try allocator.create(zipir.zstd.SliceDecoder);
    defer allocator.destroy(slicer);
    slicer.* = .{};
    try std.testing.expectEqual(len, try slicer.decode(sink.buffered(), decoded));
    try std.testing.expectEqualSlices(u8, plain[0..len], decoded[0..len]);
    const decoder = try allocator.create(zipir.zstd.Decompressor);
    defer allocator.destroy(decoder);
    var source = std.Io.Reader.fixed(sink.buffered());
    var out = std.Io.Writer.fixed(decoded);
    try std.testing.expectEqual(@as(u64, len), try support.decompressAll(decoder, &source, &out, .{}));
    try std.testing.expectEqualSlices(u8, plain[0..len], out.buffered());
}

test "[fuzz] - [zstd sections]: frames of several blocks of noise, text, records and copies round-trip at even and dense" {
    try std.testing.fuzz({}, zstdSections, .{ .corpus = &.{
        encodeSeed("scan spectrum intensity\n", &.{ 7, 47_999, 1, 1, 30_000, 0, 1, 47_999, 2, 16, 1, 47_999, 3, 70_000, 1, 47_999, 1, 1, 47_999, 0, 1, 47_999, 2, 28, 0, 1, 131_072, 0 }),
        encodeSeed("ACGT", &.{ 11, 47_999, 1, 1, 20_000, 0, 1, 47_999, 1, 1, 47_999, 2, 9, 1, 47_999, 3, 5, 1, 47_999, 1, 0, 0, 70_001, 1 }),
        encodeSeed("", &.{ 3, 47_999, 0, 1, 47_999, 0, 1, 47_999, 0, 1, 47_999, 0, 0, 1, 200_000, 0 }),
    } });
}

fn planted(bytes: []const u8) void {
    if (bytes.len >= 3 and bytes[0] == 'B') {
        if (bytes[1] == 'U') {
            if (bytes[2] == 'G') @panic("planted crash found");
        }
    }
}

fn plantedCrash(_: void, smith: *Smith) anyerror!void {
    var buffer: [64]u8 = undefined;
    planted(try input(smith, &buffer));
}

test "[fuzz] - [runner]: a planted crash is found, which proves the runner and its coverage work" {
    if (!planted_build) return error.SkipZigTest;
    try std.testing.fuzz({}, plantedCrash, .{ .corpus = &.{"AAA"} });
}
