//! Public BGZF contracts. Fixture blocks are built independently of the BGZF code: a zipir gzip member whose
//! 10-byte header is replaced by one with FEXTRA, the given subfields, then `BC`.

const std = @import("std");
const support = @import("support.zig");
const zipir = @import("zipir");
const bgzf = zipir.bgzf;

const EOF = &bgzf.EOF_MARKER;

const block = support.bgzfBlock;

const Fixture = struct {
    bytes: [140000]u8 = undefined,
    len: usize = 0,
    plain: [70000]u8 = undefined,
    plain_len: usize = 0,
    starts: [8]u64 = undefined,
    blocks: usize = 0,

    fn add(self: *Fixture, plain: []const u8, extra: []const u8) !void {
        self.starts[self.blocks] = self.len;
        self.blocks += 1;
        const b = try block(self.bytes[self.len..], plain, extra, 0);
        self.len += b.len;
        @memcpy(self.plain[self.plain_len..][0..plain.len], plain);
        self.plain_len += plain.len;
    }

    fn addEof(self: *Fixture) void {
        self.starts[self.blocks] = self.len;
        self.blocks += 1;
        @memcpy(self.bytes[self.len..][0..EOF.len], EOF);
        self.len += EOF.len;
    }

    fn stream(self: *const Fixture) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn standard() !*Fixture {
    const f = try std.testing.allocator.create(Fixture);
    errdefer std.testing.allocator.destroy(f);
    f.* = .{};
    var text: [60000]u8 = undefined;
    for (&text, 0..) |*b, i| b.* = "ACGT\n"[(i * 7 + i / 13) % 5];
    try f.add(text[0..60000], "");
    try f.add("second block", "XY\x03\x00\x1f\x8b\x07");
    try f.add("", "ZZ\x00\x00");
    f.addEof();
    return f;
}

const Summary = struct { bytes: u64, blocks: u64, eof_marker: bool };

fn decode(reader: *bgzf.Decompressor, bytes: []const u8, chunk: usize, options: bgzf.DecompressOptions, expected: []const u8) !Summary {
    var buffer: [32]u8 = undefined;
    var source = support.Source.init(bytes, &buffer, chunk);
    var oracle = std.Io.Reader.fixed(expected);
    var scratch: [13]u8 = undefined;
    var sink = support.Sink{ .output = &scratch, .oracle = &oracle, .max_drain = 7 };
    const n = try support.decompressAll(reader, &source.reader, &sink.writer, options);
    try std.testing.expect(!sink.mismatch);
    try std.testing.expectEqual(expected.len, sink.count);
    try std.testing.expectEqual(@as(u64, expected.len), n);
    return .{ .bytes = n, .blocks = reader.framing.blocks, .eof_marker = reader.framing.eof_marker };
}

fn readAt(reader: *bgzf.Decompressor, source: *std.Io.File.Reader, offset: bgzf.VirtualOffset, out: []u8) !usize {
    try reader.seek(source, offset);
    return reader.reader.readSliceShort(out) catch reader.err.?;
}

fn readAtUncompressed(reader: *bgzf.Decompressor, source: *std.Io.File.Reader, entries: []const bgzf.IndexEntry, uoffset: u64, out: []u8) !usize {
    try reader.seekUncompressed(source, entries, uoffset);
    return reader.reader.readSliceShort(out) catch reader.err.?;
}

test "[integration] - [bgzf decompressor]: blocks decode through short I/O and report the EOF marker" {
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    for ([_]usize{ 1, 7, 4099 }) |chunk| {
        const summary = try decode(reader, f.stream(), chunk, .{}, f.plain[0..f.plain_len]);
        try std.testing.expectEqual(@as(u64, 4), summary.blocks);
        try std.testing.expect(summary.eof_marker);
    }
    const eof_only = try decode(reader, EOF, 1, .{ .require_eof_marker = true }, "");
    try std.testing.expect(eof_only.eof_marker);
    var gzip_decoder: zipir.Decompressor(.gzip) = undefined;
    var fixed = std.Io.Reader.fixed(f.stream());
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectEqual(@as(u64, f.plain_len), try support.decompressAll(&gzip_decoder, &fixed, &discard.writer, .{}));
}

test "[failure] - [bgzf decompressor]: structure, size, and end-of-file errors are documented" {
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    const plain = f.plain[0..f.plain_len];
    const no_eof = f.stream()[0 .. f.len - EOF.len];
    const summary = try decode(reader, no_eof, 5, .{}, plain);
    try std.testing.expect(!summary.eof_marker);
    try std.testing.expectError(error.MissingEofMarker, decode(reader, no_eof, 5, .{ .require_eof_marker = true }, plain));
    var bytes: [70000]u8 = undefined;
    for ([_]i32{ -1, 1 }) |delta| {
        const bad = try block(&bytes, "size field off by one", "", delta);
        try std.testing.expectError(error.BlockSizeMismatch, decode(reader, bad, 3, .{}, "size field off by one"));
    }
    var gzip_member: [64]u8 = undefined;
    var plain_reader = std.Io.Reader.fixed("A");
    var member_writer = std.Io.Writer.fixed(&gzip_member);
    const encoder = try std.testing.allocator.create(zipir.Compressor(.gzip));
    defer std.testing.allocator.destroy(encoder);
    _ = try support.compressAll(encoder, &plain_reader, &member_writer, .{});
    try std.testing.expectError(error.NotBgzf, decode(reader, member_writer.buffered(), 3, .{}, "A"));
    for (1..f.starts[1]) |cut| try std.testing.expectError(error.Truncated, decode(reader, f.stream()[0..cut], 11, .{}, plain));
    var trailing: [140010]u8 = undefined;
    @memcpy(trailing[0..f.len], f.stream());
    @memcpy(trailing[f.len..][0..4], "junk");
    try std.testing.expectError(error.TrailingData, decode(reader, trailing[0 .. f.len + 4], 9, .{}, plain));
    for ([_]usize{ 27, 28 }) |capacity| {
        var buffer: [28]u8 = undefined;
        var source = support.Source.init(trailing[0 .. f.len + 4], buffer[0..capacity], 9);
        reader.init(&source.reader, .{ .trailing_data = .leave });
        const count = reader.reader.discardRemaining();
        if (capacity == 27) {
            try std.testing.expectError(error.ReadFailed, count);
            try std.testing.expectEqual(@as(?bgzf.DecompressError, error.InputBufferTooSmall), reader.err);
        } else {
            try std.testing.expectEqual(plain.len, try count);
            try std.testing.expectEqualStrings("junk", try source.reader.take(4));
        }
    }
}

test "[failure] - [bgzf]: a block size too small for a block, and an ISIZE over 65,536, fail in the scan and in both decoders" {
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    const blocks = try std.testing.allocator.create(bgzf.BlockDecoder);
    defer std.testing.allocator.destroy(blocks);
    const out = try std.testing.allocator.create([bgzf.MAX_BLOCK]u8);
    defer std.testing.allocator.destroy(out);
    for ([_]usize{ 27, 28 }) |size| {
        const small = size == 27;
        var marker = bgzf.EOF_MARKER;
        if (small) std.mem.writeInt(u16, marker[16..18], 26, .little) else std.mem.writeInt(u32, marker[24..28], 65_537, .little);
        var input = std.Io.Reader.fixed(&marker);
        var scanner = bgzf.scan(&input, .{});
        try std.testing.expectError(@as(bgzf.DecompressError, if (small) error.BadBlockSize else error.BlockTooLarge), scanner.next());
        const expected: bgzf.DecompressError = if (small) error.BadBlockSize else error.IsizeMismatch;
        try std.testing.expectError(expected, blocks.decodeBlock(marker[0..size], out));
        try std.testing.expectError(expected, decode(reader, &marker, 9, .{}, ""));
    }
}

test "[failure] - [bgzf decompressor]: a block decoding past 65536 bytes is too large whatever its ISIZE claims" {
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    const zeros = try std.testing.allocator.alloc(u8, 65537);
    defer std.testing.allocator.free(zeros);
    @memset(zeros, 0);
    var bytes: [70000]u8 = undefined;
    const big = try block(&bytes, zeros, "", 0);
    try std.testing.expectError(error.BlockTooLarge, decode(reader, big, 4096, .{}, zeros));
    try std.testing.expectError(error.OutputLimitExceeded, decode(reader, big, 4096, .{ .max_output_bytes = 100 }, zeros));
    var out: [bgzf.MAX_BLOCK]u8 = undefined;
    var decoder: bgzf.BlockDecoder = undefined;
    try std.testing.expectError(error.BlockTooLarge, decoder.decodeBlock(big, &out));
}

test "[regression] - [bgzf decompressor]: a block too large is BlockTooLarge when it starts with exactly one block of room" {
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    const zeros = try std.testing.allocator.alloc(u8, 2 * bgzf.MAX_BLOCK);
    defer std.testing.allocator.free(zeros);
    @memset(zeros, 0);
    var bytes: [4096]u8 = undefined;
    var len: usize = 0;
    for ([_]usize{ bgzf.MAX_BLOCK, bgzf.MAX_BLOCK / 2, 2 * bgzf.MAX_BLOCK }) |size| {
        len += (try block(bytes[len..], zeros[0..size], "", 0)).len;
    }
    @memcpy(bytes[len..][0..EOF.len], EOF);
    len += EOF.len;
    var source = std.Io.Reader.fixed(bytes[0..len]);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.BlockTooLarge, support.decompressAll(reader, &source, &sink.writer, .{}));
}

