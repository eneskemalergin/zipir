//! Public contracts of the `zipir` module as a dependent package sees them: streaming round trips and slice decoding
//! for every format, BGZF indexing and seeking through a file, a tar archive inside gzip, the public checks, and the
//! same calls from an object that is linked in.

const std = @import("std");
const zipir = @import("zipir");

const LINE = "zipir from an outside package\n";
const TEXT: *const [LINE.len * 3000]u8 = @ptrCast(&@as([3000][LINE.len]u8, @splat(LINE.*)));

fn roundTrip(comptime format: zipir.Format, preset: zipir.Preset) !void {
    const allocator = std.testing.allocator;
    const compressor = try allocator.create(zipir.Compressor(format));
    defer allocator.destroy(compressor);
    const decompressor = try allocator.create(zipir.Decompressor(format));
    defer allocator.destroy(decompressor);
    var compressed: [@field(zipir, @tagName(format)).compressBound(TEXT.len)]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&compressed);
    try compressor.init(&sink, .{ .preset = preset });
    try compressor.writer.writeAll(TEXT);
    try std.testing.expectEqual(@as(u64, TEXT.len), try compressor.finish());
    var source: std.Io.Reader = .fixed(sink.buffered());
    decompressor.init(&source, .{});
    var plain: [TEXT.len]u8 = undefined;
    var out: std.Io.Writer = .fixed(&plain);
    _ = decompressor.reader.streamRemaining(&out) catch |err| return decompressor.err orelse err;
    try std.testing.expectEqualStrings(TEXT, out.buffered());
}

test "[integration] - [package]: every format round-trips at every preset" {
    inline for (.{ .gzip, .zlib, .deflate, .zstd, .lz4, .snappy }) |format| {
        for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| try roundTrip(format, preset);
    }
}

test "[integration] - [package]: a zstd frame decodes by slice into the caller's buffer" {
    const allocator = std.testing.allocator;
    const compressor = try allocator.create(zipir.zstd.Compressor);
    defer allocator.destroy(compressor);
    var compressed: [TEXT.len]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&compressed);
    try compressor.init(&sink, .{ .preset = .dense });
    try compressor.writer.writeAll(TEXT);
    _ = try compressor.finish();
    var slicer: zipir.zstd.SliceDecoder = .{};
    var plain: [TEXT.len]u8 = undefined;
    try std.testing.expectEqual(TEXT.len, try slicer.decode(sink.buffered(), &plain));
    try std.testing.expectEqualStrings(TEXT, &plain);
}

test "[integration] - [package]: every other format decodes by slice, with streams that follow one another as one" {
    const allocator = std.testing.allocator;
    inline for (.{ .gzip, .zlib, .deflate, .lz4, .snappy }) |format| {
        const namespace = @field(zipir, @tagName(format));
        const streams = if (format == .zlib or format == .deflate) 1 else 2;
        const compressor = try allocator.create(namespace.Compressor);
        defer allocator.destroy(compressor);
        const slicer = try allocator.create(namespace.SliceDecoder);
        defer allocator.destroy(slicer);
        var compressed: [streams * namespace.compressBound(TEXT.len)]u8 = undefined;
        var sink: std.Io.Writer = .fixed(&compressed);
        for (0..streams) |_| {
            try compressor.init(&sink, .{});
            try compressor.writer.writeAll(TEXT);
            _ = try compressor.finish();
        }
        var plain: [streams * TEXT.len]u8 = undefined;
        try std.testing.expectEqual(plain.len, try slicer.decode(sink.buffered(), &plain));
        for (0..streams) |k| try std.testing.expectEqualStrings(TEXT, plain[k * TEXT.len ..][0..TEXT.len]);
        try std.testing.expectError(error.OutputLimitExceeded, slicer.decode(sink.buffered(), plain[0 .. plain.len - 1]));
    }
}

