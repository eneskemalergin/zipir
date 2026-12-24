//! What the tests of `even` and `dense` share: samples, a plain decoder of LZ4 blocks that works byte by byte and
//! checks what the format asks of the end of a block, and the smallest size that an LZ4 block with some content can
//! have. In `chains` two rows of matches overlap, so that the best way stays open: forty times for a few bytes, with as
//! many literals before them as make a run cost one byte more, and then for thousands. `Fenced` surrounds inputs with
//! memory that nobody may touch. `farBlocks` repeats noise around the farthest distance, `borderBlocks` ends one match
//! and starts the next around 64 KiB of a longer block. `blocks` writes a stream in linked blocks through a window of
//! 128 KiB, as a frame writer does, reads each one back, and gives the size of all and of the first, which has no
//! history.

const std = @import("std");
const Sequences = @import("../lz4/encode.zig").Sequences;
const blockBound = @import("../lz4/encode.zig").blockBound;

const PAGE = 1 << 16;
const testing = std.testing;

pub const Sample = enum { text, numbers, zeros, pattern, noise, copies, overlaps, chains };

pub fn fill(kind: Sample, seed: u64, bytes: []u8) void {
    var random = std.Random.DefaultPrng.init(seed);
    const r = random.random();
    const words = "the search finds matches where bytes repeat and hands out literals where they do not ";
    var at: usize = 0;
    switch (kind) {
        .noise => r.bytes(bytes),
        .zeros => @memset(bytes, 0),
        .pattern => for (bytes, 0..) |*byte, i| {
            byte.* = "abc"[i % 3];
        },
        .numbers => for (bytes, 0..) |*byte, i| {
            byte.* = if (i % 8 < 2) r.int(u8) & 15 else 0;
        },
        .text => while (at < bytes.len) {
            const from = r.uintLessThan(usize, words.len - 12);
            const n = @min(4 + r.uintLessThan(usize, 9), bytes.len - at);
            @memcpy(bytes[at..][0..n], words[from..][0..n]);
            at += n;
        },
        .overlaps => {
            const half = bytes.len / 3;
            r.bytes(bytes);
            var from = 2 * half;
            while (from + 60 < bytes.len and at + 60 < 2 * half) {
                const n = 7 + r.uintLessThan(usize, 45);
                @memcpy(bytes[at..][0..n], bytes[from..][0..n]);
                at += n + 1;
                from += 1 + r.uintLessThan(usize, n - 5);
            }
        },
        .chains => {
            const LINKS = [2][4][2]usize{
                .{ .{ 0, 5 }, .{ 1, 8 }, .{ 5, 11 }, .{ 8, 14 } },
                .{ .{ 0, 5 }, .{ 1, 8 }, .{ 6, 14 }, .{ 11, 18 } },
            };
            r.bytes(bytes);
            const end = bytes.len / 3 * 2;
            var chain = end;
            for (0..bytes.len) |i| {
                const long = i -| 160;
                const order = if (long == 0) i / 4 % 2 else 0;
                const link = if (long < 4) LINKS[order][i % 4] else .{ 3 * long - 1, 3 * long + 5 };
                const n = link[1] - link[0];
                if (at + 2 * n + 2 > end or chain + link[1] >= bytes.len) return;
                for (0..2) |_| {
                    @memcpy(bytes[at..][0..n], bytes[chain + link[0] ..][0..n]);
                    bytes[at + n] = ~bytes[chain + link[1]];
                    at += n + 1;
                }
                if (i < 160 and i % 4 == 3) chain += link[1] + 14;
            }
        },
        .copies => while (at < bytes.len) {
            const n = @min(1 + r.uintLessThan(usize, 40), bytes.len - at);
            if (at == 0 or r.boolean()) r.bytes(bytes[at..][0..@min(n, 6)]) else {
                const from = r.uintLessThan(usize, @min(at, PAGE - 1)) + (at -| (PAGE - 1));
                for (0..n) |i| bytes[at + i] = bytes[from + i];
            }
            at += if (at == 0) @min(n, 6) else n;
        },
    }
}

pub fn read(coded: []const u8, output: []u8, start: usize) !usize {
    var in: usize = 0;
    var out = start;
    var matched: ?usize = null;
    while (true) {
        const token = coded[in];
        in += 1;
        const count = extended(token >> 4, coded, &in);
        @memcpy(output[out..][0..count], coded[in..][0..count]);
        in += count;
        out += count;
        if (in == coded.len) {
            if (matched) |at| try testing.expect(count >= Sequences.LAST and out - at >= Sequences.START);
            return out;
        }
        matched = out;
        const distance = std.mem.readInt(u16, coded[in..][0..2], .little);
        in += 2;
        try testing.expect(distance != 0 and distance <= out);
        for (0..4 + extended(token & 15, coded, &in)) |_| {
            output[out] = output[out - distance];
            out += 1;
        }
    }
}