test "[failure] - [bgzf decompressor]: an extra subfield that overruns XLEN is BadHeader in every reader" {
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    var bytes: [70000]u8 = undefined;
    var out: [bgzf.MAX_BLOCK]u8 = undefined;
    var decoder: bgzf.BlockDecoder = undefined;
    for ([_][]const u8{ "XY\x09\x00ab", "XY\x05\x00ab" }) |extra| {
        const bad = try block(&bytes, "subfield", extra, 0);
        try std.testing.expectError(error.BadHeader, decode(reader, bad, 3, .{}, "subfield"));
        try std.testing.expectError(error.BadHeader, decoder.decodeBlock(bad, &out));
        var buffer: [16]u8 = undefined;
        var source = support.Source.init(bad, &buffer, 3);
        var scanner = bgzf.scan(&source.reader, .{});
        try std.testing.expectError(error.BadHeader, scanner.next());
    }
}

test "[edge] - [bgzf]: an empty extra subfield after BC is skipped, and such a block is not the EOF marker" {
    const bytes = "\x1f\x8b\x08\x04\x00\x00\x00\x00\x00\xff\x0a\x00BC\x02\x00\x1f\x00ZZ\x00\x00\x03" ++ support.repeat("\x00", 9);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    try std.testing.expectEqual(Summary{ .bytes = 0, .blocks = 1, .eof_marker = false }, try decode(reader, bytes, 3, .{}, ""));
    var buffer: [16]u8 = undefined;
    var source = support.Source.init(bytes, &buffer, 3);
    var scanner = bgzf.scan(&source.reader, .{});
    try std.testing.expectEqual(bgzf.Block{ .coffset = 0, .size = bytes.len, .data_size = 0 }, (try scanner.next()).?);
    try std.testing.expectEqual(@as(?bgzf.Block, null), try scanner.next());
    try std.testing.expect(!scanner.eof_marker);
}

test "[property] - [bgzf scan]: blocks, sizes, the EOF marker, and trailing data match the built stream without decoding" {
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const sizes = [_]u32{ 60000, 12, 0, 0 };
    var buffer: [16]u8 = undefined;
    var source = support.Source.init(f.stream(), &buffer, 3);
    var scanner = bgzf.scan(&source.reader, .{ .require_eof_marker = true });
    var i: usize = 0;
    while (try scanner.next()) |b| : (i += 1) {
        try std.testing.expectEqual(f.starts[i], b.coffset);
        const end = if (i + 1 < f.blocks) f.starts[i + 1] else f.len;
        try std.testing.expectEqual(end - f.starts[i], b.size);
        try std.testing.expectEqual(sizes[i], b.data_size);
    }
    try std.testing.expectEqual(f.blocks, i);
    try std.testing.expect(scanner.eof_marker);
    source = support.Source.init(f.stream()[0 .. f.len - EOF.len], &buffer, 5);
    scanner = bgzf.scan(&source.reader, .{ .require_eof_marker = true });
    while (scanner.next()) |b| {
        if (b == null) return error.MarkerNotRequired;
    } else |err| try std.testing.expectEqual(error.MissingEofMarker, err);
    source = support.Source.init(f.stream()[0 .. f.len - 1], &buffer, 5);
    scanner = bgzf.scan(&source.reader, .{});
    while (scanner.next()) |b| {
        if (b == null) return error.TruncationAccepted;
    } else |err| try std.testing.expectEqual(error.Truncated, err);
    var trailing: [140010]u8 = undefined;
    @memcpy(trailing[0..f.len], f.stream());
    @memcpy(trailing[f.len..][0..4], "junk");
    for ([_]usize{ 1, 4 }) |junk| {
        source = support.Source.init(trailing[0 .. f.len + junk], &buffer, 5);
        scanner = bgzf.scan(&source.reader, .{ .trailing_data = .leave });
        i = 0;
        while (try scanner.next()) |_| i += 1;
        try std.testing.expectEqual(f.blocks, i);
        source = support.Source.init(trailing[0 .. f.len + junk], &buffer, 5);
        scanner = bgzf.scan(&source.reader, .{});
        while (scanner.next()) |b| {
            if (b == null) return error.TrailingDataAccepted;
        } else |err| try std.testing.expectEqual(error.TrailingData, err);
    }
}

