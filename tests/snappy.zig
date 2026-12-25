//! Public Snappy contracts. Framed streams: odd, damaged and cut-off ones give their whole chunks and then the
//! documented error, however they arrive and however they are read; the slice decoder and the reader agree at every
//! cut, bit flip and output room; what is written reads back, is the same for every way of writing it, and stays within
//! its bound. Bare blocks: every length reads back at every preset, from a used workspace too, and each odd or damaged
//! block has its documented error. The error sets are exactly the documented ones. The checksum is computed here on its
//! own.

const std = @import("std");
const support = @import("support.zig");
const zipir = @import("zipir");
const snappy = zipir.snappy;
const testing = std.testing;

const PRESETS = [_]zipir.Preset{ .fast, .even, .dense };
const IDENTIFIER = "sNaPpY";
const START = "\xff\x06\x00\x00" ++ IDENTIFIER;
const PLAIN_MAX = 65536;
const CODED_MAX = 76_490;
const HEADER = 4;
const CHECKSUM = 4;
const PEEK_MAX = 65536;

const CRC_TABLE = table: {
    @setEvalBranchQuota(10_000);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*entry, i| {
        var crc: u32 = i;
        for (0..8) |_| crc = crc >> 1 ^ (if (crc & 1 != 0) 0x82F63B78 else 0);
        entry.* = crc;
    }
    break :table table;
};

fn crc32c(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFFFFFF;
    for (bytes) |byte| crc = crc >> 8 ^ CRC_TABLE[@as(u8, @truncate(crc)) ^ byte];
    return ~crc;
}