fn extended(held: usize, coded: []const u8, in: *usize) usize {
    var sum = held;
    if (held == 15) while (true) {
        const next = coded[in.*];
        in.* += 1;
        sum += next;
        if (next != 255) break;
    };
    return sum;
}

pub fn smallest(plain: []const u8) usize {
    const n = plain.len;
    var costs: [512]usize = undefined;
    var after_match: [512]usize = undefined;
    var i = n + 1;
    while (i != 0) {
        i -= 1;
        costs[i] = if (i + Sequences.START <= n) with: {
            var longest: usize = 0;
            for (0..i) |from| {
                var len: usize = 0;
                while (i + len + Sequences.LAST < n and plain[from + len] == plain[i + len]) len += 1;
                longest = @max(longest, len);
            }
            var best: usize = std.math.maxInt(usize) / 2;
            for (4..@max(longest, 3) + 1) |len| best = @min(best, 3 + more(len - 4) + after_match[i + len]);
            break :with best;
        } else std.math.maxInt(usize) / 2;
        after_match[i] = 1 + (n - i) + more(n - i);
        for (i..n + 1) |at| after_match[i] = @min(after_match[i], at - i + more(at - i) + costs[at]);
    }
    return after_match[0];
}

fn more(held: usize) usize {
    return if (held < 15) 0 else 1 + (held - 15) / 255;
}

pub const Fenced = struct {
    const Pages = []align(std.heap.page_size_max) u8;
    const FRONT = PAGE + std.heap.page_size_max;

    pages: Pages,
    room: []u8,

    pub fn init(least: usize) !Fenced {
        const size = std.mem.alignForward(usize, least, std.heap.page_size_max);
        const allocator = std.heap.page_allocator;
        const pages = try allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), FRONT + size + PAGE);
        errdefer allocator.free(pages);
        const fenced: Fenced = .{ .pages = pages, .room = pages[FRONT..][0..size] };
        try fenced.protect(.{});
        return fenced;
    }

    fn protect(self: Fenced, access: std.process.MemoryProtection) !void {
        try std.process.protectMemory(self.pages[0..FRONT], access);
        try std.process.protectMemory(@alignCast(self.pages[FRONT + self.room.len ..]), access);
    }

    pub fn deinit(self: Fenced) void {
        self.protect(.{ .read = true, .write = true }) catch unreachable;
        std.heap.page_allocator.free(self.pages);
    }
};

pub fn shortBlocks(comptime Search: type) !void {
    const fenced = try Fenced.init(1100);
    defer fenced.deinit();
    const room = fenced.room;
    const search = try testing.allocator.create(Search);
    defer testing.allocator.destroy(search);
    var plain: [1100]u8 = undefined;
    var output: [1100]u8 = undefined;
    var coded: [2][blockBound(1100) + 32]u8 = undefined;
    for (std.enums.values(Sample)) |kind| {
        fill(kind, 88, &plain);
        for (0..80) |i| {
            const len = if (i < 60) i else 50 * (i - 60) + i;
            for ([_][]u8{ room[0..len], room[room.len - len ..] }) |input| {
                @memcpy(input, plain[0..len]);
                for ([_]usize{ len, std.math.maxInt(usize) }) |most| {
                    if (most != len and i % 4 != 1) continue;
                    var sizes: [2]usize = undefined;
                    for (&coded, &sizes, [_]u8{ 0x5A, 0xA5 }) |*output_room, *size, garbage| {
                        @memset(std.mem.asBytes(search), garbage);
                        @memset(output_room, 0xA5);
                        var sink: Sequences = .{ .at = output_room };
                        search.begin(most);
                        search.block(input, 0, &sink);
                        size.* = sink.at - output_room;
                        try testing.expect(size.* <= blockBound(len));
                        for (output_room[blockBound(len)..]) |byte| try testing.expectEqual(0xA5, byte);
                    }
                    try testing.expectEqualSlices(u8, coded[0][0..sizes[0]], coded[1][0..sizes[1]]);
                    try testing.expectEqual(len, try read(coded[0][0..sizes[0]], &output, 0));
                    try testing.expectEqualSlices(u8, input, output[0..len]);
                }
            }
        }
    }
}