test "[property] - [bgzf]: blockSize gives a block's size from its first bytes, null while they are too few, and NotBgzf for gzip" {
    var bytes: [200]u8 = undefined;
    for ([_][]const u8{ "", "XY\x01\x00z", "AB\x00\x00" }) |extra| {
        const whole = try block(&bytes, "blocks begin with their size", extra, 0);
        const known = 12 + extra.len + 6;
        for (0..whole.len + 1) |len| {
            try std.testing.expectEqual(if (len < known) null else @as(?u32, @intCast(whole.len)), try bgzf.blockSize(whole[0..len]));
        }
        whole[12 + extra.len] = 'b';
        try std.testing.expectError(error.NotBgzf, bgzf.blockSize(whole));
        whole[3] = 0;
        try std.testing.expectError(error.NotBgzf, bgzf.blockSize(whole));
    }
    try std.testing.expectEqual(@as(?u32, 28), try bgzf.blockSize(&bgzf.EOF_MARKER));
}

test "[failure] - [bgzf block decoder]: a block that fails its checks leaves the caller's output untouched" {
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const decoder = try std.testing.allocator.create(bgzf.BlockDecoder);
    defer std.testing.allocator.destroy(decoder);
    var out: [bgzf.MAX_BLOCK]u8 = undefined;
    const first = f.bytes[0..f.starts[1]];
    for ([_]usize{ first.len - 8, first.len - 4, first.len / 2, 20 }) |at| {
        var damaged: [70000]u8 = undefined;
        @memcpy(damaged[0..first.len], first);
        damaged[at] ^= 0x04;
        @memset(&out, 0x5a);
        if (decoder.decodeBlock(damaged[0..first.len], &out)) |_| return error.DamagedBlockDecoded else |_| {}
        for (out) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
    }
}

test "[property] - [bgzf block decoder]: every block decoded alone concatenates to the stream's output" {
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const decoder = try std.testing.allocator.create(bgzf.BlockDecoder);
    defer std.testing.allocator.destroy(decoder);
    var out: [bgzf.MAX_BLOCK]u8 = undefined;
    var at: usize = 0;
    for (0..f.blocks) |i| {
        const end = if (i + 1 < f.blocks) f.starts[i + 1] else f.len;
        const n = try decoder.decodeBlock(f.bytes[f.starts[i]..end], &out);
        try std.testing.expectEqualSlices(u8, f.plain[at..][0..n], out[0..n]);
        at += n;
    }
    try std.testing.expectEqual(f.plain_len, at);
    try std.testing.expectError(error.BlockSizeMismatch, decoder.decodeBlock(f.bytes[0 .. f.starts[1] + 1], &out));
}

test "[property] - [bgzf block decoder]: decoding into the caller's buffer gives what decodeBlock gives, damaged or not" {
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const decoder = try std.testing.allocator.create(bgzf.BlockDecoder);
    defer std.testing.allocator.destroy(decoder);
    const outs = try std.testing.allocator.create([2][bgzf.MAX_BLOCK]u8);
    defer std.testing.allocator.destroy(outs);
    var damaged: [70000]u8 = undefined;
    for (0..f.blocks) |i| {
        const end = if (i + 1 < f.blocks) f.starts[i + 1] else f.len;
        const bytes = f.bytes[f.starts[i]..end];
        for ([_]?usize{ null, 0, 9, bytes.len / 2, bytes.len - 8, bytes.len - 4, bytes.len - 1 }) |at| {
            @memcpy(damaged[0..bytes.len], bytes);
            if (at) |k| damaged[k] ^= 0x21;
            const want = decoder.decodeBlock(damaged[0..bytes.len], &outs[0]);
            const got = decoder.decodeBlockInto(damaged[0..bytes.len], &outs[1]);
            if (want) |n| {
                try std.testing.expectEqual(n, try got);
                try std.testing.expectEqualSlices(u8, outs[0][0..n], outs[1][0..n]);
            } else |err| try std.testing.expectError(err, got);
        }
        try std.testing.expectError(error.BlockSizeMismatch, decoder.decodeBlockInto(f.bytes[f.starts[0] .. f.starts[1] + 1], &outs[1]));
    }
}