const Building = struct {
    allocator: std.mem.Allocator,

    fn join(self: Building, parts: []const []const u8) ![]u8 {
        return std.mem.concat(self.allocator, u8, parts);
    }

    fn chunk(self: Building, kind: u8, body: []const u8) ![]u8 {
        const len: u32 = @intCast(body.len);
        return self.join(&.{ &.{ kind, @truncate(len), @truncate(len >> 8), @truncate(len >> 16) }, body });
    }

    fn sum(plain: []const u8) [CHECKSUM]u8 {
        const crc = crc32c(plain);
        return @bitCast(std.mem.nativeToLittle(u32, ((crc >> 15) | (crc << 17)) +% 0xa282ead8));
    }

    fn stored(self: Building, plain: []const u8) ![]u8 {
        return self.chunk(1, try self.join(&.{ &sum(plain), plain }));
    }

    fn coded(self: Building, elements: []const u8, plain: []const u8) ![]u8 {
        const size = plain.len;
        const low: u8 = @truncate(size | 128);
        const middle: u8 = @truncate(size >> 7 | 128);
        return self.chunk(0, try self.join(&.{ &sum(plain), &.{ low, middle, @intCast(size >> 14) }, elements }));
    }

    fn mixed(self: Building, random: std.Random, count: usize) !struct { elements: []u8, plain: []u8 } {
        var made: std.ArrayList(u8) = .empty;
        var plain: std.ArrayList(u8) = .empty;
        for (0..count) |_| {
            const len = 1 + random.uintLessThan(usize, 60);
            const extra = random.uintLessThan(u8, 5);
            try made.append(self.allocator, @intCast((if (extra == 0) len - 1 else 59 + extra) << 2));
            try made.appendNTimes(self.allocator, 0, extra);
            if (extra > 0) made.items[made.items.len - extra] = @intCast(len - 1);
            const literal = try plain.addManyAsSlice(self.allocator, len);
            random.bytes(literal);
            try made.appendSlice(self.allocator, literal);
            const offset = 1 + random.uintLessThan(usize, @min(plain.items.len, 65535));
            const copied = 4 + random.uintLessThan(usize, 8);
            const tag: u8 = @intCast(copied - 1 << 2);
            const low: u8 = @truncate(offset);
            const high: u8 = @intCast(offset >> 8);
            try made.appendSlice(self.allocator, switch (random.uintLessThan(u8, 3)) {
                0 => if (offset < 2048)
                    &.{ @intCast(high << 5 | copied - 4 << 2 | 1), low }
                else
                    &.{ tag | 2, low, high },
                1 => &.{ tag | 2, low, high },
                else => &.{ tag | 3, low, high, 0, 0 },
            });
            for (0..copied) |_| try plain.append(self.allocator, plain.items[plain.items.len - offset]);
        }
        return .{ .elements = made.items, .plain = plain.items };
    }

    fn text(self: Building, len: usize) ![]u8 {
        const plain = try self.allocator.alloc(u8, len);
        for (plain, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
        return plain;
    }

    fn codedText(self: Building, plain: []const u8) ![]u8 {
        const first: usize = @min(plain.len, 26);
        var elements: std.ArrayList(u8) = .empty;
        if (first > 0) try elements.append(self.allocator, @intCast((first - 1) << 2));
        try elements.appendSlice(self.allocator, plain[0..first]);
        var left = plain.len - first;
        while (left > 0) {
            const len: usize = @min(left, 64);
            try elements.appendSlice(self.allocator, &.{ @intCast((len - 1) << 2 | 2), 26, 0 });
            left -= len;
        }
        return self.coded(elements.items, plain);
    }
};

const Checking = struct {
    decoder: *snappy.Decompressor,
    input: []u8,
    output: []u8,

    fn init(allocator: std.mem.Allocator, room: usize) !Checking {
        return .{
            .decoder = try allocator.create(snappy.Decompressor),
            .input = try allocator.alloc(u8, 100_000),
            .output = try allocator.alloc(u8, room),
        };
    }

    fn expect(self: Checking, stream: []const u8, plain: []const u8, fault: ?snappy.DecompressError) !void {
        for ([_][3]usize{ .{ 0, 1, 70_000 }, .{ 7, 3, 5 }, .{ 2000, 600, 1040 }, .{ 100_000, 100_000, 100 } }) |shape| {
            var source = support.Source.init(stream, self.input[0..shape[0]], shape[1]);
            self.decoder.init(&source.reader, .{});
            var made: usize = 0;
            const ended = while (true) {
                const reader = &self.decoder.reader;
                const ready = reader.bufferedLen();
                const len = @min(if (ready > 0) ready else shape[2], shape[2], self.output.len - made);
                var data = [1][]u8{self.output[made..][0..len]};
                made += reader.readVec(&data) catch |e| break e;
            };
            try testing.expectEqual(if (fault == null) error.EndOfStream else error.ReadFailed, ended);
            try testing.expectEqual(fault, self.decoder.err);
            try support.expectBytes(plain, self.output[0..made]);
        }
        var slices: snappy.SliceDecoder = .{};
        const whole = slices.decode(stream, self.output);
        if (fault) |e| return testing.expectError(e, @as(snappy.DecompressError!usize, whole));
        try support.expectBytes(plain, self.output[0..try whole]);
    }
};

test "[property] - [snappy]: the slice decoder and the reader agree on every cut and flip, at every output room" {
    try support.expectSliceDecoderPropertyScaled(zipir.snappy);
}

test "[failure] - [snappy]: odd and damaged streams give their whole chunks, then the documented fault, however fed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b: Building = .{ .allocator = arena.allocator() };
    const checking = try Checking.init(arena.allocator(), 140_000);
    const id = START;
    const text = try b.text(1040);
    const one = try b.codedText(text);
    const small = "plain bytes, stored";
    const two = try b.stored(small);
    const ok = try b.join(&.{ id, one, two });
    const both = try b.join(&.{ text, small });
    const full = try b.text(PLAIN_MAX);
    const twice = try b.join(&.{ full, full });
    const zeros = try arena.allocator().alloc(u8, PLAIN_MAX + 1);
    @memset(zeros, 0);
    const hello = try b.coded("\x10hello", "hello");
    var singles: [(CODED_MAX + 1 - 3) / 2][2]u8 = undefined;
    for (&singles, full[0..singles.len]) |*element, byte| element.* = .{ 0, byte };
    const Whole = struct { stream: []const u8, plain: []const u8 };
    const ten = "abcdefghij";
    const thirty = try arena.allocator().alloc(u8, 300);
    for (thirty, 0..) |*byte, i| byte.* = ten[i % 10];
    for ([_]Whole{
        .{ .stream = id ++ "\x01\x09\x00\x00\xbb\x1f\x1c\x19hello", .plain = "hello" },
        .{ .stream = id ++ "\x00\x20\x00\x00\x18\x75\x6e\x87\xac\x02\x24" ++ ten ++ "\xfe\x0a\x00\xfe\x0a\x00" ++
            "\xfe\x0a\x00\xfe\x0a\x00\x86\x0a\x00", .plain = thirty },
        .{ .stream = ok, .plain = both },
        .{ .stream = "", .plain = "" },
        .{ .stream = id, .plain = "" },
        .{ .stream = try b.join(&.{ id, ok }), .plain = both },
        .{ .stream = try b.join(&.{ id, one, id, two }), .plain = both },
        .{ .stream = try b.join(&.{ ok, ok }), .plain = try b.join(&.{ both, both }) },
        .{ .stream = try b.join(&.{ id, try b.chunk(0xfe, zeros[0..8]), ok }), .plain = both },
        .{ .stream = try b.join(&.{ id, try b.chunk(0xfe, "notzeros"), ok }), .plain = both },
        .{ .stream = try b.join(&.{ id, try b.chunk(0xfe, "") }), .plain = "" },
        .{ .stream = try b.join(&.{ id, one, try b.chunk(0x80, "notes"), two }), .plain = both },
        .{ .stream = try b.join(&.{ id, one, try b.chunk(0xfd, zeros), two }), .plain = both },
        .{ .stream = try b.join(&.{ id, try b.stored(full), try b.codedText(full) }), .plain = twice },
        .{ .stream = try b.join(&.{ id, one, try b.stored(""), two }), .plain = both },
        .{ .stream = try b.join(&.{ id, one, try b.coded("", ""), two }), .plain = both },
        .{ .stream = try b.join(&.{ id, one }), .plain = text },
    }) |case| try checking.expect(case.stream, case.plain, null);

    const Start = struct { stream: []const u8, fault: snappy.DecompressError = error.BadHeader };
    for ([_]Start{
        .{ .stream = one },
        .{ .stream = try b.join(&.{ try b.chunk(0xfe, zeros[0..8]), ok }) },
        .{ .stream = try b.join(&.{ try b.chunk(0xff, "sNaPpX"), one }) },
        .{ .stream = try b.join(&.{ try b.chunk(0xff, "sNaPp"), one }) },
        .{ .stream = try b.join(&.{ try b.chunk(0xff, "sNaPpY\x00"), one }) },
        .{ .stream = try b.join(&.{ try b.chunk(0xff, "S2sTwO"), one }) },
        .{ .stream = one[8..] },
        .{ .stream = "\x82SNAPPY\x00\x00\x00\x00\x01" },
        .{ .stream = id[0..7], .fault = error.Truncated },
        .{ .stream = id[0..3], .fault = error.Truncated },
    }) |case| try checking.expect(case.stream, "", case.fault);

    const After = struct { rest: []const u8, fault: snappy.DecompressError };
    for ([_]After{
        .{ .rest = try b.chunk(0xff, "sNaPpX"), .fault = error.BadHeader },
        .{ .rest = try b.chunk(0xff, "sNaPp"), .fault = error.BadHeader },
        .{ .rest = try b.chunk(2, "notes"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0x7f, "notes"), .fault = error.BadBlock },
        .{ .rest = try b.stored(zeros), .fault = error.BadBlock },
        .{ .rest = try b.chunk(1, ""), .fault = error.BadBlock },
        .{ .rest = try b.chunk(1, "abc"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(1, "abcdhello"), .fault = error.ChecksumMismatch },
        .{ .rest = try b.chunk(1, "\x4c\xbb\x71\x9ahello"), .fault = error.ChecksumMismatch },
        .{ .rest = try b.codedText(zeros), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abcd\xff\xff\xff\xff\x0f\x10hello"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abcd\xff\xff\xff\xff\xff\x10hello"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abcd"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abc"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abcd\x05\x10hello"), .fault = error.ChecksumMismatch },
        .{ .rest = try b.chunk(0, "abcd\x06\x10hello"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abcd\x04\x10hello"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abcd\x05\x10hello\x00x"), .fault = error.BadBlock },
        .{ .rest = try b.chunk(0, "abcd\x09\x10hello\x01\x00"), .fault = error.BadOffset },
        .{ .rest = try b.chunk(0, "abcd\x09\x10hello\x0e\x1a\x00"), .fault = error.BadOffset },
        .{ .rest = try b.coded(@ptrCast(&singles), full[0..singles.len]), .fault = error.BadBlock },
        .{ .rest = hello[0..2], .fault = error.Truncated },
        .{ .rest = hello[0..6], .fault = error.Truncated },
        .{ .rest = hello[0 .. hello.len - 1], .fault = error.Truncated },
        .{ .rest = (try b.stored("hello"))[0..8], .fault = error.Truncated },
        .{ .rest = (try b.chunk(0, "abcd\x09\x10hello\x01\x00"))[0..14], .fault = error.Truncated },
        .{ .rest = (try b.chunk(0xfe, zeros[0..8]))[0..11], .fault = error.Truncated },
        .{ .rest = (try b.chunk(0x80, "notes"))[0..8], .fault = error.Truncated },
        .{ .rest = id[0..7], .fault = error.Truncated },
        .{ .rest = "\x00", .fault = error.Truncated },
        .{ .rest = "\x00\x00\x00\x00", .fault = error.BadBlock },
        .{ .rest = "and some text\n", .fault = error.BadBlock },
        .{ .rest = "\x1f\x8b\x08\x00\x00\x00\x00\x00", .fault = error.BadBlock },
        .{ .rest = "\x28\xb5\x2f\xfd\x20\x05\x29\x00\x00hello", .fault = error.BadBlock },
        .{ .rest = "\x89PNG\r\n\x1a\n", .fault = error.Truncated },
    }) |case| try checking.expect(try b.join(&.{ id, one, case.rest }), text, case.fault);
}

test "[property] - [snappy]: a stream cut anywhere gives the chunks before the cut, and is whole only between two" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b: Building = .{ .allocator = arena.allocator() };
    const checking = try Checking.init(arena.allocator(), 4096);
    const text = try b.text(300);
    const chunks = [_][]const u8{
        START,                             try b.codedText(text),       try b.stored(text[0..50]),
        try b.chunk(0xfe, "\x00\x00\x00"), try b.codedText(text[0..9]), try b.stored(""),
    };
    const plain = try b.join(&.{ text, text[0..50], text[0..9] });
    const ends = [_]usize{ 0, 300, 350, 350, 359, 359 };
    const stream = try b.join(&chunks);
    var last: usize = 0;
    var before: usize = 0;
    for (chunks, ends) |chunk, end| {
        for (0..chunk.len) |cut| {
            try checking.expect(stream[0 .. last + cut], plain[0..before], if (cut == 0) null else error.Truncated);
        }
        last += chunk.len;
        before = end;
    }
    try checking.expect(stream, plain, null);
}

test "[property] - [snappy]: every way to read gives the stream, for chunks and input buffers of any size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b: Building = .{ .allocator = arena.allocator() };
    const checking = try Checking.init(arena.allocator(), 200_000);
    var random = std.Random.DefaultPrng.init(89);
    const r = random.random();
    const plain = try arena.allocator().alloc(u8, 190_000);
    var stream: std.ArrayList(u8) = .empty;
    try stream.appendSlice(b.allocator, START);
    var at: usize = 0;
    while (at < plain.len) {
        const len = @min(plain.len - at, switch (r.uintLessThan(u8, 4)) {
            0 => r.uintLessThan(usize, 100),
            1 => PLAIN_MAX,
            else => r.uintLessThan(usize, PLAIN_MAX + 1),
        });
        const piece = plain[at..][0..len];
        if (r.boolean()) {
            r.bytes(piece);
            try stream.appendSlice(b.allocator, try b.stored(piece));
        } else {
            @memcpy(piece, try b.text(len));
            try stream.appendSlice(b.allocator, try b.codedText(piece));
        }
        at += len;
    }
    const Way = union(enum) { slices: usize, peeks, limited: usize, skip: usize };
    const ways = [_]Way{
        .{ .slices = 999 }, .{ .slices = PLAIN_MAX }, .peeks, .{ .limited = 3000 }, .{ .skip = 77777 },
    };
    for (ways) |way| {
        for ([_]usize{ 0, 100, 4096, 65536, 100_000 }) |size_in| {
            var source = support.Source.init(stream.items, checking.input[0..size_in], @max(size_in, 5000));
            checking.decoder.init(&source.reader, .{});
            const reader = &checking.decoder.reader;
            var writer = std.Io.Writer.fixed(checking.output);
            switch (way) {
                .slices => |size| while (true) {
                    const n = try reader.readSliceShort(try writer.writableSlice(size));
                    writer.end -= size - n;
                    if (n < size) break;
                },
                .peeks => for (0..std.math.maxInt(usize)) |i| {
                    const n = 1 + i * 7919 % PEEK_MAX;
                    const bytes = reader.peek(n) catch break;
                    try writer.writeAll(bytes);
                    reader.toss(n);
                } else unreachable,
                .limited => |size| while (reader.stream(&writer, .limited(size))) |_| {} else |e| {
                    try testing.expectEqual(error.EndOfStream, e);
                },
                .skip => |size| {
                    try reader.discardAll(size);
                    try writer.writeAll(plain[0..size]);
                    _ = try reader.streamRemaining(&writer);
                },
            }
            if (way == .peeks) try writer.writeAll(reader.buffered());
            try testing.expectEqual(null, checking.decoder.err);
            try support.expectBytes(plain, writer.buffered());
        }
    }
}