pub fn farBlocks(comptime Search: type) !void {
    const plain = try testing.allocator.alloc(u8, 2 * PAGE + 2000);
    defer testing.allocator.free(plain);
    for ([_]usize{ PAGE - 1, PAGE, PAGE + 1 }) |period| {
        fill(.noise, period, plain[0..period]);
        for (1..50) |i| @memcpy(plain[60 * i ..][0..5], plain[60 * i - 30 ..][0..5]);
        for (period..plain.len) |i| plain[i] = plain[i - period];
        const search = try testing.allocator.create(Search);
        defer testing.allocator.destroy(search);
        const coded = try testing.allocator.alloc(u8, blockBound(plain.len));
        defer testing.allocator.free(coded);
        const output = try testing.allocator.alloc(u8, plain.len);
        defer testing.allocator.free(output);
        var sink: Sequences = .{ .at = coded.ptr };
        search.begin(plain.len);
        search.block(plain, 0, &sink);
        const size = sink.at - coded.ptr;
        try testing.expectEqual(plain.len, try read(coded[0..size], output, 0));
        try testing.expectEqualSlices(u8, plain, output);
        const linked = try blocks(Search, plain, &.{PAGE});
        for ([_]usize{ size, linked.total }) |total| try testing.expectEqual(period < PAGE, total < PAGE + PAGE / 4);
    }
}

pub fn borderBlocks(comptime Search: type) !void {
    const fenced = try Fenced.init(2 * PAGE);
    defer fenced.deinit();
    const input = fenced.room[0 .. PAGE + 100];
    const search = try testing.allocator.create(Search);
    defer testing.allocator.destroy(search);
    const coded = try testing.allocator.alloc(u8, blockBound(input.len));
    defer testing.allocator.free(coded);
    const output = try testing.allocator.alloc(u8, input.len);
    defer testing.allocator.free(output);
    for (PAGE - 40..PAGE + 8) |border| {
        @memset(input, 0);
        for (input[border - 60 ..], 128..) |*byte, i| byte.* = @truncate(i);
        for ([_][2][]const u8{
            .{ "12345678ab!--cdabc??", "12345678abcdabcdabcd" },
            .{ "pqrstuvw?!qrstuv??12345678op!", "12345678opqrstuvw!" },
        }) |text| {
            @memcpy(input[border - 60 ..][0..text[0].len], text[0]);
            @memcpy(input[border - 10 ..][0..text[1].len], text[1]);
            var sink: Sequences = .{ .at = coded.ptr };
            search.begin(input.len);
            search.block(input, 0, &sink);
            try testing.expectEqual(input.len, try read(coded[0 .. sink.at - coded.ptr], output, 0));
            try testing.expectEqualSlices(u8, input, output);
        }
    }
}

pub fn linkedBlocks(comptime Search: type, comptime kinds: []const Sample, len: usize) !void {
    const plain = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(plain);
    for (kinds) |kind| {
        fill(kind, 89, plain);
        const alone = try blocks(Search, plain, &.{PAGE});
        const cut = try blocks(Search, plain, &.{ PAGE, PAGE - 1100, 3, 40, 1000, 9, 13, 70 });
        try testing.expect(kind == .noise or alone.total < len);
        try testing.expect(cut.total <= alone.total + alone.total / 50 + 200);
        if (len <= PAGE) continue;
        try testing.expect(alone.total <= @as(u64, alone.first) * len / PAGE + alone.first / 50 + 200);
    }
}

const Sizes = struct { total: usize = 0, first: usize = 0 };

pub fn blocks(comptime Search: type, plain: []const u8, lengths: []const usize) !Sizes {
    const allocator = testing.allocator;
    const search = try allocator.create(Search);
    defer allocator.destroy(search);
    const window = try allocator.alloc(u8, 2 * PAGE);
    defer allocator.free(window);
    const coded = try allocator.alloc(u8, blockBound(PAGE));
    defer allocator.free(coded);
    const output = try allocator.alloc(u8, plain.len);
    defer allocator.free(output);
    var base: usize = PAGE;
    var end: usize = 0;
    var at: usize = 0;
    var sizes: Sizes = .{};
    var turn: usize = 0;
    search.begin(plain.len);
    while (at < plain.len) : (turn += 1) {
        const n = @min(lengths[turn % lengths.len], plain.len - at, window.len - base - end);
        @memcpy(window[base + end ..][0..n], plain[at..][0..n]);
        @memset(window[0..(base + end) -| PAGE], 0xA5);
        var sink: Sequences = .{ .at = coded.ptr };
        search.block(window[base..][0 .. end + n], end, &sink);
        const size = sink.at - coded.ptr;
        try testing.expect(size <= blockBound(n));
        try testing.expectEqual(at + n, try read(coded[0..size], output, at));
        try testing.expectEqualSlices(u8, plain[at..][0..n], output[at..][0..n]);
        if (at == 0) sizes.first = size;
        sizes.total += size;
        at += n;
        end += n;
        if (base + end < window.len) continue;
        @memcpy(window[0..PAGE], window[PAGE..]);
        if (base == 0) {
            if (@hasDecl(Search, "slide")) search.slide();
        }
        base = 0;
        end = PAGE;
    }
    return sizes;
}