test "[property] - [bgzf decompressor]: reads at every block start and inside blocks match the full output, and a refused seek holds until the next" {
    const io = std.testing.io;
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.gz", .data = f.stream() });
    const file = try tmp.dir.openFile(io, "f.gz", .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var source = file.reader(io, &buffer);
    reader.init(&source.interface, .{});
    const plain = f.plain[0..f.plain_len];
    const block_plain = [_]u64{ 0, 60000, 60012, 60012 };
    var out: [70000]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(1616);
    for (0..200) |k| {
        const b = k % 2;
        const uoffset: u16 = if (b == 0) rng.random().uintAtMost(u16, 60000) else rng.random().uintAtMost(u16, 12);
        const length = rng.random().uintAtMost(u64, 70000);
        const n = try readAt(reader, &source, .{ .coffset = @intCast(f.starts[b]), .uoffset = uoffset }, out[0..@intCast(length)]);
        const from = block_plain[b] + uoffset;
        try std.testing.expectEqual(@min(length, plain.len - from), n);
        try std.testing.expectEqualSlices(u8, plain[from..][0..n], out[0..n]);
    }
    var one: [1]u8 = undefined;
    for ([_]bgzf.VirtualOffset{
        .{ .coffset = @intCast(f.starts[1]), .uoffset = 13 },
        .{ .coffset = 5, .uoffset = 0 },
        .{ .coffset = @intCast(f.len), .uoffset = 0 },
        .{ .coffset = @intCast(f.starts[1] + 16), .uoffset = 0 },
    }) |offset| {
        try std.testing.expectError(error.BadVirtualOffset, reader.seek(&source, offset));
        try std.testing.expectError(error.ReadFailed, reader.reader.readSliceShort(&one));
        try std.testing.expectEqual(error.BadVirtualOffset, reader.err.?);
        try std.testing.expectEqual(1, try readAt(reader, &source, .{ .coffset = 0, .uoffset = 7 }, &one));
        try std.testing.expectEqual(plain[7], one[0]);
    }
}

test "[failure] - [bgzf decompressor]: a refused seek leaves nothing to read, neither what it passed over nor what was held before" {
    const io = std.testing.io;
    var bytes: [600]u8 = undefined;
    var out: std.Io.Writer = .fixed(&bytes);
    var starts: [4]u48 = undefined;
    const encoder = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(encoder);
    try encoder.init(&out, .{});
    for (&starts, "abcd") |*start, letter| {
        start.* = @intCast(out.end);
        try encoder.writer.splatByteAll(letter, 100);
        try encoder.writer.flush();
    }
    _ = try encoder.finish();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.gz", .data = out.buffered() });
    const file = try tmp.dir.openFile(io, "f.gz", .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var source = file.reader(io, &buffer);
    const decoder = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(decoder);
    decoder.init(&source.interface, .{});
    const r = &decoder.reader;
    for ([_]bgzf.VirtualOffset{ .{ .coffset = starts[0], .uoffset = 150 }, .{ .coffset = starts[1], .uoffset = 101 }, .{ .coffset = starts[2] + 1, .uoffset = 0 } }) |offset| {
        try decoder.seek(&source, .{ .coffset = starts[1], .uoffset = 30 });
        try std.testing.expectEqual('b', try r.peekByte());
        try std.testing.expect(std.meta.isError(decoder.seek(&source, offset)));
        try std.testing.expectEqual(0, r.bufferedLen());
        try std.testing.expectError(error.ReadFailed, r.takeByte());
        try std.testing.expect(decoder.err != null);
    }
    try decoder.seek(&source, .{ .coffset = starts[3], .uoffset = 0 });
    try r.discardAll(100);
    try std.testing.expectError(error.EndOfStream, r.takeByte());
    for ([_]bgzf.VirtualOffset{ try decoder.tell(), .{ .coffset = @intCast(out.end - bgzf.EOF_MARKER.len), .uoffset = 0 } }) |end| {
        try decoder.seek(&source, end);
        try std.testing.expectError(error.EndOfStream, r.takeByte());
        try std.testing.expectEqual(null, decoder.err);
    }
}

fn standardOffset(f: *const Fixture, at: u64) bgzf.VirtualOffset {
    if (at < 60000) return .{ .coffset = @intCast(f.starts[0]), .uoffset = @intCast(at) };
    if (at < 60012) return .{ .coffset = @intCast(f.starts[1]), .uoffset = @intCast(at - 60000) };
    return .{ .coffset = @intCast(f.starts[2]), .uoffset = 0 };
}

test "[property] - [bgzf decompressor]: tell gives each byte's virtual offset through reads, peeks and seeks" {
    try std.testing.expectEqual(0x1234 << 16 | 56, @as(u64, @bitCast(bgzf.VirtualOffset{ .coffset = 0x1234, .uoffset = 56 })));
    const io = std.testing.io;
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    var input = std.Io.Reader.fixed(f.stream());
    reader.init(&input, .{});
    try std.testing.expectEqual(standardOffset(f, 0), try reader.tell());
    var rng = std.Random.DefaultPrng.init(4242);
    var at: u64 = 0;
    var out: [5000]u8 = undefined;
    while (at < f.plain_len) {
        const length = rng.random().uintAtMost(usize, @min(out.len, f.plain_len - at));
        if (rng.random().boolean()) {
            _ = try reader.reader.peek(length);
            try std.testing.expectEqual(standardOffset(f, at), try reader.tell());
        }
        try reader.reader.readSliceAll(out[0..length]);
        at += length;
        try std.testing.expectEqual(standardOffset(f, at), try reader.tell());
    }
    try std.testing.expectError(error.EndOfStream, reader.reader.takeByte());
    try std.testing.expectEqual(standardOffset(f, at), try reader.tell());
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.gz", .data = f.stream() });
    const file = try tmp.dir.openFile(io, "f.gz", .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var source = file.reader(io, &buffer);
    reader.init(&source.interface, .{});
    for ([_]bgzf.VirtualOffset{ .{ .coffset = @intCast(f.starts[1]), .uoffset = 5 }, .{ .coffset = 0, .uoffset = 59999 }, .{ .coffset = 0, .uoffset = 0 } }) |offset| {
        try reader.seek(&source, offset);
        try std.testing.expectEqual(offset, try reader.tell());
        const block_start: u64 = if (offset.coffset == 0) 0 else 60000;
        const from = block_start + offset.uoffset;
        try reader.reader.readSliceAll(out[0..3]);
        try std.testing.expectEqual(standardOffset(f, from + 3), try reader.tell());
    }
}

test "[property] - [bgzf decompressor]: between data blocks tell names the next block with data, and after the last one the end block" {
    var bytes: [512]u8 = undefined;
    const first = try block(&bytes, "first part\n", "", 0);
    var len = first.len;
    @memcpy(bytes[len..][0..EOF.len], EOF);
    len += EOF.len;
    const second_at = len;
    const second = try block(bytes[len..], "second part\n", "", 0);
    len += second.len;
    const end_at = len;
    @memcpy(bytes[len..][0..EOF.len], EOF);
    len += EOF.len;
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    var input = std.Io.Reader.fixed(bytes[0..len]);
    reader.init(&input, .{});
    var out: [12]u8 = undefined;
    try reader.reader.readSliceAll(out[0..2]);
    try std.testing.expectEqual(bgzf.VirtualOffset{ .coffset = 0, .uoffset = 2 }, try reader.tell());
    try reader.reader.readSliceAll(out[0..9]);
    try std.testing.expectEqual(bgzf.VirtualOffset{ .coffset = @intCast(second_at), .uoffset = 0 }, try reader.tell());
    try reader.reader.readSliceAll(out[0..12]);
    try std.testing.expectEqual(bgzf.VirtualOffset{ .coffset = @intCast(end_at), .uoffset = 0 }, try reader.tell());
    try std.testing.expectError(error.EndOfStream, reader.reader.takeByte());
}

test "[failure] - [bgzf decompressor]: tell reports a position the block log dropped as unavailable" {
    const stream = try std.testing.allocator.alloc(u8, 200 * 64 + EOF.len);
    defer std.testing.allocator.free(stream);
    var starts: [200]u64 = undefined;
    var len: usize = 0;
    for (&starts, 0..) |*start, index| {
        start.* = len;
        len += (try block(stream[len..], &.{"ACGT"[index % 4]}, "", 0)).len;
    }
    @memcpy(stream[len..][0..EOF.len], EOF);
    len += EOF.len;
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    var input = std.Io.Reader.fixed(stream[0..len]);
    reader.init(&input, .{});
    for (starts) |start| {
        try std.testing.expectEqual(bgzf.VirtualOffset{ .coffset = @intCast(start), .uoffset = 0 }, try reader.tell());
        _ = try reader.reader.takeByte();
    }
    try std.testing.expectEqual(bgzf.VirtualOffset{ .coffset = @intCast(len - EOF.len), .uoffset = 0 }, try reader.tell());
    input = std.Io.Reader.fixed(stream[0..len]);
    reader.init(&input, .{});
    _ = try reader.reader.peek(150);
    try std.testing.expectError(error.PositionUnavailable, reader.tell());
    var known: usize = 0;
    for (starts[0..150]) |start| {
        if (reader.tell()) |offset| {
            try std.testing.expectEqual(bgzf.VirtualOffset{ .coffset = @intCast(start), .uoffset = 0 }, offset);
            known += 1;
        } else |err| {
            try std.testing.expectEqual(error.PositionUnavailable, err);
            try std.testing.expectEqual(@as(usize, 0), known);
        }
        reader.reader.toss(1);
    }
    try std.testing.expect(known > 1);
}

test "[failure] - [bgzf decompressor]: a read stops after its range, so damage in a later block fails only reads that reach it" {
    const io = std.testing.io;
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    f.bytes[f.starts[2] - 8] ^= 1;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.gz", .data = f.stream() });
    const file = try tmp.dir.openFile(io, "f.gz", .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var source = file.reader(io, &buffer);
    reader.init(&source.interface, .{});
    var out: [60000]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 60000), try readAt(reader, &source, .{ .coffset = 0, .uoffset = 0 }, &out));
    try std.testing.expectEqual(@as(usize, 10), try readAt(reader, &source, .{ .coffset = 0, .uoffset = 59990 }, out[0..10]));
    try std.testing.expectError(error.CrcMismatch, readAt(reader, &source, .{ .coffset = 0, .uoffset = 59990 }, out[0..11]));
}

test "[fuzz] - [bgzf decompressor]: bounded bit flips and truncations end in success or a documented error" {
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    const small = f.stream()[f.starts[1]..];
    const mutated = try std.testing.allocator.dupe(u8, small);
    defer std.testing.allocator.free(mutated);
    var rng = std.Random.DefaultPrng.init(1617);
    var scratch: [64]u8 = undefined;
    for (0..3000) |k| {
        @memcpy(mutated, small);
        mutated[rng.random().uintLessThan(usize, mutated.len)] ^= @as(u8, 1) << rng.random().int(u3);
        const input = if (k % 3 == 0) mutated[0..rng.random().uintLessThan(usize, mutated.len)] else mutated;
        var buffer: [32]u8 = undefined;
        var source = support.Source.init(input, &buffer, 7);
        var sink = support.Sink{ .output = &scratch };
        if (support.decompressAll(reader, &source.reader, &sink.writer, .{ .max_output_bytes = 1 << 20 })) |n| {
            try std.testing.expect(n <= 1 << 20);
        } else |err| if (err == error.WriteFailed or err == error.ReadFailed) return err;
        var scan_buffer: [16]u8 = undefined;
        var scan_source = support.Source.init(input, &scan_buffer, 7);
        var scanner = bgzf.scan(&scan_source.reader, .{});
        while (scanner.next() catch null) |_| {}
    }
}

fn compress(writer: *bgzf.Compressor, plain: []const u8, options: bgzf.CompressOptions, chunk: usize, out: []u8) ![]u8 {
    var buffer: [16]u8 = undefined;
    var source = support.Source.init(plain, &buffer, chunk);
    var sink = std.Io.Writer.fixed(out);
    try writer.init(&sink, options);
    _ = try source.reader.streamRemaining(&writer.writer);
    const totals = try writer.finish();
    try std.testing.expectEqual(@as(u64, plain.len), totals.uncompressed);
    try std.testing.expectEqual(@as(u64, sink.end), totals.compressed);
    return sink.buffered();
}

fn blockSizes(stream: []const u8, sizes: []u32) ![]u32 {
    var reader = std.Io.Reader.fixed(stream);
    var scanner = bgzf.scan(&reader, .{ .require_eof_marker = true });
    var n: usize = 0;
    while (try scanner.next()) |b| : (n += 1) sizes[n] = b.data_size;
    return sizes[0..n];
}

test "[edge] - [bgzf compressor]: empty input is exactly the EOF marker, and a full random block fits" {
    const writer = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(writer);
    var out: [140000]u8 = undefined;
    try std.testing.expectEqualStrings("\x1f\x8b\x08\x04\x00\x00\x00\x00\x00\xff\x06\x00BC\x02\x00\x1b\x00\x03" ++ support.repeat("\x00", 9), EOF);
    try std.testing.expectEqualSlices(u8, EOF, try compress(writer, "", .{}, 1, &out));
    var plain: [bgzf.BLOCK_INPUT]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(1717);
    rng.random().bytes(&plain);
    for ([_]zipir.gzip.CompressOptions{ .{ .preset = .fast }, .{}, .{ .preset = .dense } }) |options| {
        const stream = try compress(writer, &plain, .{ .preset = options.preset }, 4099, &out);
        var sizes: [4]u32 = undefined;
        try std.testing.expectEqualSlices(u32, &.{ bgzf.BLOCK_INPUT, 0 }, try blockSizes(stream, &sizes));
        try std.testing.expect(stream.len - EOF.len <= 65317);
    }
}

test "[failure] - [bgzf block encoder]: a block over the input limit is refused, and the largest one round-trips" {
    const encoder = try std.testing.allocator.create(bgzf.BlockEncoder);
    defer std.testing.allocator.destroy(encoder);
    const decoder = try std.testing.allocator.create(bgzf.BlockDecoder);
    defer std.testing.allocator.destroy(decoder);
    var plain: [bgzf.MAX_BLOCK]u8 = undefined;
    var encoded: [bgzf.MAX_BLOCK]u8 = undefined;
    var decoded: [bgzf.MAX_BLOCK]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(3203);
    rng.random().bytes(&plain);
    for (std.enums.values(zipir.Preset)) |preset| {
        for ([_]usize{ bgzf.BLOCK_INPUT + 1, bgzf.MAX_BLOCK }) |len| {
            try std.testing.expectError(error.BlockTooLarge, encoder.compressBlock(plain[0..len], &encoded, preset));
        }
        const size = try encoder.compressBlock(plain[0..bgzf.BLOCK_INPUT], &encoded, preset);
        const n = try decoder.decodeBlock(encoded[0..size], &decoded);
        try std.testing.expectEqualSlices(u8, plain[0..bgzf.BLOCK_INPUT], decoded[0..n]);
    }
}

test "[property] - [compress bound]: lines cut into the most blocks stay within it, at every preset" {
    const allocator = std.testing.allocator;
    const writer = try allocator.create(bgzf.Compressor);
    defer allocator.destroy(writer);
    const line = bgzf.BLOCK_INPUT + 1;
    const noise = try allocator.alloc(u8, 4 + 4 * line);
    defer allocator.free(noise);
    var rng = std.Random.DefaultPrng.init(1719);
    const r = rng.random();
    r.bytes(noise);
    std.mem.replaceScalar(u8, noise, '\n', 0);
    const plain = try allocator.dupe(u8, noise);
    defer allocator.free(plain);
    const out = try allocator.alloc(u8, bgzf.compressBound(plain.len));
    defer allocator.free(out);
    var sizes: [64]u32 = undefined;
    @memcpy(plain[0..3], "@\n\n");
    for ([_]zipir.Preset{ .fast, .even, .dense }, 1..) |preset, lines| {
        plain[2 + lines * line] = '\n';
        const len = 4 + lines * line;
        const stream = try compress(writer, plain[0..len], .{ .split = .lines, .preset = preset }, len, out);
        try std.testing.expectEqual(2 * lines + 3, (try blockSizes(stream, &sizes)).len - 1);
        try std.testing.expect(stream.len <= bgzf.compressBound(len));
    }
    try std.testing.expectEqual(EOF.len, bgzf.compressBound(0));
    try std.testing.expectEqual(std.math.maxInt(usize), bgzf.compressBound(std.math.maxInt(usize)));
    for (0..support.pick(usize, 4, 400, 4000)) |_| {
        @memcpy(plain, noise);
        var at: usize = 0;
        while (true) {
            const start = at;
            at += ([_]usize{ 1, 2, 3, line - 2, line - 1, line, line + 1 })[r.uintLessThan(usize, 7)];
            if (at > plain.len) break;
            if (r.boolean()) plain[start] = '#';
            plain[at - 1] = '\n';
        }
        const len = r.uintAtMost(usize, plain.len);
        const stream = try compress(writer, plain[0..len], .{ .split = .lines, .preset = .fast }, len + 1, out);
        try std.testing.expect(stream.len <= bgzf.compressBound(len));
    }
}

test "[property] - [bgzf compressor]: output decodes with the BGZF and gzip readers at every preset and block edge" {
    const writer = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(writer);
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    const plain = try std.testing.allocator.alloc(u8, 200000);
    defer std.testing.allocator.free(plain);
    for (plain, 0..) |*b, i| b.* = "ACGTN\n"[(i * i / 7 + i) % 6];
    const out = try std.testing.allocator.alloc(u8, 260000);
    defer std.testing.allocator.free(out);
    for ([_]bgzf.Split{ .fill, .lines }) |split| {
        for ([_]usize{ 1, 65279, 65280, 65281, 130560, 130561, 200000 }) |n| {
            const stream = try compress(writer, plain[0..n], .{ .split = split, .preset = .fast }, 997, out);
            const summary = try decode(reader, stream, 4099, .{ .require_eof_marker = true }, plain[0..n]);
            try std.testing.expect(summary.eof_marker);
            var gzip_decoder: zipir.Decompressor(.gzip) = undefined;
            var fixed = std.Io.Reader.fixed(stream);
            var discard: std.Io.Writer.Discarding = .init(&.{});
            try std.testing.expectEqual(@as(u64, n), try support.decompressAll(&gzip_decoder, &fixed, &discard.writer, .{}));
        }
    }
}

test "[property] - [bgzf compressor]: splitter plus block encoder writes exactly what the writer writes" {
    const writer = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(writer);
    const encoder = try std.testing.allocator.create(bgzf.BlockEncoder);
    defer std.testing.allocator.destroy(encoder);
    const plain = try std.testing.allocator.alloc(u8, 300000);
    defer std.testing.allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(1718);
    for (plain) |*b| b.* = if (rng.random().uintLessThan(u8, 40) == 0) '\n' else 'a' + rng.random().uintLessThan(u8, 4);
    @memset(plain[100000..180000], 'x');
    @memcpy(plain[0..12], "#h1\n@h2\n#h3\n");
    const out = try std.testing.allocator.alloc(u8, 400000);
    defer std.testing.allocator.free(out);
    const parallel = try std.testing.allocator.alloc(u8, 400000);
    defer std.testing.allocator.free(parallel);
    var encoded: [bgzf.MAX_BLOCK]u8 = undefined;
    for ([_]bgzf.Split{ .fill, .lines }) |split| {
        const stream = try compress(writer, plain, .{ .split = split }, 65536, out);
        var splitter: bgzf.BlockSplitter = .init(split);
        var at: usize = 0;
        var len: usize = 0;
        while (splitter.next(plain[at..], true)) |n| : (at += n) {
            const size = try encoder.compressBlock(plain[at..][0..n], &encoded, .even);
            @memcpy(parallel[len..][0..size], encoded[0..size]);
            len += size;
        }
        @memcpy(parallel[len..][0..EOF.len], EOF);
        try std.testing.expectEqualSlices(u8, stream, parallel[0 .. len + EOF.len]);
    }
}

test "[unit] - [bgzf splitter]: line mode gives header lines their own blocks and ends blocks after a newline, and fill waits for one full block" {
    var sizes: [8]usize = undefined;
    const cases = .{
        .{ "#one\n#two\nrow 1\nrow 2\n", &[_]usize{ 10, 12 } },
        .{ "@read\nACGT\n+\nIIII\n", &[_]usize{ 6, 12 } },
        .{ "plain text without a final newline", &[_]usize{34} },
        .{ "a\nb", &[_]usize{ 2, 1 } },
        .{ "@h\n" ++ support.repeat("x", bgzf.BLOCK_INPUT - 1) ++ "\n@a\nb\n", &[_]usize{ 3, bgzf.BLOCK_INPUT, 5 } },
    };
    inline for (cases) |case| {
        var splitter: bgzf.BlockSplitter = .init(.lines);
        var at: usize = 0;
        var n: usize = 0;
        while (splitter.next(case[0][at..], true)) |len| : (at += len) {
            sizes[n] = len;
            n += 1;
        }
        try std.testing.expectEqualSlices(usize, case[1], sizes[0..n]);
    }
    var fill: bgzf.BlockSplitter = .init(.fill);
    try std.testing.expectEqual(@as(?usize, null), fill.next("short", false));
    try std.testing.expectEqual(@as(?usize, 5), fill.next("short", true));
    const full: [bgzf.BLOCK_INPUT + 1]u8 = @splat('x');
    try std.testing.expectEqual(@as(?usize, null), fill.next(full[0 .. bgzf.BLOCK_INPUT - 1], false));
    for ([_]usize{ bgzf.BLOCK_INPUT, bgzf.BLOCK_INPUT + 1 }) |n| {
        try std.testing.expectEqual(@as(?usize, bgzf.BLOCK_INPUT), fill.next(full[0..n], false));
    }
    var lines: bgzf.BlockSplitter = .init(.lines);
    try std.testing.expectEqual(@as(?usize, null), lines.next("#h\nrow\n", false));
    try std.testing.expectEqual(@as(?usize, 3), lines.next("#h\nrow\n", true));
}

test "[property] - [bgzf splitter]: a line-mode block ends after its last newline wherever that stands" {
    var bytes: [bgzf.BlockSplitter.LOOKAHEAD]u8 = @splat('x');
    for (1..100) |back| {
        const at = bgzf.BLOCK_INPUT - back;
        bytes[at] = '\n';
        var splitter: bgzf.BlockSplitter = .init(.lines);
        try std.testing.expectEqual(@as(?usize, at + 1), splitter.next(&bytes, false));
        bytes[at] = 'x';
    }
}

test "[edge] - [bgzf compressor]: noise over 244 byte values is coded, not stored, and round-trips whatever its tail" {
    const writer = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(writer);
    const decoder = try std.testing.allocator.create(bgzf.BlockDecoder);
    defer std.testing.allocator.destroy(decoder);
    var plain: [bgzf.BLOCK_INPUT]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(244);
    for (&plain) |*b| b.* = rng.random().uintLessThan(u8, 244);
    var out: [bgzf.MAX_BLOCK + EOF.len]u8 = undefined;
    var decoded: [bgzf.MAX_BLOCK]u8 = undefined;
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| {
        for ([_]usize{ plain.len, 40_006, 40_007 }) |n| {
            const part = plain[plain.len - n ..];
            const stream = try compress(writer, part, .{ .preset = preset }, 4099, &out);
            try std.testing.expect(stream.len - EOF.len < n);
            try std.testing.expectEqual(n, try decoder.decodeBlock(stream[0 .. stream.len - EOF.len], &decoded));
            try std.testing.expectEqualSlices(u8, part, decoded[0..n]);
        }
    }
}

test "[failure] - [bgzf compressor]: flush ends a block early and write failures propagate" {
    const writer = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(writer);
    var out: [4096]u8 = undefined;
    var sink = std.Io.Writer.fixed(&out);
    try writer.init(&sink, .{});
    var first = std.Io.Reader.fixed("record one;");
    _ = try first.streamRemaining(&writer.writer);
    try writer.writer.flush();
    var second = std.Io.Reader.fixed("record two;");
    _ = try second.streamRemaining(&writer.writer);
    _ = try writer.finish();
    var sizes: [4]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 11, 11, 0 }, try blockSizes(sink.buffered(), &sizes));
    var small: [20]u8 = undefined;
    var failing = std.Io.Writer.fixed(&small);
    try writer.init(&failing, .{});
    var input = std.Io.Reader.fixed("does not fit in twenty bytes once compressed");
    _ = try input.streamRemaining(&writer.writer);
    try std.testing.expectError(error.WriteFailed, writer.finish());
}