test "[edge] - [snappy]: a peek of the promised size fits behind any rest, also before the longest coded chunk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b: Building = .{ .allocator = arena.allocator() };
    const checking = try Checking.init(arena.allocator(), 0);
    const plain = try b.text(PLAIN_MAX);
    const singles = CODED_MAX - PLAIN_MAX - 3 - 3;
    var elements: std.ArrayList(u8) = .empty;
    for (plain[0..singles]) |byte| try elements.appendSlice(b.allocator, &.{ 0, byte });
    const rest = plain.len - singles - 1;
    try elements.appendSlice(b.allocator, &.{ 61 << 2, @truncate(rest), @intCast(rest >> 8) });
    try elements.appendSlice(b.allocator, plain[singles..]);
    const longest = try b.coded(elements.items, plain);
    try testing.expectEqual(HEADER + CHECKSUM + CODED_MAX, longest.len);
    const stream = try b.join(&.{ START, longest, longest, longest });
    var source = support.Source.init(stream, checking.input[0..100], 100);
    checking.decoder.init(&source.reader, .{});
    const reader = &checking.decoder.reader;
    for (0..2) |_| {
        reader.toss((try reader.peekGreedy(1)).len - (PEEK_MAX - 1));
        const bytes = try reader.peek(PEEK_MAX);
        try support.expectBytes(plain[PLAIN_MAX - (PEEK_MAX - 1) ..], bytes[0 .. PEEK_MAX - 1]);
        try testing.expectEqual(plain[0], bytes[PEEK_MAX - 1]);
        reader.toss(PEEK_MAX - 1);
    }
    checking.decoder.init(&source.reader, .{});
    source = support.Source.init(stream, checking.input[0..100], 100);
    if (reader.peek(2 * PLAIN_MAX + 1)) |_| return error.TestUnexpectedResult else |e| {
        try testing.expectEqual(error.ReadFailed, e);
    }
    try testing.expectEqual(@as(?snappy.DecompressError, error.PeekTooLarge), checking.decoder.err);
    try support.expectBytes(try b.join(&.{ plain, plain }), reader.buffered());
}

