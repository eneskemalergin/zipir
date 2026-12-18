//! Shared argv parsing and file handling for the comparison adapters.
//! A record file (compress-records, decompress-records) holds items, each a u32 little-endian length and its
//! bytes. Items reads it one item at a time into one buffer, which grows to the longest; an item stays valid until the
//! next, and one cut short is error.BadRecord.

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

pub const Items = struct {
    file: std.Io.File.Reader,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File) !Items {
        return .{ .file = file.readerStreaming(io, try gpa.alloc(u8, IO_BUFFER_LEN)), .gpa = gpa };
    }

    pub fn deinit(items: *Items) void {
        items.gpa.free(items.file.interface.buffer);
    }

    pub fn next(items: *Items) !?[]const u8 {
        const in = &items.file.interface;
        const held = in.peekGreedy(4) catch |err|
            return if (err == error.EndOfStream and in.bufferedLen() == 0) null else cutShort(err);
        const len = std.mem.readInt(u32, held[0..4], .little);
        in.toss(4);
        if (len > in.buffer.len) try items.grow(len);
        return in.take(len) catch |err| cutShort(err);
    }

    fn grow(items: *Items, len: usize) !void {
        const in = &items.file.interface;
        const held = in.buffered();
        const longer = try items.gpa.alloc(u8, len);
        @memcpy(longer[0..held.len], held);
        items.gpa.free(in.buffer);
        in.buffer = longer;
        in.seek = 0;
        in.end = held.len;
    }

    fn cutShort(err: std.Io.Reader.Error) error{ BadRecord, ReadFailed } {
        return if (err == error.EndOfStream) error.BadRecord else error.ReadFailed;
    }
};

pub fn writeItem(w: *std.Io.Writer, item: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(item.len), .little);
    try w.writeAll(&len);
    try w.writeAll(item);
}
