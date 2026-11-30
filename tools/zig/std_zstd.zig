//! Streaming decompression adapter for `std.compress.zstd` (decoder only). The window buffer is the
//! standard library's default window plus one block. Content checksums are not verified, because the
//! standard library does not implement the check.

const std = @import("std");
const builtin = @import("builtin");
const adapter = @import("adapter");

const zstd = std.compress.zstd;
const Io = std.Io;

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    const request = adapter.parse(&it) catch return usage();

    switch (request) {
        .version => {
            var buf: [64]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &buf);
            try stdout.interface.print("std-zstd {s}\n", .{builtin.zig_version_string});
            try stdout.interface.flush();
        },
        .compress => return usage(),
        .decompress => |paths| try decompressPath(io, paths),
    }
}

fn usage() error{InvalidArguments} {
    std.debug.print(
        \\usage: std-zstd --version
        \\       std-zstd decompress IN OUT
        \\
    , .{});
    return error.InvalidArguments;
}

fn decompressPath(io: Io, paths: adapter.Paths) !void {
    const in_file = try adapter.openIn(io, paths.in_path);
    defer adapter.closeIfOwned(io, in_file, paths.in_path);
    var in_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var in_reader = in_file.readerStreaming(io, &in_buf);

    const out_file = try adapter.openOut(io, paths.out_path);
    defer adapter.closeIfOwned(io, out_file, paths.out_path);
    var out_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    const window = try std.heap.page_allocator.alloc(u8, zstd.default_window_len + zstd.block_size_max);
    defer std.heap.page_allocator.free(window);
    var decoder: zstd.Decompress = .init(&in_reader.interface, window, .{});
    _ = decoder.reader.streamRemaining(&out_writer.interface) catch |err| switch (err) {
        error.ReadFailed => return decoder.err orelse error.ReadFailed,
        else => |e| return e,
    };
    try out_writer.interface.flush();
}
