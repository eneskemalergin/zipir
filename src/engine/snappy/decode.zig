//! Decodes a raw Snappy block whole into `output`, which is also the history, and returns the plain length. The two
//! buffers may have any size and must not overlap (asserted in every build). Nothing outside them is read or written.
//! `output` past the returned length is unspecified, and so is all of it after an error. A declared length over
//! `output.len` is `OutputLimitExceeded` before anything else is looked at. Every other fault is reported where a
//! reader that goes byte by byte meets it: `BadHeader` for a declared length without end or over 32 bits, `Truncated`
//! when the input ends first, `BadOffset` for a distance of 0 or one that reaches before `output`,
//! `ContentSizeMismatch` when an element passes the declared length, and `TrailingData` for anything after it. A copy
//! may come from any distance. `decodeFrom` is the decoder that names the fault, and the only one for the shortest
//! blocks. The kernel's loop does the others and says only whether it did. `declaredSize` and `decodeFrom` also read a
//! block from `Pieces`: its `left` bytes come from a reader with a buffer of any size, whose own errors pass through.

const std = @import("std");
const copy = @import("../../kernel/copy.zig");
const loop = @import("../../kernel/snappy_loop.zig");

pub const Error = error{ Truncated, BadHeader, BadOffset, ContentSizeMismatch, TrailingData, OutputLimitExceeded };

const LOOP_FROM = 128;

pub fn block(input: []const u8, output: []u8) Error!usize {
    const header = try readHeader(input);
    if (header.size > output.len) return error.OutputLimitExceeded;
    copy.requireApart(input, output);
    const body = input[header.len..];
    if (header.size >= LOOP_FROM and loop.run(body, output, header.size)) return header.size;
    try exact(body, output[0..header.size]);
    return header.size;
}

const Header = struct { len: usize, size: u32 };

pub fn readHeader(input: []const u8) error{ Truncated, BadHeader }!Header {
    var source: Slice = .{ .bytes = input };
    const size = try declaredSize(&source);
    return .{ .len = source.at, .size = size };
}

pub inline fn declaredSize(source: anytype) !u32 {
    var size: u64 = 0;
    for (0..5) |i| {
        if (source.rest() == 0) return error.Truncated;
        const byte = (try source.take(1))[0];
        size |= @as(u64, byte & 0x7f) << @intCast(7 * i);
        if (byte < 0x80) return std.math.cast(u32, size) orelse error.BadHeader;
    }
    return error.BadHeader;
}

const Slice = struct {
    bytes: []const u8,
    at: usize = 0,

    inline fn rest(self: *const Slice) usize {
        return self.bytes.len - self.at;
    }

    inline fn take(self: *Slice, len: usize) error{}![]const u8 {
        defer self.at += len;
        return self.bytes[self.at..][0..len];
    }

    inline fn copyShort(self: *Slice, to: []u8, len: usize) bool {
        const from = self.bytes[self.at..];
        if (from.len < 16 or to.len < 16) return false;
        to[0..16].* = from[0..16].*;
        self.at += len;
        return true;
    }

    inline fn copy(self: *Slice, to: []u8, len: usize) error{}!void {
        loop.copyExact(to.ptr, self.bytes[self.at..].ptr, len);
        self.at += len;
    }
};

pub const Pieces = struct {
    input: *std.Io.Reader,
    left: usize,
    held: [4]u8 = undefined,

    fn rest(self: *const Pieces) usize {
        return self.left;
    }

    pub fn take(self: *Pieces, len: usize) std.Io.Reader.Error![]const u8 {
        self.left -= len;
        if (self.input.buffer.len >= self.held.len) return self.input.take(len);
        try self.input.readSliceAll(self.held[0..len]);
        return self.held[0..len];
    }

    inline fn copyShort(_: *Pieces, _: []u8, _: usize) bool {
        return false;
    }

    fn copy(self: *Pieces, to: []u8, len: usize) std.Io.Reader.Error!void {
        self.left -= len;
        try self.input.readSliceAll(to[0..len]);
    }
};

noinline fn exact(input: []const u8, output: []u8) Error!void {
    var source: Slice = .{ .bytes = input };
    return decodeFrom(&source, output);
}