test "[property] - [bgzf index]: entries built by scan and while writing agree and follow htslib's rule, also when both are used again" {
    const writer = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(writer);
    const plain = try std.testing.allocator.alloc(u8, 200000);
    defer std.testing.allocator.free(plain);
    for (plain, 0..) |*b, i| b.* = @truncate(i * 31 / 7);
    const out = try std.testing.allocator.alloc(u8, 260000);
    defer std.testing.allocator.free(out);
    var written_storage: [8]bgzf.IndexEntry = undefined;
    var written: bgzf.IndexBuilder = .init(&written_storage);
    var sink = std.Io.Writer.fixed(out);
    for (0..2) |_| {
        sink = std.Io.Writer.fixed(out);
        try writer.init(&sink, .{ .index = &written });
        var source = std.Io.Reader.fixed(plain);
        _ = try source.streamRemaining(&writer.writer);
        _ = try writer.finish();
    }
    const expected = [_]bgzf.IndexEntry{ .{ .coffset = 0, .uoffset = 65280 }, .{ .coffset = 0, .uoffset = 130560 }, .{ .coffset = 0, .uoffset = 195840 } };
    try std.testing.expectEqual(expected.len, written.len);
    var scanned_storage: [8]bgzf.IndexEntry = undefined;
    var scanned: bgzf.IndexBuilder = .init(&scanned_storage);
    var reader = std.Io.Reader.fixed(sink.buffered());
    var scanner = bgzf.scan(&reader, .{});
    while (try scanner.next()) |b| try scanned.add(b.coffset, b.data_size);
    try std.testing.expectEqualSlices(bgzf.IndexEntry, scanned.slice(), written.slice());
    for (expected, written.slice()) |e, w| try std.testing.expectEqual(e.uoffset, w.uoffset);
    var full: bgzf.IndexBuilder = .init(written_storage[0..2]);
    try full.add(0, 5);
    try full.add(28, 5);
    try full.add(56, 0);
    try full.add(84, 5);
    try std.testing.expectError(error.IndexFull, full.add(112, 5));
}