test "[property] - [snappy]: a chunk read in pieces gives the bytes or the fault of the same chunk read whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b: Building = .{ .allocator = arena.allocator() };
    const checking = try Checking.init(arena.allocator(), 200_000);
    var random = std.Random.DefaultPrng.init(91);
    const r = random.random();
    const first = try b.text(PLAIN_MAX);
    for (0..support.pick(usize, 32, 480, 48_000)) |round| {
        const mixed = try b.mixed(r, if (round % 16 == 8) 1900 else 700 + r.uintLessThan(usize, 500));
        const body = switch (round % 8) {
            1 => mixed.elements[0 .. mixed.elements.len - 1],
            2 => try b.join(&.{ mixed.elements, "\x00x" }),
            3 => try b.join(&.{ mixed.elements, "\xfe\x01\x00" }),
            else => mixed.elements,
        };
        const chunk = try b.coded(body, mixed.plain);
        if (round % 8 == 4) chunk[HEADER + r.uintLessThan(usize, 8)] ^= @as(u8, 1) << r.int(u3);
        if (round % 8 == 5) chunk[HEADER + CHECKSUM + r.uintLessThan(usize, chunk.len - 8)] ^= @as(u8, 1) << r.int(u3);
        if (round % 8 == 7) chunk[HEADER + CHECKSUM + 2] = 0x7f;
        const stream = try b.join(&.{ START, try b.stored(first), chunk, try b.stored("end") });
        const cut = if (round % 8 >= 6) 14 + r.uintLessThan(usize, 6000) else 0;
        const given = stream.len - cut;

        const options: snappy.DecompressOptions = if (round % 8 == 0) .{ .max_output_bytes = PLAIN_MAX + mixed.plain.len - 1 } else .{};
        var whole = std.Io.Reader.fixed(stream[0..given]);
        checking.decoder.init(&whole, options);
        var writer = std.Io.Writer.fixed(checking.output);
        const ended = checking.decoder.reader.streamRemaining(&writer);
        const fault = checking.decoder.err;

        const size = ([_]usize{ 0, 3, 100, 5000 })[round / 8 % 4];
        var source = support.Source.init(stream[0..given], checking.input[0..size], 1 + r.uintLessThan(usize, 7000));
        checking.decoder.init(&source.reader, options);
        const reader = &checking.decoder.reader;
        try reader.fill(PLAIN_MAX);
        reader.fillMore() catch |e| if (e == error.EndOfStream) return e;
        const buffered = reader.buffered();
        try support.expectBytes(writer.buffered()[0..buffered.len], buffered);
        if (ended) |_| {
            try testing.expectEqual(PLAIN_MAX + mixed.plain.len, buffered.len);
            reader.tossBuffered();
            try support.expectBytes("end", try reader.take(3));
            try testing.expectError(error.EndOfStream, reader.fill(1));
        } else |_| {
            try testing.expectError(error.ReadFailed, reader.fill(buffered.len + 1));
        }
        try testing.expectEqual(fault, checking.decoder.err);
    }
}

