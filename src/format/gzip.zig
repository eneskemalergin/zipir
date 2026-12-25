//! gzip (RFC 1952). `Decompressor` reads concatenated members and checks each CRC-32 and ISIZE (empty input is
//! `Truncated`); `max_header_bytes` bounds each member's header after the fixed ten bytes. `SliceDecoder.decode` does
//! the same for all members of `input`, with headers of any length, into `output`, which is also the history and must
//! not overlap `input` (asserted); a match reaches only its own member. `Compressor` writes one member. `init` sets
//! reader and writer up in place and assumes the workspace stays at that address while `reader` or `writer` is used. On
//! `ReadFailed`, `err` holds the reason; after the end, the input stands just after the last member. The output depends
//! only on the bytes written, and a contiguous request of up to 32 KiB always fits; `writer.flush()` is a full flush;
//! `finish` writes the final block and the trailer and returns the plain byte count. A member of `len` plain bytes
//! takes at most `compressBound(len)` at any preset and write sizes, if `flush` is not used; the bound stops at the
//! largest `usize`. ISIZE is checked before CRC-32 (GNU gzip reports a bad CRC-32 first). The header and trailer
//! helpers are shared with BGZF.

const std = @import("std");
const decode = @import("../engine/decode.zig");
const encode = @import("../engine/encode.zig");
const crc = @import("../kernel/crc32.zig");
const stream_reader = @import("../stream/reader.zig");
const stream_writer = @import("../stream/writer.zig");

pub const DecompressOptions = struct {
    max_output_bytes: u64 = std.math.maxInt(u64),
    trailing_data: stream_reader.TrailingData = .reject,
    max_header_bytes: u64 = 1 << 20,
};

pub const DecompressError = decode.DecodeError || stream_reader.Error || error{
    BadHeader,
    UnsupportedMethod,
    ReservedFlag,
    HeaderCrcMismatch,
    HeaderTooLong,
    IsizeMismatch,
    CrcMismatch,
    TrailingData,
};

pub const SliceError = decode.DataError || error{
    BadHeader,
    UnsupportedMethod,
    ReservedFlag,
    HeaderCrcMismatch,
    IsizeMismatch,
    CrcMismatch,
    TrailingData,
};

pub const Decompressor = stream_reader.Decompressor(DecompressFraming);

pub const SliceDecoder = stream_reader.SliceDecoder(DecompressFraming);

pub const CompressOptions = stream_writer.Options;

pub const CompressError = std.Io.Writer.Error;

pub const Compressor = stream_writer.Compressor(CompressFraming);

pub const SliceEncoder = stream_writer.SliceEncoder(Compressor);

pub fn compressBound(len: usize) usize {
    return encode.streamBound(len) +| (10 + 8);
}

comptime {
    std.debug.assert(@sizeOf(Compressor) == 428624);
    std.debug.assert(@sizeOf(Decompressor) == 175296);
    std.debug.assert(@sizeOf(SliceDecoder) == 10980);
}

const format = @This();

const DecompressFraming = struct {
    pub const Check = crc.Crc32;
    pub const DecompressOptions = format.DecompressOptions;
    pub const DecompressError = format.DecompressError;
    pub const SliceError = format.SliceError;
    pub const slice_options: format.DecompressOptions = .{ .max_header_bytes = std.math.maxInt(u64) };
    pub const min_input_buffer = 16;

    options: format.DecompressOptions,
    members: u64 = 0,

    pub fn init(options: format.DecompressOptions) DecompressFraming {
        return .{ .options = options };
    }

    pub fn header(self: *DecompressFraming, br: *decode.BitReader) format.DecompressError!bool {
        _ = try br.refill(2);
        if (br.src.len == 0 and self.members != 0) return false;
        if (br.src.len < 2 or br.src[0] != 0x1f or br.src[1] != 0x8b) {
            if (self.members != 0) {
                if (self.options.trailing_data == .leave) return false;
                return error.TrailingData;
            }
            if (br.src.len < 2) return error.Truncated;
            return error.BadHeader;
        }
        try readHeader(br, void, {}, self.options.max_header_bytes);
        self.members += 1;
        return true;
    }

    pub fn trailer(_: *DecompressFraming, br: *decode.BitReader, check: *Check, size: u64) format.DecompressError!void {
        try readTrailer(br, check.final(), size);
    }
};