pub inline fn decodeFrom(source: anytype, output: []u8) !void {
    var out: usize = 0;
    while (source.rest() != 0) {
        const room = output.len - out;
        if (room == 0) return error.TrailingData;
        const tag = (try source.take(1))[0];
        const upper: usize = tag >> 2;
        if (tag & 3 == 0) {
            if (upper < 16 and source.copyShort(output[out..], upper + 1)) {
                out += upper + 1;
                continue;
            }
            const extra = upper -| 59;
            if (source.rest() < extra) return error.Truncated;
            var len = upper + 1;
            if (extra > 0) {
                len = 1;
                for (try source.take(extra), 0..) |byte, i| len +|= @as(usize, byte) << @intCast(8 * i);
            }
            const have = source.rest();
            if (len > have and have <= room) return error.Truncated;
            if (len > room) return error.ContentSizeMismatch;
            try source.copy(output[out..], len);
            out += len;
            continue;
        }
        const size: usize = if (tag & 3 == 3) 4 else tag & 3;
        if (source.rest() < size) return error.Truncated;
        const bytes = try source.take(size);
        const offset: usize = switch (@as(u2, @truncate(tag))) {
            1 => @as(usize, tag >> 5) << 8 | bytes[0],
            2 => std.mem.readInt(u16, bytes[0..2], .little),
            else => std.mem.readInt(u32, bytes[0..4], .little),
        };
        const len = if (tag & 3 == 1) (upper & 7) + 4 else upper + 1;
        if (offset == 0 or offset > out) return error.BadOffset;
        if (len > room) return error.ContentSizeMismatch;
        const from = out - offset;
        if (len <= 16 and offset >= 16 and room >= 16) {
            output[out..][0..16].* = output[from..][0..16].*;
        } else if (offset >= len) {
            loop.copyExact(output[out..].ptr, output[from..].ptr, len);
        } else {
            for (0..len) |i| output[out + i] = output[from + i];
        }
        out += len;
    }
    if (out != output.len) return error.Truncated;
}

const Plain = struct {
    in: usize = 0,
    input: []const u8,
    out: usize = 0,
    output: []u8,

    fn decode(input: []const u8, output: []u8) Error!usize {
        var self: Plain = .{ .input = input, .output = output };
        var size: u64 = 0;
        for (0..5) |i| {
            const byte = try self.next();
            size |= @as(u64, byte & 127) << @intCast(7 * i);
            if (byte < 128) break;
        } else return error.BadHeader;
        if (size > std.math.maxInt(u32)) return error.BadHeader;
        if (size > output.len) return error.OutputLimitExceeded;
        self.output = output[0..@intCast(size)];
        while (self.in < input.len) {
            if (self.out == size) return error.TrailingData;
            try self.element();
        }
        return if (self.out == size) @intCast(size) else error.Truncated;
    }

    fn element(self: *Plain) Error!void {
        const tag = try self.next();
        if (tag & 3 == 0) {
            var len: usize = tag >> 2;
            if (len >= 60) len = try self.number(len - 59);
            for (0..len + 1) |_| {
                if (self.in == self.input.len) return error.Truncated;
                try self.put(self.input[self.in]);
                self.in += 1;
            }
            return;
        }
        const len: usize = if (tag & 3 == 1) (tag >> 2 & 7) + 4 else (tag >> 2) + 1;
        const offset = switch (tag & 3) {
            1 => @as(usize, tag >> 5) << 8 | try self.number(1),
            2 => try self.number(2),
            else => try self.number(4),
        };
        if (offset == 0 or offset > self.out) return error.BadOffset;
        for (0..len) |_| try self.put(self.output[self.out - offset]);
    }

    fn put(self: *Plain, byte: u8) Error!void {
        if (self.out == self.output.len) return error.ContentSizeMismatch;
        self.output[self.out] = byte;
        self.out += 1;
    }

    fn number(self: *Plain, len: usize) Error!usize {
        var value: usize = 0;
        for (0..len) |i| value |= @as(usize, try self.next()) << @intCast(8 * i);
        return value;
    }

    fn next(self: *Plain) Error!u8 {
        if (self.in == self.input.len) return error.Truncated;
        defer self.in += 1;
        return self.input[self.in];
    }
};

