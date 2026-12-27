//! What a program in another language links: every format, read and written in memory behind a C call, in an object
//! of its own.

const std = @import("std");
const zipir = @import("zipir");

fn Codec(comptime name: []const u8) type {
    const format = @field(zipir, name);
    return struct {
        var compressor: format.Compressor = undefined;
        var decompressor: format.Decompressor = undefined;
        var slices: if (@hasDecl(format, "SliceDecoder")) format.SliceDecoder else void = undefined;

        fn pack(input: []const u8, output: []u8) !usize {
            var sink: std.Io.Writer = .fixed(output);
            try compressor.init(&sink, .{});
            try compressor.writer.writeAll(input);
            _ = try compressor.finish();
            return sink.end;
        }

        fn unpack(input: []const u8, output: []u8) !usize {
            if (@TypeOf(slices) != void) _ = try slices.decode(input, output);
            var source: std.Io.Reader = .fixed(input);
            decompressor.init(&source, .{});
            return decompressor.reader.readSliceShort(output);
        }

        fn compress(input: [*]const u8, len: usize, output: [*]u8, room: usize) callconv(.c) usize {
            return pack(input[0..len], output[0..room]) catch 0;
        }

        fn decompress(input: [*]const u8, len: usize, output: [*]u8, room: usize) callconv(.c) usize {
            return unpack(input[0..len], output[0..room]) catch 0;
        }
    };
}

comptime {
    for (.{ "gzip", "zlib", "deflate", "bgzf", "zstd", "lz4", "snappy" }) |name| {
        @export(&Codec(name).compress, .{ .name = "package_compress_" ++ name });
        @export(&Codec(name).decompress, .{ .name = "package_decompress_" ++ name });
    }
}
