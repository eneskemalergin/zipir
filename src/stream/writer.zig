//! The `std.Io.Writer` the gzip, zlib, and raw DEFLATE compressors are. A `Framing` declares `Check`, `header`, and
//! `trailer`. `take` copies what a `drain` is given into the buffer until that is full, and returns how much it took.
//! `Splat` hands out the repeated pattern of a `drain`: as often as it is asked for, or one byte as runs of 4 KiB.
//! `SliceEncoder` makes a format's `Compressor` the counterpart of its `SliceDecoder`: `encode` writes `input` as one
//! stream into `output`, which must not overlap it (asserted), and returns the length. The bytes are the compressor's
//! for the same input and options, and a zstd frame records its size. `OutputTooSmall` means that the stream is longer
//! than `output`, which cannot happen from `compressBound(input.len)` on; `output` is unspecified after it, and past
//! the returned length.

const std = @import("std");
const encode = @import("../engine/encode.zig");
const codes = @import("../engine/codes.zig");
const copy = @import("../kernel/copy.zig");

const WINDOW = codes.WINDOW;

pub const Options = struct {
    preset: encode.Preset = .even,
};

pub fn take(w: *std.Io.Writer, data: []const []const u8, splat: usize) usize {
    const start = w.end;
    for (data[0 .. data.len - 1]) |bytes| {
        if (!copyIn(w, bytes)) return w.end - start;
    }
    var parts: Splat = undefined;
    parts.init(data[data.len - 1], splat);
    while (parts.next()) |bytes| {
        if (!copyIn(w, bytes)) break;
    }
    return w.end - start;
}

pub const closed: std.Io.Writer = .{
    .vtable = &.{ .drain = std.Io.Writer.failingDrain, .sendFile = std.Io.Writer.failingSendFile, .flush = failingFlush, .rebase = std.Io.Writer.failingRebase },
    .buffer = &.{},
    .end = 0,
};

fn failingFlush(_: *std.Io.Writer) std.Io.Writer.Error!void {
    return error.WriteFailed;
}

pub fn each(self: anytype, comptime take_one: fn (@TypeOf(self), []const u8) std.Io.Writer.Error!void, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    for (data[0 .. data.len - 1]) |bytes| try take_one(self, bytes);
    var parts: Splat = undefined;
    parts.init(data[data.len - 1], splat);
    while (parts.next()) |bytes| try take_one(self, bytes);
    return std.Io.Writer.countSplat(data, splat);
}

const Splat = struct {
    pattern: []const u8,
    left: usize,
    run: [4096]u8 align(64),

    pub fn init(self: *Splat, pattern: []const u8, splat: usize) void {
        self.pattern = pattern;
        self.left = splat;
        if (pattern.len == 1) copy.fill(self.run[0..@min(splat, self.run.len)], pattern[0]);
    }

    pub fn next(self: *Splat) ?[]const u8 {
        if (self.left == 0) return null;
        const n = if (self.pattern.len == 1) @min(self.left, self.run.len) else 1;
        self.left -= n;
        return if (self.pattern.len == 1) self.run[0..n] else self.pattern;
    }
};

fn copyIn(w: *std.Io.Writer, bytes: []const u8) bool {
    const n = @min(bytes.len, w.buffer.len - w.end);
    @memcpy(w.buffer[w.end..][0..n], bytes[0..n]);
    w.end += n;
    return n == bytes.len;
}

pub fn SliceEncoder(comptime Stream: type) type {
    return struct {
        const Self = @This();

        compressor: Stream,

        pub fn encode(self: *Self, input: []const u8, output: []u8, options: Stream.CompressOptions) error{OutputTooSmall}!usize {
            std.debug.assert(copy.apart(input, output));
            var sink: std.Io.Writer = .fixed(output);
            self.write(&sink, input, options) catch return error.OutputTooSmall;
            return sink.end;
        }

        fn write(self: *Self, sink: *std.Io.Writer, input: []const u8, options: Stream.CompressOptions) std.Io.Writer.Error!void {
            try self.compressor.init(sink, options);
            if (@hasDecl(Stream, "pledge")) self.compressor.pledge(input.len);
            try self.compressor.writer.writeAll(input);
            _ = try self.compressor.finish();
        }
    };
}

pub fn Compressor(comptime Framing: type) type {
    return struct {
        const Self = @This();
        const Check = Framing.Check;
        pub const CompressOptions = Options;
        pub const CompressError = std.Io.Writer.Error;

        writer: std.Io.Writer,
        encoder: encode.Encoder,
        check: Check,

        const vtable: std.Io.Writer.VTable = .{
            .drain = drain,
            .flush = flush,
            .rebase = rebase,
        };

        pub fn init(self: *Self, output: *std.Io.Writer, options: CompressOptions) CompressError!void {
            self.close();
            self.encoder.begin(output, options.preset, false);
            self.check = Check.init();
            try Framing.header(output, options.preset);
            self.writer = .{ .vtable = &vtable, .buffer = self.encoder.windowSpace(), .end = 0 };
        }

        pub fn finish(self: *Self) CompressError!u64 {
            if (self.writer.vtable != &vtable) return error.WriteFailed;
            errdefer self.close();
            const w = &self.writer;
            if (w.end > WINDOW) try self.codeWindow();
            try self.encoder.codeWindow(Check, &self.check, w.end, 0, true, true, false);
            try self.encoder.finish();
            try Framing.trailer(self.encoder.out, &self.check, self.encoder.size);
            self.close();
            return self.encoder.size;
        }

        fn close(self: *Self) void {
            self.writer = closed;
        }

        fn parent(w: *std.Io.Writer) *Self {
            return @alignCast(@fieldParentPtr("writer", w));
        }

        fn codeWindow(self: *Self) CompressError!void {
            const w = &self.writer;
            std.debug.assert(w.end > WINDOW);
            const carried = w.end - WINDOW;
            try self.encoder.codeWindow(Check, &self.check, WINDOW, carried, false, false, false);
            w.buffer = self.encoder.windowSpace();
            w.end = carried;
        }

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) CompressError!usize {
            const self = parent(w);
            errdefer self.close();
            const consumed = take(w, data, splat);
            if (w.end > WINDOW) try self.codeWindow();
            return consumed;
        }

        fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) CompressError!void {
            const self = parent(w);
            if (w.buffer.len - w.end >= capacity) return;
            if (w.end <= WINDOW or w.end - WINDOW < preserve) return error.WriteFailed;
            errdefer self.close();
            try self.codeWindow();
            if (w.buffer.len - w.end < capacity) return error.WriteFailed;
        }

        fn flush(w: *std.Io.Writer) CompressError!void {
            const self = parent(w);
            errdefer self.close();
            if (w.end > WINDOW) try self.codeWindow();
            try self.encoder.codeWindow(Check, &self.check, w.end, 0, true, false, false);
            try self.encoder.fullFlush();
            w.buffer = self.encoder.windowSpace();
            w.end = 0;
        }
    };
}