const Built = struct {
    bytes: [24 << 10]u8 = undefined,
    len: usize = 0,
    plain: usize = 0,

    const HEADER = 5;

    fn fill(self: *Built, random: std.Random, elements: usize) void {
        self.clear();
        const style = random.enumValue(enum { calm, wide, mixed });
        const literals = random.uintLessThan(u8, 4);
        const near = random.boolean();
        self.literal(random, 1 + random.uintLessThan(usize, 60));
        for (0..elements) |_| {
            if (self.len + 1000 > self.bytes.len or self.plain + 1300 > Fenced.ROOM) break;
            const with_literal = random.uintLessThan(u8, 5) <= literals;
            if (style == .calm) {
                if (with_literal) self.literal(random, 1 + random.uintLessThan(usize, 8));
                const far = self.plain - random.uintLessThan(usize, self.plain -| 20 + 1);
                self.copy(random, far, 4 + random.uintLessThan(usize, 5));
                continue;
            }
            const literal_len = 1 + switch (random.uintLessThan(u8, 32)) {
                0 => 60 + random.uintLessThan(usize, 400),
                1, 2 => 16 + random.uintLessThan(usize, 44),
                else => if (style == .wide) 32 + random.uintLessThan(usize, 28) else random.uintLessThan(usize, 16),
            };
            if (with_literal) self.literal(random, literal_len);
            const offset = 1 + random.uintLessThan(usize, if (near) @min(self.plain, 20) else self.plain);
            const len = 1 + random.uintLessThan(usize, if (style == .wide or random.boolean()) 64 else 12);
            const times = if (random.uintLessThan(u8, 16) == 0) 2 + random.uintLessThan(usize, 12) else 1;
            for (0..times) |_| self.copy(random, offset, if (times % 2 == 0) 64 else len);
        }
        if (random.boolean()) self.literal(random, 1 + random.uintLessThan(usize, 80));
    }

    fn clear(self: *Built) void {
        self.len = HEADER;
        self.plain = 0;
    }

    fn withHeader(self: *Built, size: usize) []u8 {
        var header: [HEADER]u8 = undefined;
        const len = writeHeader(&header, size);
        @memcpy(self.bytes[HEADER - len ..][0..len], header[0..len]);
        return self.bytes[HEADER - len .. self.len];
    }

    fn literal(self: *Built, random: std.Random, len: usize) void {
        const in_tag = len <= 60 and random.uintLessThan(u8, 16) != 0;
        const extra: usize = if (in_tag) 0 else 1 + random.uintLessThan(usize, 4);
        const wide = if (extra == 1 and len > 256) 2 else extra;
        self.bytes[self.len] = @intCast(if (wide == 0) len - 1 << 2 else 59 + wide << 2);
        for (0..wide) |i| self.bytes[self.len + 1 + i] = @truncate(len - 1 >> @intCast(8 * i));
        self.len += 1 + wide;
        random.bytes(self.bytes[self.len..][0..len]);
        self.len += len;
        self.plain += len;
    }

    fn copy(self: *Built, random: std.Random, offset: usize, len: usize) void {
        const short = len >= 4 and len < 12 and offset < 2048;
        self.copyAs(if (random.uintLessThan(u8, 32) == 0) 3 else if (short) 1 else 2, offset, len);
    }

    fn copyAs(self: *Built, kind: u8, offset: usize, len: usize) void {
        self.bytes[self.len] = @intCast(if (kind == 1) offset >> 8 << 5 | len - 4 << 2 | 1 else len - 1 << 2 | kind);
        const bytes: usize = if (kind == 3) 4 else kind;
        for (0..bytes) |i| self.bytes[self.len + 1 + i] = @truncate(offset >> @intCast(8 * i));
        self.len += 1 + bytes;
        self.plain += len;
    }
};

fn writeHeader(bytes: []u8, size: usize) usize {
    var left = size;
    var len: usize = 0;
    while (left >= 128) : (left >>= 7) {
        bytes[len] = @as(u8, @truncate(left)) | 128;
        len += 1;
    }
    bytes[len] = @intCast(left);
    return len + 1;
}

const Fenced = struct {
    pages: []align(std.heap.page_size_max) u8,

    const ROOM = 64 << 10;

    fn init() !Fenced {
        const pages = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), 3 * ROOM);
        inline for (.{ 0, 2 * ROOM }) |at| try std.process.protectMemory(fence(pages, at), .{});
        return .{ .pages = pages };
    }

    fn deinit(self: Fenced) void {
        inline for (.{ 0, 2 * ROOM }) |at| {
            std.process.protectMemory(fence(self.pages, at), .{ .read = true, .write = true }) catch unreachable;
        }
        std.heap.page_allocator.free(self.pages);
    }

    fn fence(pages: []align(std.heap.page_size_max) u8, comptime at: usize) []align(std.heap.page_size_min) u8 {
        return @alignCast(pages[at..][0..ROOM]);
    }

    fn slice(self: Fenced, len: usize, at_start: bool) []u8 {
        return self.pages[if (at_start) ROOM else 2 * ROOM - len..][0..len];
    }
};