test "[failure] - [bgzf index]: a written index reads back, and damaged indexes are BadIndex" {
    const entries = [_]bgzf.IndexEntry{ .{ .coffset = 100, .uoffset = 65280 }, .{ .coffset = 250, .uoffset = 130560 } };
    var bytes: [40]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try bgzf.writeIndex(&writer, &entries);
    try std.testing.expectEqual(@as(usize, 40), writer.end);
    var reader = std.Io.Reader.fixed(&bytes);
    var index = try bgzf.IndexReader.init(&reader, 300);
    for (entries) |e| try std.testing.expectEqual(e, (try index.next()).?);
    try std.testing.expectEqual(@as(?bgzf.IndexEntry, null), try index.next());
    const Case = struct { bytes: []const u8, file_size: u64 };
    var backwards = bytes;
    std.mem.writeInt(u64, backwards[24..32], 50, .little);
    var level = bytes;
    std.mem.writeInt(u64, level[32..40], 65280, .little);
    var trailing: [41]u8 = undefined;
    @memcpy(trailing[0..40], &bytes);
    trailing[40] = 0;
    for ([_]Case{ .{ .bytes = &backwards, .file_size = 300 }, .{ .bytes = &level, .file_size = 300 }, .{ .bytes = &bytes, .file_size = 250 }, .{ .bytes = bytes[0..30], .file_size = 300 }, .{ .bytes = bytes[0..5], .file_size = 300 }, .{ .bytes = &trailing, .file_size = 300 } }) |case| {
        var r = std.Io.Reader.fixed(case.bytes);
        const result = blk: {
            var ix = bgzf.IndexReader.init(&r, case.file_size) catch |err| break :blk err;
            while (ix.next() catch |err| break :blk err) |_| {}
            break :blk error.Accepted;
        };
        try std.testing.expectEqual(error.BadIndex, result);
    }
}