test "[edge] - [snappy]: a chunk past the output limit is not given out, and a full output is none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b: Building = .{ .allocator = arena.allocator() };
    const checking = try Checking.init(arena.allocator(), 1000);
    const text = try b.text(300);
    for ([_][]const u8{ try b.codedText(text), try b.stored(text) }) |chunk| {
        const stream = try b.join(&.{ START, chunk, chunk });
        var slices: snappy.SliceDecoder = .{};
        try testing.expectEqual(600, try slices.decode(stream, checking.output[0..600]));
        try testing.expectError(error.OutputLimitExceeded, slices.decode(stream, checking.output[0..599]));
        for ([_]u64{ 600, 599, 300, 0 }, [_]usize{ 600, 300, 300, 0 }) |limit, made| {
            var source = std.Io.Reader.fixed(stream);
            checking.decoder.init(&source, .{ .max_output_bytes = limit });
            var writer = std.Io.Writer.fixed(checking.output);
            if (made == 600) {
                try testing.expectEqual(600, try checking.decoder.reader.streamRemaining(&writer));
            } else {
                try testing.expectError(error.ReadFailed, checking.decoder.reader.streamRemaining(&writer));
                try testing.expectEqual(@as(?snappy.DecompressError, error.OutputLimitExceeded), checking.decoder.err);
            }
            try testing.expectEqual(made, writer.end);
        }
    }
}

test "[edge] - [snappy]: a read that ends short leaves the rest of the caller's buffer as it was" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b: Building = .{ .allocator = arena.allocator() };
    const checking = try Checking.init(arena.allocator(), 2000);
    const text = try b.text(1000);
    for ([_][]const u8{ try b.codedText(text), try b.stored(text) }) |chunk| {
        var source = std.Io.Reader.fixed(try b.join(&.{ START, chunk }));
        checking.decoder.init(&source, .{});
        @memset(checking.output, 0);
        try testing.expectEqual(1000, try checking.decoder.reader.readSliceShort(checking.output));
        try support.expectBytes(text, checking.output[0..1000]);
        try testing.expect(std.mem.allEqual(u8, checking.output[1000..], 0));
    }
}

const Written = struct {
    encoder: *snappy.Compressor,
    plain: []u8,
    stream: []u8,
    again: []u8,

    const LEN = 3 * PLAIN_MAX + 5000;

    fn init(allocator: std.mem.Allocator) !Written {
        const plain = try allocator.alloc(u8, LEN);
        var random = std.Random.DefaultPrng.init(94);
        for (plain, 0..) |*byte, i| {
            byte.* = if (i / 70_000 == 1) random.random().int(u8) else "chunks of a stream "[i % 19];
        }
        return .{
            .encoder = try allocator.create(snappy.Compressor),
            .plain = plain,
            .stream = try allocator.alloc(u8, snappy.compressBound(LEN)),
            .again = try allocator.alloc(u8, snappy.compressBound(LEN)),
        };
    }

    fn chunks(stream: []const u8, kinds: []u8) ![]u8 {
        try testing.expectEqualStrings(START, stream[0..START.len]);
        var at: usize = START.len;
        var count: usize = 0;
        while (at < stream.len) : (count += 1) {
            kinds[count] = stream[at];
            at += HEADER + std.mem.readInt(u24, stream[at + 1 ..][0..3], .little);
        }
        try testing.expectEqual(stream.len, at);
        return kinds[0..count];
    }

    fn expectPlain(stream: []const u8, plain: []const u8, output: []u8) !void {
        var decoder: snappy.SliceDecoder = .{};
        try support.expectBytes(plain, output[0..try decoder.decode(stream, output)]);
    }
};

test "[property] - [snappy writer]: a stream reads back and depends on its bytes alone, however they arrive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const made = try Written.init(arena.allocator());
    for ([_]snappy.CompressOptions{ .{ .preset = .fast }, .{ .preset = .even }, .{ .preset = .dense } }) |options| {
        var output = std.Io.Writer.fixed(made.stream);
        try made.encoder.init(&output, options);
        try made.encoder.writer.writeAll(made.plain);
        try testing.expectEqual(made.plain.len, try made.encoder.finish());
        var kinds: [8]u8 = undefined;
        try testing.expectEqualSlices(u8, &.{ 0, 1, 0, 0 }, try Written.chunks(output.buffered(), &kinds));
        try Written.expectPlain(output.buffered(), made.plain, made.again);

        var prng = std.Random.DefaultPrng.init(95);
        const random = prng.random();
        for ([_]usize{ 9, 700, 32_768, PLAIN_MAX - 1, PLAIN_MAX, PLAIN_MAX + 1, 2 * PLAIN_MAX + 1 }) |most| {
            var other = std.Io.Writer.fixed(made.again);
            try made.encoder.init(&other, options);
            const w = &made.encoder.writer;
            var rest: []const u8 = made.plain;
            while (rest.len > 0) {
                const n = @min(rest.len, 1 + random.uintLessThan(usize, most));
                switch (random.uintLessThan(u8, 3)) {
                    0 => try w.writeAll(rest[0..n]),
                    1 => {
                        var parts = [_][]const u8{ rest[0 .. n / 3], "", rest[n / 3 .. n / 2], rest[n / 2 .. n] };
                        try w.writeVecAll(&parts);
                    },
                    else => {
                        const asked = @min(n, 32_768);
                        @memcpy(try w.writableSlice(asked), rest[0..asked]);
                        if (asked < n) try w.writeAll(rest[asked..n]);
                    },
                }
                rest = rest[n..];
            }
            try testing.expectEqual(made.plain.len, try made.encoder.finish());
            try support.expectBytes(output.buffered(), other.buffered());
        }
    }
}