fn expectBytes(expected: []const u8, actual: []const u8) !void {
    if (!std.mem.eql(u8, expected, actual)) return std.testing.expectEqualSlices(u8, expected, actual);
}

fn expectSame(input: []const u8, output: []u8) !void {
    var expected: [Fenced.ROOM]u8 = undefined;
    const wanted = Plain.decode(input, expected[0..output.len]);
    try std.testing.expectEqual(wanted, block(input, output));
    if (wanted) |size| try expectBytes(expected[0..size], output[0..size]) else |_| {}
    const header = readHeader(input) catch return;
    if (header.size > output.len) return;
    const body = input[header.len..];
    const plain = output[0..header.size];
    inline for (.{ loop.run, loop.decode, exact }) |decoder| {
        @memset(output, 0xa5);
        if (@TypeOf(decoder) == @TypeOf(exact)) {
            try std.testing.expectEqual(if (wanted) |_| {} else |fault| fault, exact(body, plain));
        } else {
            try std.testing.expectEqual(if (wanted) |_| true else |_| false, decoder(body, output, header.size));
        }
        if (wanted) |_| try expectBytes(expected[0..header.size], plain) else |_| {}
    }
}

test "[property] - [snappy block]: built and damaged blocks give a plain decoder's bytes or error, inside the buffers" {
    const inputs = try Fenced.init();
    defer inputs.deinit();
    const outputs = try Fenced.init();
    defer outputs.deinit();
    var random = std.Random.DefaultPrng.init(83);
    const r = random.random();
    var built: Built = .{};

    for (0..400) |round| {
        built.fill(r, if (round % 100 == 0) 4000 else if (round % 16 == 0) 200 else r.uintLessThan(usize, 40));
        const size = switch (r.uintLessThan(u8, 8)) {
            0 => built.plain - 1 - r.uintLessThan(usize, @min(built.plain, 200)),
            1 => built.plain + 1 + r.uintLessThan(usize, 200),
            else => built.plain,
        };
        const whole = built.withHeader(size);
        const given = switch (r.uintLessThan(u8, 8)) {
            0 => r.uintLessThan(usize, whole.len),
            1 => whole.len - r.uintLessThan(usize, @min(whole.len, 6)),
            else => whole.len,
        };
        const input = inputs.slice(given, r.boolean());
        @memcpy(input, whole[0..given]);
        if (r.uintLessThan(u8, 8) == 0 and given != 0) input[r.uintLessThan(usize, given)] = r.int(u8);
        const spare = switch (r.uintLessThan(u8, 4)) {
            0 => 256,
            1 => r.uintLessThan(usize, 256),
            else => 0,
        };
        try expectSame(input, outputs.slice(size + spare, r.boolean()));
    }
}

test "[property] - [snappy block]: a copy of any short offset and length is right close to the end of a block" {
    const outputs = try Fenced.init();
    defer outputs.deinit();
    var random = std.Random.DefaultPrng.init(84);
    const r = random.random();
    var built: Built = .{};
    for ([_]usize{ 1, 2, 3, 4, 5, 7, 8, 12, 15, 16, 17, 31, 32, 33, 60, 63, 64, 65, 127 }) |offset| {
        for (1..65) |len| {
            built.clear();
            built.literal(r, 128 + offset % 7);
            built.copy(r, offset, len);
            if (offset * len % 3 != 0) built.literal(r, 1 + offset * len % 90);
            try expectSame(built.withHeader(built.plain), outputs.slice(built.plain, false));
        }
    }
}

test "[property] - [snappy block]: a run of equal copies is right however long, also at the end of both buffers" {
    const inputs = try Fenced.init();
    defer inputs.deinit();
    const outputs = try Fenced.init();
    defer outputs.deinit();
    var random = std.Random.DefaultPrng.init(86);
    const r = random.random();
    var built: Built = .{};
    for ([_]usize{ 1, 3, 8, 13, 16, 20 }) |offset| {
        for ([_]usize{ 2, 3, 5, 90, 212, 214, 230, 600 }) |times| for ([_]usize{ 64, 63 }) |len| {
            built.clear();
            built.literal(r, 100);
            for (0..times) |_| built.copyAs(2, offset, len);
            const whole = built.withHeader(built.plain);
            const input = inputs.slice(whole.len, false);
            @memcpy(input, whole);
            for ([_]usize{ 0, 256 }) |spare| try expectSame(input, outputs.slice(built.plain + spare, false));
        };
    }
}

