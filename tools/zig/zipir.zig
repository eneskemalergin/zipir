//! Streaming peer adapter for zipir's gzip, zlib, raw DEFLATE, BGZF, and zstd codecs. `--level N` names a preset by
//! the lane it is compared in (1, 5, or 9); BGZF splits as the CLI does (whole blocks for binary input, lines for
//! text).
//! In records mode one compressor or decompressor serves every item, initialized again for each, as a program
//! handling many small arrays does; BGZF has no records mode.

const std = @import("std");
const build_options = @import("build_options");
const adapter = @import("adapter");
const zipir = @import("zipir");

const Io = std.Io;

const BGZF = std.mem.eql(u8, build_options.format, "bgzf");
const FORMAT: zipir.Format = blk: {
    if (std.mem.eql(u8, build_options.format, "gzip") or BGZF) break :blk .gzip;
    if (std.mem.eql(u8, build_options.format, "zlib")) break :blk .zlib;
    if (std.mem.eql(u8, build_options.format, "deflate")) break :blk .deflate;
    if (std.mem.eql(u8, build_options.format, "zstd")) break :blk .zstd;
    @compileError("unsupported zipir adapter format");
};
const NAME = "zipir-" ++ build_options.format;

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    const request = adapter.parse(&it) catch return usage();

    switch (request) {
        .version => try printVersion(io),
        .compress => |paths| if (BGZF) try compressBgzf(io, paths) else try compressPath(FORMAT, io, paths),
        .decompress => |paths| if (BGZF) try decompressBgzf(io, paths) else try decompressPath(FORMAT, io, paths),
        .compress_records => |paths| if (BGZF) return usage() else try compressRecords(FORMAT, io, paths),
        .decompress_records => |paths| if (BGZF) return usage() else try decompressRecords(FORMAT, io, paths),
    }
}

fn printVersion(io: Io) !void {
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.print("{s} {d}.{d}.{d}\n", .{
        NAME,
        zipir.version.major,
        zipir.version.minor,
        zipir.version.patch,
    });
    try stdout.interface.flush();
}

fn usage() error{InvalidArguments} {
    std.debug.print(
        \\usage: {0s} --version
        \\       {0s} compress --level N IN OUT
        \\       {0s} decompress IN OUT
        \\       {0s} compress-records --level N IN OUT
        \\       {0s} decompress-records IN OUT
        \\
    , .{NAME});
    return error.InvalidArguments;
}

fn compressPath(comptime codec_format: zipir.Format, io: Io, paths: adapter.Paths) !void {
    const preset = std.enums.fromInt(zipir.Preset, paths.level) orelse
        return error.InvalidArguments;
    const compressor = try std.heap.page_allocator.create(zipir.Compressor(codec_format));
    defer std.heap.page_allocator.destroy(compressor);

    const in_file = try adapter.openIn(io, paths.in_path);
    defer adapter.closeIfOwned(io, in_file, paths.in_path);
    var in_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var in_reader = in_file.readerStreaming(io, &in_buf);

    const out_file = try adapter.openOut(io, paths.out_path);
    defer adapter.closeIfOwned(io, out_file, paths.out_path);
    var out_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    try compressor.init(&out_writer.interface, .{ .preset = preset });
    _ = try in_reader.interface.streamRemaining(&compressor.writer);
    _ = try compressor.finish();
    try out_writer.interface.flush();
}

fn decompressPath(comptime codec_format: zipir.Format, io: Io, paths: adapter.Paths) !void {
    const decoder = try std.heap.page_allocator.create(zipir.Decompressor(codec_format));
    defer std.heap.page_allocator.destroy(decoder);

    const in_file = try adapter.openIn(io, paths.in_path);
    defer adapter.closeIfOwned(io, in_file, paths.in_path);
    var in_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var in_reader = in_file.readerStreaming(io, &in_buf);

    const out_file = try adapter.openOut(io, paths.out_path);
    defer adapter.closeIfOwned(io, out_file, paths.out_path);
    var out_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    decoder.init(&in_reader.interface, .{});
    _ = decoder.reader.streamRemaining(&out_writer.interface) catch |err| return switch (err) {
        error.ReadFailed => decoder.err.?,
        error.WriteFailed => error.WriteFailed,
    };
    try out_writer.interface.flush();
}