const CompressFraming = struct {
    pub const Check = crc.Crc32;

    pub fn header(output: *std.Io.Writer, _: encode.Preset) std.Io.Writer.Error!void {
        return writeHeader(output, "");
    }

    pub fn trailer(output: *std.Io.Writer, check: *Check, size: u64) std.Io.Writer.Error!void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], check.final(), .little);
        std.mem.writeInt(u32, bytes[4..8], @truncate(size), .little);
        return output.writeAll(&bytes);
    }
};

pub fn readHeader(br: *decode.BitReader, comptime Visitor: type, visitor: if (Visitor == void) void else *Visitor, limit: u64) !void {
    const header = try br.getBytes(10);
    if (header[0] != 0x1f or header[1] != 0x8b) return error.BadHeader;
    if (header[2] != 8) return error.UnsupportedMethod;
    const flags = header[3];
    if (flags & 0xe0 != 0) return error.ReservedFlag;
    var checksum = crc.Crc32.init();
    checksum.update(header);
    var optional: u64 = 0;
    if (flags & 4 != 0) {
        optional = 2;
        if (optional > limit) return error.HeaderTooLong;
        const size_bytes = try br.getBytes(2);
        const size = std.mem.readInt(u16, size_bytes[0..2], .little);
        checksum.update(size_bytes);
        optional += size;
        if (optional > limit) return error.HeaderTooLong;
        if (Visitor == void) {
            var left: usize = size;
            while (left != 0) {
                if (br.i == br.src.len and !try br.refill(1)) return error.Truncated;
                const n = @min(left, br.src.len - br.i);
                checksum.update(try br.getBytes(n));
                left -= n;
            }
        } else try readSubfields(br, &checksum, size, Visitor, visitor);
    }
    for ([_]u8{ 8, 16 }) |flag| {
        if (flags & flag == 0) continue;
        while (true) {
            if (br.i == br.src.len and !try br.refill(1)) return error.Truncated;
            const remaining = br.src[br.i..];
            const zero = std.mem.findScalar(u8, remaining, 0);
            const n = if (zero) |end| end + 1 else remaining.len;
            optional += n;
            if (optional > limit) return error.HeaderTooLong;
            checksum.update(try br.getBytes(n));
            if (zero != null) break;
        }
    }
    if (flags & 2 != 0) {
        if (optional + 2 > limit) return error.HeaderTooLong;
        const expected: u16 = @truncate(checksum.final());
        const field = try br.getBytes(2);
        if (std.mem.readInt(u16, field[0..2], .little) != expected) return error.HeaderCrcMismatch;
    }
}

fn readSubfields(br: *decode.BitReader, checksum: *crc.Crc32, size: u16, comptime Visitor: type, visitor: *Visitor) !void {
    var left: usize = size;
    while (left != 0) {
        if (left < 4) return error.BadHeader;
        const head = try br.getBytes(4);
        checksum.update(head);
        const id: [2]u8 = head[0..2].*;
        const len = std.mem.readInt(u16, head[2..4], .little);
        left -= 4;
        if (len > left) return error.BadHeader;
        if (len == 0) try visitor.subfield(id, 0, 0, &.{});
        var offset: u16 = 0;
        while (offset < len) {
            if (br.i == br.src.len and !try br.refill(1)) return error.Truncated;
            const n: u16 = @intCast(@min(len - offset, br.src.len - br.i));
            const bytes = try br.getBytes(n);
            checksum.update(bytes);
            try visitor.subfield(id, len, offset, bytes);
            offset += n;
        }
        left -= len;
    }
}

pub fn writeHeader(writer: *std.Io.Writer, extra: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(extra.len <= std.math.maxInt(u16));
    var header = [12]u8{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff, 0, 0 };
    if (extra.len == 0) return writer.writeAll(header[0..10]);
    header[3] = 4;
    std.mem.writeInt(u16, header[10..12], @intCast(extra.len), .little);
    try writer.writeAll(&header);
    try writer.writeAll(extra);
}

pub fn readTrailer(br: *decode.BitReader, crc_value: u32, size: u64) DecompressError!void {
    const footer = try br.getBytes(8);
    if (std.mem.readInt(u32, footer[4..8], .little) != @as(u32, @truncate(size))) return error.IsizeMismatch;
    if (std.mem.readInt(u32, footer[0..4], .little) != crc_value) return error.CrcMismatch;
}

test "[edge] - [gzip]: a member over 4 GiB has its size modulo 2^32 in the trailer" {
    var input = std.Io.Reader.fixed("\x01\x02\x03\x04\x05\x00\x00\x00");
    var br: decode.BitReader = .{ .reader = &input };
    try readTrailer(&br, 0x0403_0201, (3 << 32) + 5);
}

test {
    _ = crc;
}