test "[property] - [snappy block]: nothing is written past the output, whatever ends the block or passes its length" {
    const outputs = try Fenced.init();
    defer outputs.deinit();
    var random = std.Random.DefaultPrng.init(88);
    const r = random.random();
    var built: Built = .{};
    const Pair = struct { usize, usize };
    const ends = [_][2]Pair{ .{ .{ 32, 32 }, .{ 60, 4 } }, .{ .{ 4, 60 }, .{ 60, 36 } }, .{ .{ 60, 64 }, .{ 0, 64 } } };
    for (ends) |pairs| {
        for (0..56) |round| {
            const after = 4 * round;
            built.clear();
            built.literal(r, 100);
            for (0..3 + round % 2) |_| for (pairs) |pair| {
                if (pair[0] > 0) built.literal(r, pair[0]);
                built.copyAs(2, 100, pair[1]);
            };
            if (after > 0) built.literal(r, after);
            try expectSame(built.withHeader(built.plain), outputs.slice(built.plain, false));
            for ([_]usize{ after / 2, after, after + 50 }) |cut| {
                const size = built.plain - cut;
                for ([_]usize{ 0, 130, 256 }) |spare| {
                    try expectSame(built.withHeader(size), outputs.slice(size + spare, false));
                }
            }
        }
    }
    for ([_][3]usize{ .{ 0, 1, 390 }, .{ 3, 100, 390 }, .{ 250, 8, 430 } }) |case| {
        const copies, const offset, const passed = case;
        built.clear();
        built.literal(r, 400);
        for (0..copies) |_| built.copyAs(2, offset, 64);
        if (copies > 0) built.literal(r, 400);
        const size = built.plain - passed;
        for ([_]usize{ 0, 256 }) |spare| {
            try expectSame(built.withHeader(size), outputs.slice(size + spare, false));
        }
    }
}

test "[property] - [snappy block]: an input of any length around a window is read to its last byte and not past it" {
    const inputs = try Fenced.init();
    defer inputs.deinit();
    const outputs = try Fenced.init();
    defer outputs.deinit();
    var random = std.Random.DefaultPrng.init(90);
    const r = random.random();
    var built: Built = .{};
    for (440..700) |len| {
        built.clear();
        built.literal(r, 100);
        const end = built.len + len;
        while (built.len + 130 < end) {
            built.copyAs(2, 1 + r.uintLessThan(usize, 100), 1 + r.uintLessThan(usize, 64));
            built.literal(r, 1 + r.uintLessThan(usize, 60));
        }
        built.copyAs(2, 100, 8);
        built.literal(r, @min(end - built.len, 60));
        const whole = built.withHeader(built.plain);
        const input = inputs.slice(whole.len, false);
        @memcpy(input, whole);
        try expectSame(input, outputs.slice(built.plain, false));
    }
    built.clear();
    built.literal(r, 100);
    built.copyAs(2, 100, 8);
    built.literal(r, 3000);
    const whole = built.withHeader(built.plain);
    const input = inputs.slice(1500, false);
    @memcpy(input, whole[0..1500]);
    try expectSame(input, outputs.slice(built.plain, false));
}

test "[edge] - [snappy block]: a four-byte offset starts no run, and a zero offset is refused in every form" {
    var output: [800]u8 = undefined;
    var random = std.Random.DefaultPrng.init(87);
    var built: Built = .{};
    for ([_][]const u8{
        "\xff\x08\x00\x00\x00",
        "\xff\x65\x00\x00\x00",
        "\xff\x08\x00\x00",
        "\xff",
        "\xff\x00\x00\x00\x00",
        "\xfe\x00\x00",
        "\x01\x00\x01\x00\x00",
    }) |element| {
        built.clear();
        built.literal(random.random(), 400);
        built.copyAs(2, 50, 64);
        @memcpy(built.bytes[built.len..][0..element.len], element);
        built.len += element.len;
        @memset(built.bytes[built.len..][0..8], 0);
        try expectSame(built.withHeader(400 + 64 + 64), &output);
        try expectSame(built.withHeader(400 + 64 + 1), &output);
        built.len += 8;
        try expectSame(built.withHeader(400 + 64 + 64 + 4), &output);
    }
}