fn compressBgzf(io: Io, paths: adapter.Paths) !void {
    const preset = std.enums.fromInt(zipir.Preset, paths.level) orelse
        return error.InvalidArguments;
    const compressor = try std.heap.page_allocator.create(zipir.bgzf.Compressor);
    defer std.heap.page_allocator.destroy(compressor);

    const in_file = try adapter.openIn(io, paths.in_path);
    defer adapter.closeIfOwned(io, in_file, paths.in_path);
    var in_buf: [zipir.bgzf.MAX_BLOCK]u8 = undefined;
    var in_reader = in_file.readerStreaming(io, &in_buf);
    const head = in_reader.interface.peekGreedy(in_buf.len) catch |err| switch (err) {
        error.EndOfStream => in_reader.interface.buffered(),
        error.ReadFailed => return err,
    };
    const split: zipir.bgzf.Split = if (std.mem.findScalar(u8, head, 0) != null) .fill else .lines;

    const out_file = try adapter.openOut(io, paths.out_path);
    defer adapter.closeIfOwned(io, out_file, paths.out_path);
    var out_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    try compressor.init(&out_writer.interface, .{ .preset = preset, .split = split });
    _ = in_reader.interface.streamRemaining(&compressor.writer) catch |err| return compressor.err orelse err;
    _ = compressor.finish() catch |err| return compressor.err orelse err;
    try out_writer.interface.flush();
}

fn decompressBgzf(io: Io, paths: adapter.Paths) !void {
    const decoder = try std.heap.page_allocator.create(zipir.bgzf.Decompressor);
    defer std.heap.page_allocator.destroy(decoder);

    const in_file = try adapter.openIn(io, paths.in_path);
    defer adapter.closeIfOwned(io, in_file, paths.in_path);
    var in_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var in_reader = in_file.readerStreaming(io, &in_buf);

    const out_file = try adapter.openOut(io, paths.out_path);
    defer adapter.closeIfOwned(io, out_file, paths.out_path);
    var out_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    decoder.init(&in_reader.interface, .{});
    _ = decoder.reader.streamRemaining(&out_writer.interface) catch |err| return switch (err) {
        error.ReadFailed => decoder.err.?,
        error.WriteFailed => error.WriteFailed,
    };
    try out_writer.interface.flush();
}

fn compressRecords(comptime codec_format: zipir.Format, io: Io, paths: adapter.Paths) !void {
    const preset = std.enums.fromInt(zipir.Preset, paths.level) orelse
        return error.InvalidArguments;
    const gpa = std.heap.page_allocator;
    const data = try adapter.readAll(io, paths.in_path);
    defer gpa.free(data);
    const compressor = try gpa.create(zipir.Compressor(codec_format));
    defer gpa.destroy(compressor);

    const out_file = try adapter.openOut(io, paths.out_path);
    defer adapter.closeIfOwned(io, out_file, paths.out_path);
    var out_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    var item_out: std.Io.Writer.Allocating = .init(gpa);
    defer item_out.deinit();
    var at: usize = 0;
    var index: usize = 0;
    while (adapter.nextItem(data, &at) catch |err| return report(index, err)) |item| : (index += 1) {
        item_out.clearRetainingCapacity();
        compressor.init(&item_out.writer, .{ .preset = preset }) catch |err| return report(index, err);
        compressor.writer.writeAll(item) catch |err| return report(index, err);
        _ = compressor.finish() catch |err| return report(index, err);
        try adapter.writeItem(&out_writer.interface, item_out.written());
    }
    try out_writer.interface.flush();
}

fn decompressRecords(comptime codec_format: zipir.Format, io: Io, paths: adapter.Paths) !void {
    const gpa = std.heap.page_allocator;
    const data = try adapter.readAll(io, paths.in_path);
    defer gpa.free(data);
    const decoder = try gpa.create(zipir.Decompressor(codec_format));
    defer gpa.destroy(decoder);

    const out_file = try adapter.openOut(io, paths.out_path);
    defer adapter.closeIfOwned(io, out_file, paths.out_path);
    var out_buf: [adapter.IO_BUFFER_LEN]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    var item_out: std.Io.Writer.Allocating = .init(gpa);
    defer item_out.deinit();
    var at: usize = 0;
    var index: usize = 0;
    while (adapter.nextItem(data, &at) catch |err| return report(index, err)) |item| : (index += 1) {
        item_out.clearRetainingCapacity();
        var source = std.Io.Reader.fixed(item);
        decoder.init(&source, .{});
        _ = decoder.reader.streamRemaining(&item_out.writer) catch |err| return report(index, switch (err) {
            error.ReadFailed => decoder.err.?,
            error.WriteFailed => error.WriteFailed,
        });
        try adapter.writeItem(&out_writer.interface, item_out.written());
    }
    try out_writer.interface.flush();
}

fn report(index: usize, err: anyerror) anyerror {
    std.debug.print("{s}: item {d}: {s}\n", .{ NAME, index, @errorName(err) });
    return err;
}