test "[integration] - [package]: a BGZF file written with an index reads back from an uncompressed offset" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var entries: [64]zipir.bgzf.IndexEntry = undefined;
    var index: zipir.bgzf.IndexBuilder = .init(&entries);
    {
        const file = try tmp.dir.createFile(io, "text.gz", .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        const compressor = try allocator.create(zipir.bgzf.Compressor);
        defer allocator.destroy(compressor);
        try compressor.init(&writer.interface, .{ .split = .lines, .index = &index });
        for (0..4) |_| try compressor.writer.writeAll(TEXT);
        _ = try compressor.finish();
        try writer.interface.flush();
    }
    const file = try tmp.dir.openFile(io, "text.gz", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const decompressor = try allocator.create(zipir.bgzf.Decompressor);
    defer allocator.destroy(decompressor);
    decompressor.init(&reader.interface, .{});
    const offset = 2 * TEXT.len - 13;
    try decompressor.seekUncompressed(&reader, index.slice(), offset);
    const line = decompressor.reader.takeDelimiterExclusive('\n') catch |err| return decompressor.err orelse err;
    try std.testing.expectEqualStrings("side package", line);
}

const Source = struct {
    done: bool = false,
    data_reader: std.Io.Reader = .fixed(TEXT),

    pub fn next(self: *Source) !?zipir.tar.Entry {
        if (self.done) return null;
        self.done = true;
        return .{ .name = "notes/text.txt", .link_name = "", .kind = .file, .size = TEXT.len, .mode = 0o644, .mtime = 0 };
    }

    pub fn data(self: *Source) *std.Io.Reader {
        return &self.data_reader;
    }
};

const Visitor = struct {
    name: [64]u8 = undefined,
    name_len: usize = 0,
    bytes: std.Io.Writer.Allocating,

    pub fn entry(self: *Visitor, e: zipir.tar.Entry) !zipir.tar.Action {
        @memcpy(self.name[0..e.name.len], e.name);
        self.name_len = e.name.len;
        return .read;
    }

    pub fn data(self: *Visitor, bytes: []const u8) !void {
        try self.bytes.writer.writeAll(bytes);
    }

    pub fn entryEnd(_: *Visitor) !void {}
};

test "[integration] - [package]: a tar archive inside gzip reads back entry for entry" {
    const allocator = std.testing.allocator;
    const compressor = try allocator.create(zipir.gzip.Compressor);
    defer allocator.destroy(compressor);
    const decompressor = try allocator.create(zipir.gzip.Decompressor);
    defer allocator.destroy(decompressor);
    var source: Source = .{};
    var tar_buffer: [4096]u8 = undefined;
    var archive: zipir.tar.Writer(Source) = .init(&source, &tar_buffer, .{});
    var compressed: [TEXT.len]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&compressed);
    try compressor.init(&sink, .{});
    _ = try archive.reader.streamRemaining(&compressor.writer);
    _ = try compressor.finish();
    try std.testing.expectEqual(@as(u64, 1), try archive.finish());

    var visitor: Visitor = .{ .bytes = .init(allocator) };
    defer visitor.bytes.deinit();
    var name: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var link: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var tar_reader: zipir.tar.Reader(Visitor) = .init(&visitor, .{ .name = &name, .link = &link });
    var gz: std.Io.Reader = .fixed(sink.buffered());
    decompressor.init(&gz, .{});
    _ = decompressor.reader.streamRemaining(&tar_reader.writer) catch |err| return decompressor.err orelse err;
    const summary = try tar_reader.finish();
    try std.testing.expectEqual(@as(u64, 1), summary.entries);
    try std.testing.expect(summary.end_marker);
    try std.testing.expectEqualStrings("notes/text.txt", visitor.name[0..visitor.name_len]);
    try std.testing.expectEqualStrings(TEXT, visitor.bytes.written());
}

test "[integration] - [package]: the public checks equal a member's trailer and a stream's Adler-32" {
    const allocator = std.testing.allocator;
    var crc = zipir.Crc32.init();
    crc.update(TEXT[0..1000]);
    crc.update(TEXT[1000..]);
    var adler = zipir.Adler32.init();
    adler.update(TEXT);
    try std.testing.expectEqual(crc.final(), zipir.Crc32.hash(TEXT));
    try std.testing.expectEqual(adler.final(), zipir.Adler32.hash(TEXT));
    inline for (.{ .gzip, .zlib }) |format| {
        const compressor = try allocator.create(zipir.Compressor(format));
        defer allocator.destroy(compressor);
        var stream: [TEXT.len]u8 = undefined;
        var sink: std.Io.Writer = .fixed(&stream);
        try compressor.init(&sink, .{});
        try compressor.writer.writeAll(TEXT);
        _ = try compressor.finish();
        const bytes = sink.buffered();
        if (format == .gzip) {
            try std.testing.expectEqual(crc.final(), std.mem.readInt(u32, bytes[bytes.len - 8 ..][0..4], .little));
        } else {
            try std.testing.expectEqual(adler.final(), std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .big));
        }
    }
}

test "[integration] - [package]: an object that holds every format works when linked, and brings no crash reporter along" {
    var compressed: [TEXT.len + 1024]u8 = undefined;
    var plain: [TEXT.len]u8 = undefined;
    inline for (.{ "gzip", "zlib", "deflate", "bgzf", "zstd", "lz4", "snappy" }) |format| {
        const Call = fn ([*]const u8, usize, [*]u8, usize) callconv(.c) usize;
        const compress = @extern(*const Call, .{ .name = "package_compress_" ++ format });
        const decompress = @extern(*const Call, .{ .name = "package_decompress_" ++ format });
        const len = compress(TEXT, TEXT.len, &compressed, compressed.len);
        try std.testing.expect(len > 0 and len < TEXT.len / 4);
        try std.testing.expectEqual(TEXT.len, decompress(&compressed, len, &plain, plain.len));
        try std.testing.expectEqualStrings(TEXT, &plain);
    }
    const object = @embedFile("package_object");
    try std.testing.expect(std.mem.indexOf(u8, object, "zipir: input and output overlap") != null);
    for ([_][]const u8{ "panic: ", "stack trace", "debug_info_section" }) |part| {
        try std.testing.expectEqual(null, std.mem.indexOf(u8, object, part));
    }
}