test "[edge] - [snappy block]: a copy may come from more than 64 KiB back, also for the last bytes" {
    const far = 70_000;
    const plain = try std.testing.allocator.alloc(u8, far + 400);
    defer std.testing.allocator.free(plain);
    const input = try std.testing.allocator.alloc(u8, far + 400);
    defer std.testing.allocator.free(input);
    const output = try std.testing.allocator.alloc(u8, plain.len);
    defer std.testing.allocator.free(output);
    var random = std.Random.DefaultPrng.init(85);
    random.random().bytes(plain[0..far]);
    var len = writeHeader(input, plain.len);
    input[len..][0..4].* = "\xf8\x6f\x11\x01".*;
    @memcpy(input[len + 4 ..][0..far], plain[0..far]);
    len += 4 + far;
    var at: usize = far;
    while (at < plain.len) : (at += 40) {
        input[len..][0..5].* = "\x9f\x70\x11\x01\x00".*;
        len += 5;
        @memcpy(plain[at..][0..40], plain[at - far ..][0..40]);
    }
    try std.testing.expectEqual(plain.len, try block(input[0..len], output));
    try expectBytes(plain, output);
    input[len - 4] = 0xff;
    try std.testing.expectEqual(plain.len, try block(input[0..len], output));
    input[len - 2] = 2;
    try std.testing.expectError(error.BadOffset, block(input[0..len], output));
}

test "[failure] - [snappy block]: each fault has its error, and what no encoder writes is accepted" {
    const Case = struct { input: []const u8, room: usize = 64, result: Error!usize };
    for ([_]Case{
        .{ .input = "", .result = error.Truncated },
        .{ .input = "\x00", .result = 0 },
        .{ .input = "\x00", .room = 0, .result = 0 },
        .{ .input = "\x00\x00a", .result = error.TrailingData },
        .{ .input = "\x05\x10hello", .result = 5 },
        .{ .input = "\x05\x10hello", .room = 4, .result = error.OutputLimitExceeded },
        .{ .input = "\x05", .room = 4, .result = error.OutputLimitExceeded },
        .{ .input = "\x85\x00\x10hello", .result = 5 },
        .{ .input = "\x85\x80\x80\x80\x00\x10hello", .result = 5 },
        .{ .input = "\x85\x80\x80\x80\x10\x10hello", .result = error.BadHeader },
        .{ .input = "\xff\xff\xff\xff\xff\xff", .result = error.BadHeader },
        .{ .input = "\xff\xff\xff\xff\xff", .result = error.BadHeader },
        .{ .input = "\xff\xff\xff\xff", .result = error.Truncated },
        .{ .input = "\xff\xff\xff\xff\x0f\x10hello", .result = error.OutputLimitExceeded },
        .{ .input = "\x05\xf0\x04hello", .result = 5 },
        .{ .input = "\x05\xfc\x04\x00\x00\x00hello", .result = 5 },
        .{ .input = "\x05\xfc\x04\x00\x00", .result = error.Truncated },
        .{ .input = "\x05\x0cabcd\x02\x04\x00", .result = 5 },
        .{ .input = "\x14\x0cabcd\x09\x04\x12\x04\x00\x13\x04\x00\x00\x00", .result = 20 },
        .{ .input = "\x06\x10hello", .result = error.Truncated },
        .{ .input = "\x04\x10hello", .result = error.ContentSizeMismatch },
        .{ .input = "\x05\x10hell", .result = error.Truncated },
        .{ .input = "\x04\x10hell", .result = error.Truncated },
        .{ .input = "\x03\x10hell", .result = error.ContentSizeMismatch },
        .{ .input = "\x05\x10hello\x00x", .result = error.TrailingData },
        .{ .input = "\x05\x10hello\x01", .result = error.TrailingData },
        .{ .input = "\x09\x10hello\x01\x00", .result = error.BadOffset },
        .{ .input = "\x09\x10hello\x01\x06", .result = error.BadOffset },
        .{ .input = "\x09\x10hello\x01", .result = error.Truncated },
        .{ .input = "\x09\x10hello\x0e\x01", .result = error.Truncated },
        .{ .input = "\x09\x10hello\x0f\x01\x00\x00", .result = error.Truncated },
        .{ .input = "\x06\x10hello\x01\x01", .result = error.ContentSizeMismatch },
        .{ .input = "\x06\x10hello\x01\x06", .result = error.BadOffset },
        .{ .input = "\x04\x01\x01", .result = error.BadOffset },
    }) |case| {
        var output: [64]u8 = undefined;
        try std.testing.expectEqual(case.result, block(case.input, output[0..case.room]));
    }
}
