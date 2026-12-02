//! Shared argv parsing and file handling for the comparison adapters.
//! A record file (compress-records, decompress-records) holds items, each a u32 little-endian length and its
//! bytes; it is read whole, since record sets are a few MiB, and an item cut short is error.BadRecord.

const std = @import("std");

pub const IO_BUFFER_LEN = 64 * 1024;

pub const Request = union(enum) {
    version,
    compress: Paths,
    decompress: Paths,
    compress_records: Paths,
    decompress_records: Paths,
};

pub const Paths = struct {
    level: u8,
    in_path: []const u8,
    out_path: []const u8,
};

pub fn parse(it: *std.process.Args.Iterator) error{InvalidArguments}!Request {
    const first = it.next() orelse return error.InvalidArguments;
    if (std.mem.eql(u8, first, "--version")) {
        if (it.next() != null) return error.InvalidArguments;
        return .version;
    }

    if (std.mem.eql(u8, first, "compress") or std.mem.eql(u8, first, "compress-records")) {
        const records = std.mem.eql(u8, first, "compress-records");
        const flag = it.next() orelse return error.InvalidArguments;
        if (!std.mem.eql(u8, flag, "--level")) return error.InvalidArguments;
        const level = try parseLevel(it.next() orelse return error.InvalidArguments);
        const in_path = it.next() orelse return error.InvalidArguments;
        const out_path = it.next() orelse return error.InvalidArguments;
        if (it.next() != null) return error.InvalidArguments;
        const paths: Paths = .{ .level = level, .in_path = in_path, .out_path = out_path };
        return if (records) .{ .compress_records = paths } else .{ .compress = paths };
    }

    if (std.mem.eql(u8, first, "decompress") or std.mem.eql(u8, first, "decompress-records")) {
        const records = std.mem.eql(u8, first, "decompress-records");
        const in_path = it.next() orelse return error.InvalidArguments;
        const out_path = it.next() orelse return error.InvalidArguments;
        if (it.next() != null) return error.InvalidArguments;
        const paths: Paths = .{ .level = 0, .in_path = in_path, .out_path = out_path };
        return if (records) .{ .decompress_records = paths } else .{ .decompress = paths };
    }

    return error.InvalidArguments;
}

fn parseLevel(text: []const u8) error{InvalidArguments}!u8 {
    const value = std.fmt.parseInt(u8, text, 10) catch return error.InvalidArguments;
    return value;
}

fn isDash(path: []const u8) bool {
    return std.mem.eql(u8, path, "-");
}

pub fn openIn(io: std.Io, path: []const u8) !std.Io.File {
    if (isDash(path)) return .stdin();
    if (std.fs.path.isAbsolute(path)) return std.Io.Dir.openFileAbsolute(io, path, .{});
    return std.Io.Dir.cwd().openFile(io, path, .{});
}

pub fn openOut(io: std.Io, path: []const u8) !std.Io.File {
    if (isDash(path)) return .stdout();
    if (std.fs.path.isAbsolute(path)) return std.Io.Dir.createFileAbsolute(io, path, .{});
    return std.Io.Dir.cwd().createFile(io, path, .{});
}

pub fn closeIfOwned(io: std.Io, file: std.Io.File, path: []const u8) void {
    if (!isDash(path)) file.close(io);
}

pub fn readAll(io: std.Io, path: []const u8) ![]u8 {
    const file = try openIn(io, path);
    defer closeIfOwned(io, file, path);
    var buf: [IO_BUFFER_LEN]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(std.heap.page_allocator, .unlimited);
}

pub fn nextItem(data: []const u8, at: *usize) !?[]const u8 {
    if (at.* == data.len) return null;
    if (data.len - at.* < 4) return error.BadRecord;
    const len = std.mem.readInt(u32, data[at.*..][0..4], .little);
    if (data.len - at.* - 4 < len) return error.BadRecord;
    defer at.* += 4 + len;
    return data[at.* + 4 ..][0..len];
}

pub fn writeItem(w: *std.Io.Writer, item: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(item.len), .little);
    try w.writeAll(&len);
    try w.writeAll(item);
}
