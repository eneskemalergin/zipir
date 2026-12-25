//! The zipir package root: the public API. `gzip` re-exports only gzip's public API; the header and trailer helpers
//! it shares with BGZF stay internal. `Crc32` (gzip's CRC-32) and `Adler32` (zlib's) are the checks the codecs use,
//! with their CPU-chosen kernels, exposed as `init`, `update`, and `final`, or `hash` for one buffer. `detect` names
//! the format that a reader's next bytes announce: it consumes none, and waits for no more than it needs. Raw DEFLATE
//! has no signature, so it is never named, and BGZF is gzip. zstd and LZ4 share their skippable frames, so `detect`
//! looks behind those that the reader's buffer holds whole, and names zstd when no frame of either format follows
//! there. The engines read the lanes of a vector as the bits of a little-endian word and count in 64 bits, so
//! zipir does not build for other CPUs.

const std = @import("std");
const builtin = @import("builtin");
const gzip_format = @import("format/gzip.zig");
const crc32 = @import("kernel/crc32.zig");
const adler32 = @import("kernel/adler32.zig");

comptime {
    if (builtin.cpu.arch.endian() == .big or @bitSizeOf(usize) != 64) @compileError("zipir needs a 64-bit, little-endian CPU");
}

pub const gzip = struct {
    pub const DecompressOptions = gzip_format.DecompressOptions;
    pub const DecompressError = gzip_format.DecompressError;
    pub const Decompressor = gzip_format.Decompressor;
    pub const SliceError = gzip_format.SliceError;
    pub const SliceDecoder = gzip_format.SliceDecoder;
    pub const CompressOptions = gzip_format.CompressOptions;
    pub const CompressError = gzip_format.CompressError;
    pub const Compressor = gzip_format.Compressor;
    pub const SliceEncoder = gzip_format.SliceEncoder;
    pub const compressBound = gzip_format.compressBound;
};
pub const zlib = @import("format/zlib.zig");
pub const deflate = @import("format/deflate.zig");
pub const bgzf = @import("format/bgzf.zig");
pub const tar = @import("archive/tar.zig");
pub const zstd = @import("format/zstd.zig");
pub const lz4 = @import("format/lz4.zig");
pub const snappy = @import("format/snappy.zig");
pub const Format = enum { gzip, zlib, deflate, zstd, lz4, snappy };

pub const Crc32 = struct {
    check: crc32.Crc32 = .{},

    pub fn init() Crc32 {
        return .{};
    }

    pub fn update(self: *Crc32, bytes: []const u8) void {
        self.check.update(bytes);
    }

    pub fn final(self: Crc32) u32 {
        return self.check.final();
    }

    pub fn hash(bytes: []const u8) u32 {
        return crc32.Crc32.hash(bytes);
    }
};

pub const Adler32 = struct {
    check: adler32.Adler32 = .{},

    pub fn init() Adler32 {
        return .{};
    }

    pub fn update(self: *Adler32, bytes: []const u8) void {
        self.check.update(bytes);
    }

    pub fn final(self: Adler32) u32 {
        return self.check.final();
    }

    pub fn hash(bytes: []const u8) u32 {
        return adler32.Adler32.hash(bytes);
    }
};

pub const Preset = @import("engine/encode.zig").Preset;

pub fn Decompressor(comptime format: Format) type {
    return switch (format) {
        .gzip => gzip.Decompressor,
        .zlib => zlib.Decompressor,
        .deflate => deflate.Decompressor,
        .zstd => zstd.Decompressor,
        .lz4 => lz4.Decompressor,
        .snappy => snappy.Decompressor,
    };
}

pub fn detect(reader: *std.Io.Reader) error{ReadFailed}!?Format {
    const head = try lookAhead(reader, 0, 2) orelse return null;
    if (head[0] == 0x1f and head[1] == 0x8b) return .gzip;
    if (head[0] & 0x0f == 8 and head[0] >> 4 <= 7 and std.mem.readInt(u16, head, .big) % 31 == 0) return .zlib;
    var at: usize = 0;
    while (try lookAhead(reader, at, 4)) |magic| {
        switch (std.mem.readInt(u32, magic, .little)) {
            0xFD2FB528 => return .zstd,
            0x184D2204 => return .lz4,
            0x000006FF => return .snappy,
            0x184D2A50...0x184D2A5F => {},
            else => break,
        }
        const skipped = try lookAhead(reader, at + 4, 4) orelse return .zstd;
        at +|= 8 +| @as(usize, std.mem.readInt(u32, skipped, .little));
    }
    return if (at == 0) null else .zstd;
}

fn lookAhead(reader: *std.Io.Reader, at: usize, comptime n: usize) error{ReadFailed}!?*const [n]u8 {
    if (at > reader.buffer.len or reader.buffer.len - at < n) return null;
    const bytes = reader.peek(at + n) catch |err| switch (err) {
        error.EndOfStream => return null,
        error.ReadFailed => return error.ReadFailed,
    };
    return bytes[at..][0..n];
}

pub fn Compressor(comptime format: Format) type {
    return switch (format) {
        .gzip => gzip.Compressor,
        .zlib => zlib.Compressor,
        .deflate => deflate.Compressor,
        .zstd => zstd.Compressor,
        .lz4 => lz4.Compressor,
        .snappy => snappy.Compressor,
    };
}

pub const version: std.SemanticVersion = .{
    .major = 0,
    .minor = 5,
    .patch = 3,
};

test {
    _ = @import("kernel/crc32c.zig");
    _ = @import("kernel/shuffle.zig");
    _ = gzip_format;
    _ = zlib;
    _ = deflate;
    _ = bgzf;
    _ = tar;
    _ = zstd;
    _ = lz4;
    _ = snappy;
}