test "[property] - [snappy writer]: an output of any buffer gets the same bytes, and at most one call for each chunk" {
    const Counted = struct {
        writer: std.Io.Writer,
        bytes: []u8,
        len: usize = 0,
        calls: usize = 0,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("writer", w));
            self.calls += 1;
            var all = std.Io.Writer.fixed(self.bytes[self.len..]);
            try all.writeAll(w.buffered());
            const held = all.end;
            _ = try all.writeSplat(data, splat);
            self.len += all.end;
            w.end = 0;
            return all.end - held;
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const made = try Written.init(arena.allocator());
    const held = try arena.allocator().alloc(u8, 200_000);
    for ([_]snappy.CompressOptions{ .{ .preset = .fast }, .{ .preset = .even }, .{ .preset = .dense } }) |options| {
        var output = std.Io.Writer.fixed(made.stream);
        try made.encoder.init(&output, options);
        try made.encoder.writer.writeAll(made.plain);
        _ = try made.encoder.finish();
        var kinds: [8]u8 = undefined;
        const chunks = (try Written.chunks(output.buffered(), &kinds)).len;
        for ([_]usize{ 0, 1, 10, 1_000, 66_599, 66_600, 66_610, 200_000 }) |size| {
            var counted: Counted = .{ .writer = .{ .vtable = &.{ .drain = Counted.drain }, .buffer = held[0..size] }, .bytes = made.again };
            try made.encoder.init(&counted.writer, options);
            try made.encoder.writer.writeAll(made.plain);
            _ = try made.encoder.finish();
            try testing.expect(counted.calls <= chunks + 1);
            try counted.writer.flush();
            try support.expectBytes(output.buffered(), counted.bytes[0..counted.len]);
        }
    }
}

test "[edge] - [snappy writer]: a chunk is coded from where that saves an eighth, and stored before it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const made = try Written.init(arena.allocator());
    var random = std.Random.DefaultPrng.init(96);
    for ([_]zipir.Preset{ .fast, .even, .dense }) |preset| for ([_]usize{ 8_400, 8_800 }, [_]u8{ 1, 0 }) |zeros, kind| {
        const plain = made.plain[0..PLAIN_MAX];
        random.fill(plain[zeros..]);
        @memset(plain[0..zeros], 0);
        var output = std.Io.Writer.fixed(made.stream);
        try made.encoder.init(&output, .{ .preset = preset });
        try made.encoder.writer.writeAll(plain);
        _ = try made.encoder.finish();
        var kinds: [1]u8 = undefined;
        try testing.expectEqualSlices(u8, &.{kind}, try Written.chunks(output.buffered(), &kinds));
        try Written.expectPlain(output.buffered(), plain, made.again);
    };
}

test "[property] - [snappy writer]: a flush ends a chunk, so all bytes before it can be read, and adds nothing twice" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const made = try Written.init(arena.allocator());
    var output = std.Io.Writer.fixed(made.stream);
    try made.encoder.init(&output, .{});
    const w = &made.encoder.writer;
    try w.flush();
    try testing.expectEqualStrings(START, output.buffered());
    var written: usize = 0;
    for ([_]usize{ 1, 60, 40_000, 25_536, 20_000 }) |n| {
        try w.writeAll(made.plain[written..][0..n]);
        written += n;
        try w.flush();
        const size = output.end;
        try w.flush();
        try testing.expectEqual(size, output.end);
        try Written.expectPlain(output.buffered(), made.plain[0..written], made.again);
    }
    try testing.expectEqual(written, try made.encoder.finish());
    var kinds: [8]u8 = undefined;
    try testing.expectEqual(5, (try Written.chunks(output.buffered(), &kinds)).len);
}

fn refuse(_: *std.Io.Writer) std.Io.Writer.Error!void {
    return error.WriteFailed;
}

test "[edge] - [snappy writer]: a flush hands the chunk to the output and does not flush that" {
    const encoder = try testing.allocator.create(snappy.Compressor);
    defer testing.allocator.destroy(encoder);
    var room: [200]u8 = undefined;
    var output = std.Io.Writer.fixed(&room);
    var vtable = output.vtable.*;
    vtable.flush = refuse;
    output.vtable = &vtable;
    try encoder.init(&output, .{});
    try encoder.writer.writeAll("some bytes");
    try encoder.writer.flush();
    try testing.expectEqual(START.len + HEADER + CHECKSUM + 10, output.end);
    try testing.expectEqual(10, try encoder.finish());
}

test "[edge] - [snappy writer]: a stream of no bytes is the identifier, and noise takes exactly the bound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const made = try Written.init(arena.allocator());
    var random = std.Random.DefaultPrng.init(96);
    random.fill(made.plain);
    for ([_]usize{ 0, 1, PLAIN_MAX, PLAIN_MAX + 1, 2 * PLAIN_MAX }) |n| {
        var output = std.Io.Writer.fixed(made.stream[0..snappy.compressBound(n)]);
        try made.encoder.init(&output, .{ .preset = if (n % 2 == 0) .even else .fast });
        try made.encoder.writer.writeAll(made.plain[0..n]);
        try testing.expectEqual(n, try made.encoder.finish());
        try testing.expectEqual(snappy.compressBound(n), output.end);
        try Written.expectPlain(output.buffered(), made.plain[0..n], made.again);
    }
}

test "[edge] - [snappy writer]: up to 32 KiB can be asked for at once wherever a chunk stands, and no more" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const made = try Written.init(arena.allocator());
    for ([_]usize{ 0, PLAIN_MAX - 32_768, PLAIN_MAX - 32_767, PLAIN_MAX - 1, PLAIN_MAX }) |before| {
        var output = std.Io.Writer.fixed(made.stream);
        try made.encoder.init(&output, .{});
        const w = &made.encoder.writer;
        try w.writeAll(made.plain[0..before]);
        for (0..3) |i| @memcpy(try w.writableSlice(32_768), made.plain[before + i * 32_768 ..][0..32_768]);
        try testing.expectError(error.WriteFailed, w.writableSlice(PLAIN_MAX + 1));
        try testing.expectEqual(before + 3 * 32_768, try made.encoder.finish());
        try Written.expectPlain(output.buffered(), made.plain[0 .. before + 3 * 32_768], made.again);
    }
}