test "[property] - [bgzf decompressor]: reads at uncompressed offsets through a full, sparse, or empty index match the full output" {
    const io = std.testing.io;
    const writer = try std.testing.allocator.create(bgzf.Compressor);
    defer std.testing.allocator.destroy(writer);
    const decoder = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(decoder);
    const plain = try std.testing.allocator.alloc(u8, 300000);
    defer std.testing.allocator.free(plain);
    var rng = std.Random.DefaultPrng.init(1818);
    for (plain) |*b| b.* = "ACGT\n"[rng.random().uintLessThan(u8, 5)];
    const out = try std.testing.allocator.alloc(u8, 400000);
    defer std.testing.allocator.free(out);
    var storage: [8]bgzf.IndexEntry = undefined;
    var index: bgzf.IndexBuilder = .init(&storage);
    var sink = std.Io.Writer.fixed(out);
    try writer.init(&sink, .{ .split = .lines, .index = &index, .preset = .fast });
    var source = std.Io.Reader.fixed(plain);
    _ = try source.streamRemaining(&writer.writer);
    _ = try writer.finish();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.gz", .data = sink.buffered() });
    const file = try tmp.dir.openFile(io, "f.gz", .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var reader = file.reader(io, &buffer);
    decoder.init(&reader.interface, .{});
    const got = try std.testing.allocator.alloc(u8, 70000);
    defer std.testing.allocator.free(got);
    for (0..support.pick(usize, 20, 100, 2000)) |k| {
        const at = if (k < 8) (if (k < index.len) index.slice()[k].uoffset else plain.len) else rng.random().uintAtMost(u64, plain.len);
        const length = rng.random().uintAtMost(u64, 70000);
        const n = try readAtUncompressed(decoder, &reader, index.slice(), at, got[0..@intCast(length)]);
        try std.testing.expectEqual(@min(length, plain.len - at), n);
        try std.testing.expectEqualSlices(u8, plain[@intCast(at)..][0..n], got[0..n]);
    }
    for ([_][]const bgzf.IndexEntry{ index.slice()[1..2], &.{} }) |sparse| {
        for (0..support.pick(usize, 5, 20, 400)) |_| {
            const at = rng.random().uintAtMost(u64, plain.len);
            const length = rng.random().uintAtMost(u64, 70000);
            const n = try readAtUncompressed(decoder, &reader, sparse, at, got[0..@intCast(length)]);
            try std.testing.expectEqual(@min(length, plain.len - at), n);
            try std.testing.expectEqualSlices(u8, plain[@intCast(at)..][0..n], got[0..n]);
        }
    }
}

test "[edge] - [bgzf]: scans and seeks read through input buffers of every small size" {
    const io = std.testing.io;
    const f = try standard();
    defer std.testing.allocator.destroy(f);
    var reference: [8]bgzf.Block = undefined;
    var count: usize = 0;
    var fixed = std.Io.Reader.fixed(f.stream());
    var scanner = bgzf.scan(&fixed, .{});
    while (try scanner.next()) |b| : (count += 1) reference[count] = b;
    var junk: [140004]u8 = undefined;
    @memcpy(junk[0..f.len], f.stream());
    @memcpy(junk[f.len..][0..4], "junk");
    var small: [16]u8 = undefined;
    for (0..small.len + 1) |capacity| {
        for ([_]usize{ 1, 5 }) |chunk| {
            var source = support.Source.init(f.stream(), small[0..capacity], chunk);
            var each = bgzf.scan(&source.reader, .{ .require_eof_marker = true });
            var n: usize = 0;
            while (try each.next()) |b| : (n += 1) try std.testing.expectEqual(reference[n], b);
            try std.testing.expectEqual(count, n);
            source = support.Source.init(junk[0 .. f.len + 4], small[0..capacity], chunk);
            each = bgzf.scan(&source.reader, .{});
            for (0..count) |_| _ = try each.next();
            try std.testing.expectError(error.TrailingData, each.next());
            source = support.Source.init(junk[0 .. f.len + 4], small[0..capacity], chunk);
            each = bgzf.scan(&source.reader, .{ .trailing_data = .leave });
            if (capacity < 2) {
                try std.testing.expectError(error.InputBufferTooSmall, each.next());
            } else {
                for (0..count) |_| _ = try each.next();
                try std.testing.expectEqual(@as(?bgzf.Block, null), try each.next());
            }
        }
    }
    const reader = try std.testing.allocator.create(bgzf.Decompressor);
    defer std.testing.allocator.destroy(reader);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.gz", .data = f.stream() });
    const file = try tmp.dir.openFile(io, "f.gz", .{});
    defer file.close(io);
    const plain = f.plain[0..f.plain_len];
    var out: [70000]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(2929);
    var file_buffer: [27]u8 = undefined;
    for ([_]usize{ 1, 4, 27 }) |capacity| {
        var source = file.reader(io, file_buffer[0..capacity]);
        reader.init(&source.interface, .{});
        for (0..30) |_| {
            const uoffset = rng.random().uintAtMost(u16, 60000);
            const length = rng.random().uintAtMost(u64, 70000);
            const n = try readAt(reader, &source, .{ .coffset = 0, .uoffset = uoffset }, out[0..@intCast(length)]);
            try std.testing.expectEqual(@min(length, plain.len - uoffset), n);
            try std.testing.expectEqualSlices(u8, plain[uoffset..][0..n], out[0..n]);
        }
    }
}

test "[unit] - [bgzf]: the public error set names exactly the documented errors" {
    const expected = [_][]const u8{ "BadBlock", "BadBlockSize", "BadDistance", "BadHeader", "BadHuffman", "BadIndex", "BadStored", "BadSymbol", "BadVirtualOffset", "BlockSizeMismatch", "BlockTooLarge", "CrcMismatch", "HeaderCrcMismatch", "HeaderTooLong", "InputBufferTooSmall", "IsizeMismatch", "MissingEofMarker", "NotBgzf", "OutputLimitExceeded", "PeekTooLarge", "ReadFailed", "ReservedFlag", "TrailingData", "Truncated", "UnsupportedMethod" };
    try support.expectErrorNames(bgzf.DecompressError, &expected);
}