test "[failure] - [snappy writer]: a failed output or a finished stream refuses everything after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const made = try Written.init(arena.allocator());
    var output = std.Io.Writer.fixed(made.stream[0 .. START.len - 1]);
    try testing.expectError(error.WriteFailed, made.encoder.init(&output, .{}));
    try testing.expectError(error.WriteFailed, made.encoder.finish());
    for ([_]usize{ START.len, 100, 4000 }) |room| {
        output = std.Io.Writer.fixed(made.stream[0..room]);
        try made.encoder.init(&output, .{});
        try testing.expectError(error.WriteFailed, made.encoder.writer.writeAll(made.plain));
        try testing.expectError(error.WriteFailed, made.encoder.writer.writeAll("more"));
        try testing.expectError(error.WriteFailed, made.encoder.writer.writableSlice(1));
        try testing.expectError(error.WriteFailed, made.encoder.finish());
    }
    output = std.Io.Writer.fixed(made.stream);
    try made.encoder.init(&output, .{});
    try made.encoder.writer.writeAll("bytes");
    try testing.expectEqual(5, try made.encoder.finish());
    try testing.expectError(error.WriteFailed, made.encoder.writer.writeAll("more"));
    try testing.expectError(error.WriteFailed, made.encoder.finish());
}

fn mixture(plain: []u8) void {
    var prng = std.Random.DefaultPrng.init(98);
    const random = prng.random();
    const words = "a block of words that come again, in one order and another, ";
    for (plain, 0..) |*byte, i| byte.* = switch (i / 3000 % 4) {
        0 => words[(i * 9 / 8 + random.uintLessThan(u32, 2)) % words.len],
        1 => if (i % 8 < 3) random.int(u8) & 15 else @truncate(i % 8),
        2 => if (i >= 2500 and random.uintLessThan(u32, 40) != 0) plain[i - 2500] else random.int(u8),
        else => if (i / 3000 % 8 == 3) random.int(u8) else 0,
    };
}

test "[property] - [snappy block]: a block of any length decodes to its input and is the same from a used workspace" {
    const allocator = testing.allocator;
    const Room = struct {
        encoder: snappy.BlockEncoder,
        plain: [150_000]u8,
        coded: [2][snappy.blockBound(150_000) + 64]u8,
        got: [150_009]u8,
    };
    const room = try allocator.create(Room);
    defer allocator.destroy(room);
    const decoder: snappy.BlockDecoder = .{};
    const lengths = [_]usize{
        0,   1,    4,      8,      9,         60,            61,
        999, 5000, 16_384, 16_385, PLAIN_MAX, PLAIN_MAX + 1, room.plain.len,
    };
    const dense_most = support.pick(usize, 16_385, room.plain.len, room.plain.len);
    const used = support.pick(usize, 3000, @sizeOf(snappy.BlockEncoder), @sizeOf(snappy.BlockEncoder));
    for (0..2) |kind| {
        var prng = std.Random.DefaultPrng.init(99);
        if (kind == 0) mixture(&room.plain) else prng.fill(&room.plain);
        var last: usize = std.math.maxInt(usize);
        for (PRESETS) |preset| for (lengths) |len| {
            if (preset == .dense and len > dense_most) continue;
            const bound = snappy.blockBound(len);
            var blocks: [2][]const u8 = undefined;
            for (&blocks, &room.coded, [_]u8{ 0, 0xA5 }) |*block, *coded, garbage| {
                @memset(coded[bound..][0..64], 0xA5);
                @memset(std.mem.asBytes(&room.encoder)[0..used], garbage);
                block.* = coded[0..try room.encoder.compressBlock(room.plain[0..len], coded[0..bound], preset)];
                try testing.expect(std.mem.allEqual(u8, coded[bound..][0..64], 0xA5));
            }
            try support.expectBytes(blocks[0], blocks[1]);
            try testing.expectEqual(len, try snappy.decodedSize(blocks[0]));
            for ([_]usize{ len, len + 9 }) |given| {
                try testing.expectEqual(len, try decoder.decodeBlock(blocks[0], room.got[0..given]));
                try support.expectBytes(room.plain[0..len], room.got[0..len]);
            }
            if (len == 0) continue;
            try testing.expectError(error.OutputLimitExceeded, decoder.decodeBlock(blocks[0], room.got[0 .. len - 1]));
            if (len != 16_385 or kind != 0) continue;
            try testing.expect(blocks[0].len < last);
            last = blocks[0].len;
        };
    }
}

test "[edge] - [snappy block]: an output is too small exactly when it is shorter than the bound" {
    const encoder = try testing.allocator.create(snappy.BlockEncoder);
    defer testing.allocator.destroy(encoder);
    const zeros: [1000]u8 = @splat(0);
    var room: [snappy.blockBound(zeros.len)]u8 = undefined;
    for (PRESETS) |preset| for ([_]usize{ 0, 1, 63, 64, 65, zeros.len }) |len| {
        const bound = snappy.blockBound(len);
        try testing.expect(try encoder.compressBlock(zeros[0..len], room[0..bound], preset) <= bound);
        for ([_]usize{ 0, bound / 2, bound - 1 }) |less| {
            try testing.expectError(error.OutputTooSmall, encoder.compressBlock(zeros[0..len], room[0..less], preset));
        }
    };
    try testing.expectEqual(32, comptime snappy.blockBound(0));
    try testing.expectEqual(PLAIN_MAX + 1024 + 32, comptime snappy.blockBound(PLAIN_MAX));
    try testing.expectEqual(std.math.maxInt(usize), snappy.blockBound(std.math.maxInt(usize)));
    if (@sizeOf(usize) < 8) return;
    const most = std.math.maxInt(u32);
    try testing.expectEqual(most + most / 64 + 32, snappy.blockBound(most));
    try testing.expectEqual(std.math.maxInt(usize), snappy.blockBound(most + 1));
}

test "[failure] - [snappy block]: each odd or damaged block, and its head, gives its length or its documented error" {
    const Case = struct { []const u8, usize, snappy.BlockError!usize, snappy.BlockError!usize };
    const cases = [_]Case{
        .{ "\x00", 0, 0, 0 },
        .{ "", 5, error.Truncated, error.Truncated },
        .{ "\x05\x10hello", 5, 5, 5 },
        .{ "\x05\x10hello", 9, 5, 5 },
        .{ "\x05\x10hello", 4, error.OutputLimitExceeded, 5 },
        .{ "\x85\x80\x80\x80\x00\x10hello", 5, 5, 5 },
        .{ "\x05\xf0\x04hello", 5, 5, 5 },
        .{ "\x05\xfc\x04\x00\x00\x00hello", 5, 5, 5 },
        .{ "\x05\x10hell", 5, error.Truncated, 5 },
        .{ "\x05\xf0", 5, error.Truncated, 5 },
        .{ "\x05", 5, error.Truncated, 5 },
        .{ "\x85", 5, error.Truncated, error.Truncated },
        .{ "\x85\x80\x80\x80\x80\x00\x10hello", 5, error.BadHeader, error.BadHeader },
        .{ "\xff\xff\xff\xff\x1f", 5, error.BadHeader, error.BadHeader },
        .{ "\xff\xff\xff\xff\x0f\x10hello", 5, error.OutputLimitExceeded, std.math.maxInt(u32) },
        .{ "\x05\x10hello\x00", 5, error.TrailingData, 5 },
        .{ "\x00\x00", 5, error.TrailingData, 0 },
        .{ "\x04\x10hello", 5, error.ContentSizeMismatch, 4 },
        .{ "\x0a\x10hello\x01\x05", 10, error.Truncated, 10 },
        .{ "\x09\x10hello\x01\x05", 9, 9, 9 },
        .{ "\x08\x10hello\x01\x05", 9, error.ContentSizeMismatch, 8 },
        .{ "\x08\x10hello\x0a\x05\x00", 9, 8, 8 },
        .{ "\x08\x10hello\x0b\x05\x00\x00\x00", 9, 8, 8 },
        .{ "\x09\x10hello\x01\x06", 9, error.BadOffset, 9 },
        .{ "\x09\x10hello\x01\x00", 9, error.BadOffset, 9 },
        .{ "\x04\x01\x01", 9, error.BadOffset, 4 },
        .{ "\x09\x10hello\x01", 9, error.Truncated, 9 },
        .{ "\x09\x10hello\x0e\x01", 9, error.Truncated, 9 },
        .{ "\x09\x10hello\x0f\x01\x00\x00", 9, error.Truncated, 9 },
        .{ "\x05", 4, error.OutputLimitExceeded, 5 },
        .{ "\x85\x00\x10hello", 5, 5, 5 },
        .{ "\x85\x80\x80\x80\x10\x10hello", 5, error.BadHeader, error.BadHeader },
        .{ "\xff\xff\xff\xff\xff", 5, error.BadHeader, error.BadHeader },
        .{ "\xff\xff\xff\xff", 5, error.Truncated, error.Truncated },
        .{ "\x05\xfc\x04\x00\x00", 5, error.Truncated, 5 },
        .{ "\x05\x0cabcd\x02\x04\x00", 5, 5, 5 },
        .{ "\x14\x0cabcd\x09\x04\x12\x04\x00\x13\x04\x00\x00\x00", 20, 20, 20 },
        .{ "\x06\x10hello", 9, error.Truncated, 6 },
        .{ "\x04\x10hell", 9, error.Truncated, 4 },
        .{ "\x03\x10hell", 9, error.ContentSizeMismatch, 3 },
        .{ "\x05\x10hello\x01", 5, error.TrailingData, 5 },
        .{ "\x06\x10hello\x01\x01", 9, error.ContentSizeMismatch, 6 },
        .{ "\x06\x10hello\x01\x06", 9, error.BadOffset, 6 },
    };
    const decoder: snappy.BlockDecoder = .{};
    var room: [20]u8 = undefined;
    for (cases) |case| {
        const block, const len, const expected, const declared = case;
        try testing.expectEqualDeep(expected, decoder.decodeBlock(block, room[0..len]));
        try testing.expectEqualDeep(declared, @as(snappy.BlockError!usize, snappy.decodedSize(block)));
    }
}

test "[unit] - [snappy]: the error sets are the documented ones, and names reach generic code through the types" {
    try support.expectErrorNames(snappy.BlockError, &.{
        "Truncated", "BadHeader", "BadOffset", "ContentSizeMismatch", "TrailingData", "OutputLimitExceeded",
    });
    try support.expectErrorNames(snappy.SliceError, &.{
        "Truncated", "BadHeader", "BadBlock", "BadOffset", "ChecksumMismatch", "OutputLimitExceeded",
    });
    try support.expectErrorNames(snappy.DecompressError, &.{
        "Truncated",           "BadHeader",    "BadBlock",   "BadOffset", "ChecksumMismatch",
        "OutputLimitExceeded", "PeekTooLarge", "ReadFailed",
    });
    try support.expectErrorNames(snappy.CompressError, &.{"WriteFailed"});
    try testing.expect(snappy.Decompressor.DecompressOptions == snappy.DecompressOptions);
    try testing.expect(snappy.Decompressor.DecompressError == snappy.DecompressError);
    try testing.expect(snappy.Compressor.CompressOptions == snappy.CompressOptions);
    try testing.expect(snappy.Compressor.CompressError == snappy.CompressError);
}
