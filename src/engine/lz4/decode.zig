//! Decodes LZ4 blocks. `block` takes a whole one into `output`, which is also the history, and returns the plain
//! length. `Part` is one that comes in parts: `run` goes on until the input or the room at hand is used up, says which,
//! and moves `in` and `out` along; then the caller sets both anew. `history` is the oldest byte that a match may refer
//! to. The block is complete when its input ends at the step `distance`, right after literals. Input and output must
//! not overlap (asserted by `block`), and nothing outside them is read or written. A fault is reported where a reader
//! that goes byte by byte meets it: `Truncated` when the input ends inside a sequence or right after a match, or is
//! empty; `BadOffset` for a distance of 0 or one that reaches too far; `OutputLimitExceeded` when `output` is full and
//! a byte follows. If literals are longer than both, the end that comes first counts, and the input if they come
//! together. After an error `output` is unspecified, but `out` stands behind the last good byte. A match may start and
//! end anywhere, also nearer the end than the format allows a writer. `quick` takes whole sequences and `careful` goes
//! on inside one. The `word` in `quick` is four bytes that end with the token at hand, so one load brings a distance
//! and the next count. Hot code starts at a multiple of 64 bytes where the target allows: its speed depends on that.

const std = @import("std");
const builtin = @import("builtin");
const copy = @import("../../kernel/copy.zig");
const shuffle = @import("../../kernel/shuffle.zig").shuffle;

pub const Error = error{ Truncated, BadOffset, OutputLimitExceeded };

const Bytes16 = @Vector(16, u8);
const Bytes32 = @Vector(32, u8);

const INPUT_ROOM = 19;
const OUTPUT_ROOM = 14 + 24;
const LONG_ROOM = 64;
const LONGEST = std.math.maxInt(usize) - 1024;

const ALIGNED = !builtin.cpu.arch.isWasm();

pub const block = if (ALIGNED) alignedBlock else wholeBlock;

fn alignedBlock(input: []const u8, output: []u8) align(64) Error!usize {
    return wholeBlock(input, output);
}

inline fn wholeBlock(input: []const u8, output: []u8) Error!usize {
    std.debug.assert(copy.apart(input, output));
    var part: Part = .{
        .history = output.ptr,
        .in = input.ptr,
        .in_end = input.ptr + input.len,
        .out = output.ptr,
        .out_end = output.ptr + output.len,
    };
    part.quick();
    return if (part.step == .distance and part.in == part.in_end) left(output.ptr, part.out) else fault(part);
}

noinline fn fault(stopped: Part) Error {
    var part = stopped;
    const stop = part.run() catch |e| return e;
    return if (stop == .output) error.OutputLimitExceeded else error.Truncated;
}

pub const Part = struct {
    step: Step = .token,
    count: usize = 0,
    len: usize = 0,
    offset: usize = 0,
    history: [*]const u8,
    in: [*]const u8,
    in_end: [*]const u8,
    out: [*]u8,
    out_end: [*]u8,

    pub const Step = enum {
        token,
        literal_length,
        literals,
        distance,
        second_byte,
        reach,
        match_length,
        match,
        bad_offset,
    };
    pub const Stop = enum { input, output };

    pub fn run(self: *Part) error{BadOffset}!Stop {
        while (true) {
            if (self.step == .token) self.loop();
            return try self.careful() orelse continue;
        }
    }

    const Way = enum { token, wide, literals, match };

    const loop = if (ALIGNED) alignedLoop else quick;

    noinline fn alignedLoop(self: *Part) align(64) void {
        self.quick();
    }

    inline fn quick(self: *Part) void {
        const history = self.history;
        const in_end = self.in_end;
        const out_end = self.out_end;
        var in = self.in;
        var out = self.out;
        defer self.in = in;
        defer self.out = out;
        var count: usize = undefined;
        var nibble: usize = undefined;
        var len: usize = undefined;
        var distance: usize = undefined;
        way: switch (@as(Way, .token)) {
            .token => {
                if (roomy(in, in_end, out, out_end)) continue :way .wide;
                if (in == in_end) return self.leave(.token, 0, 0, 0);
                count = in[0] >> 4;
                nibble = in[0] & 15;
                in += 1;
                if (count == 15) {
                    const more = length(in, in_end) orelse return self.leave(.literal_length, count, nibble, 0);
                    in += more.bytes;
                    count += more.sum;
                }
                continue :way .literals;
            },
            .literals => {
                const given = left(in, in_end);
                const room = left(out, out_end);
                if (count > @min(given, room)) return self.leave(.literals, count, nibble, 0);
                if (count <= 16 and given >= 16 and room >= 16) {
                    put(Bytes16, out, in[0..16].*);
                } else copyToEnd(out, in, count);
                in += count;
                out += count;
                if (given - count < 2) return self.leave(.distance, 0, nibble, 0);
                distance = std.mem.readInt(u16, in[0..2], .little);
                in += 2;
                if (distance -% 1 >= left(history, out)) return self.leave(.bad_offset, 0, 0, distance);
                len = nibble + 4;
                if (nibble == 15) {
                    const more = length(in, in_end) orelse return self.leave(.match_length, 0, len, distance);
                    in += more.bytes;
                    len += more.sum;
                }
                continue :way .match;
            },
            .match => {
                const room = left(out, out_end);
                if (len > room) return self.leave(.match, 0, len, distance);
                if (len <= 16 and room >= 16) copyShort(16, out, distance) else repeatToEnd(out, distance, len);
                out += len;
                continue :way .token;
            },
            .wide => {
                const in_safe = @intFromPtr(in_end - INPUT_ROOM);
                const out_safe = @intFromPtr(out_end - OUTPUT_ROOM);
                var word = @as(u32, in[0]) << 24;
                while (true) {
                    count = word >> 28;
                    nibble = word >> 24 & 15;
                    if (count != 15) {
                        put(Bytes16, out, in[1..17].*);
                    } else {
                        @branchHint(.unlikely);
                        in += 1;
                        const more = length(in, in_end) orelse return self.leave(.literal_length, count, nibble, 0);
                        in += more.bytes;
                        count += more.sum;
                        if (count + LONG_ROOM > left(in, in_end) or count + LONG_ROOM > left(out, out_end)) continue :way .literals;
                        copyWide(out, in, count);
                        in -= 1;
                    }
                    const behind = std.mem.readInt(u32, in[count..][0..4], .little);
                    in += count + 3;
                    out += count;
                    distance = behind >> 8 & 0xFFFF;
                    if (distance -% 1 >= left(history, out)) {
                        @branchHint(.unlikely);
                        return self.leave(.bad_offset, 0, 0, distance);
                    }
                    if (nibble != 15) {
                        @branchHint(.likely);
                        word = behind;
                        copyShort(18, out, distance);
                        out += nibble + 4;
                    } else {
                        in += 1;
                        len = 15 + 4 + (behind >> 24);
                        if (len == 15 + 4 + 255) {
                            const more = length(in, in_end) orelse return self.leave(.match_length, 0, len, distance);
                            in += more.bytes;
                            len += more.sum;
                            if (in == in_end) return self.leave(.match, 0, len, distance);
                        }
                        if (len + LONG_ROOM > left(out, out_end)) continue :way .match;
                        word = @as(u32, in[0]) << 24;
                        copyLong(out, distance, len);
                        out += len;
                    }
                    if (@intFromPtr(in) > in_safe or @intFromPtr(out) > out_safe) {
                        @branchHint(.unlikely);
                        continue :way .token;
                    }
                }
            },
        }
    }

    inline fn leave(self: *Part, step: Step, count: usize, len: usize, distance: usize) void {
        self.step = step;
        self.count = count;
        self.len = len;
        self.offset = distance;
    }

    noinline fn careful(self: *Part) error{BadOffset}!?Stop {
        const history = self.history;
        const in_end = self.in_end;
        const out_end = self.out_end;
        var in = self.in;
        var out = self.out;
        var count = self.count;
        var len = self.len;
        var distance = self.offset;
        defer self.in = in;
        defer self.out = out;
        step: switch (self.step) {
            .token => {
                self.step = .token;
                return if (in == in_end) .input else null;
            },
            .literal_length => while (true) {
                if (in == in_end) {
                    self.leave(.literal_length, count, len, 0);
                    return .input;
                }
                const more = in[0];
                in += 1;
                count = longer(count, more);
                if (more != 255) continue :step .literals;
            },
            .literals => {
                const given = left(in, in_end);
                const room = left(out, out_end);
                if (count <= @min(given, room)) {
                    if (count <= 16 and given >= 16 and room >= 16) {
                        put(Bytes16, out, in[0..16].*);
                    } else copyToEnd(out, in, count);
                    in += count;
                    out += count;
                    continue :step .distance;
                }
                const n = @min(given, room);
                copyToEnd(out, in, n);
                in += n;
                out += n;
                self.leave(.literals, count - n, len, 0);
                return if (n == given) .input else .output;
            },
            .distance => {
                if (left(in, in_end) < 2) {
                    self.leave(.distance, 0, len, 0);
                    if (in == in_end) return .input;
                    self.leave(.second_byte, 0, len, in[0]);
                    in += 1;
                    return .input;
                }
                distance = std.mem.readInt(u16, in[0..2], .little);
                in += 2;
                continue :step .reach;
            },
            .second_byte => {
                if (in == in_end) return .input;
                distance |= @as(usize, in[0]) << 8;
                in += 1;
                continue :step .reach;
            },
            .reach => {
                if (distance == 0 or distance > left(history, out)) continue :step .bad_offset;
                len += 4;
                if (len == 4 + 15) continue :step .match_length;
                continue :step .match;
            },
            .match_length => while (true) {
                if (in == in_end) {
                    self.leave(.match_length, 0, len, distance);
                    return .input;
                }
                const more = in[0];
                in += 1;
                len = longer(len, more);
                if (more != 255) continue :step .match;
            },
            .match => {
                const room = left(out, out_end);
                if (len <= room) {
                    if (len <= 16 and room >= 16) copyShort(16, out, distance) else repeatToEnd(out, distance, len);
                    out += len;
                    continue :step .token;
                }
                repeatToEnd(out, distance, room);
                out = out_end;
                self.leave(.match, 0, len - room, distance);
                return .output;
            },
            .bad_offset => return error.BadOffset,
        }
    }
};

inline fn roomy(in: [*]const u8, in_end: [*]const u8, out: [*]const u8, out_end: [*]const u8) bool {
    return left(in, in_end) >= INPUT_ROOM and left(out, out_end) >= OUTPUT_ROOM;
}

const More = struct { sum: usize, bytes: usize };

inline fn length(in: [*]const u8, in_end: [*]const u8) ?More {
    var sum: usize = 0;
    var bytes: usize = 0;
    while (true) {
        if (in + bytes == in_end) return null;
        const more = in[bytes];
        bytes += 1;
        sum = longer(sum, more);
        if (more != 255) return .{ .sum = sum, .bytes = bytes };
    }
}

inline fn longer(sum: usize, more: u8) usize {
    return if (@bitSizeOf(usize) < 64) @min(sum + more, LONGEST) else sum + more;
}

inline fn left(from: [*]const u8, to: [*]const u8) usize {
    return @intFromPtr(to) - @intFromPtr(from);
}

inline fn put(comptime T: type, to: [*]u8, bytes: T) void {
    @as(*align(1) volatile T, @ptrCast(to)).* = bytes;
}

inline fn copyShort(comptime most: usize, out: [*]u8, distance: usize) void {
    const from = out - distance;
    if (distance >= 8) {
        @branchHint(.likely);
        put(u64, out, @bitCast(from[0..8].*));
        put(u64, out + 8, @bitCast(from[8..16].*));
        if (most > 16) put(u16, out + 16, @bitCast(from[16..18].*));
        return;
    }
    const pattern = &PATTERNS[distance];
    const bytes = shuffle(from[0..16].*, pattern.order[0..16].*);
    put(Bytes16, out, bytes);
    if (most > 16) put(Bytes16, out + pattern.stride, bytes);
}

inline fn copyWide(to: [*]u8, from: [*]const u8, len: usize) void {
    var i: usize = 0;
    while (true) {
        const a: Bytes32 = from[i..][0..32].*;
        const b: Bytes32 = from[i + 32 ..][0..32].*;
        put(Bytes32, to + i, a);
        put(Bytes32, to + i + 32, b);
        i += LONG_ROOM;
        if (i >= len) return;
    }
}

inline fn copyLong(out: [*]u8, distance: usize, len: usize) void {
    const from = out - distance;
    if (distance >= 32 and len <= LONG_ROOM) {
        @branchHint(.likely);
        inline for (0..4) |k| put(Bytes16, out + 16 * k, from[16 * k ..][0..16].*);
        return;
    }
    if (distance >= LONG_ROOM) return copyWide(out, from, len);
    if (distance >= 32) {
        var i: usize = 0;
        while (i < len) : (i += 32) put(Bytes32, out + i, from[i..][0..32].*);
        return;
    }
    var unit: Bytes32 = undefined;
    var step = distance;
    if (distance >= 16) unit = from[0..32].* else {
        const pattern = &PATTERNS[distance];
        const halves: [2]Bytes16 = .{ shuffle(from[0..16].*, pattern.order[0..16].*), shuffle(from[0..16].*, pattern.order[16..32].*) };
        unit = @bitCast(halves);
        step = 32 / distance * distance;
    }
    var i: usize = 0;
    if (len >= 512 and 32 % distance == 0) {
        put(Bytes32, out, unit);
        i = std.mem.alignBackward(usize, (0 -% @intFromPtr(out)) % 32, distance);
    }
    while (i < len) : (i += 2 * step) {
        put(Bytes32, out + i, unit);
        put(Bytes32, out + i + step, unit);
    }
}

inline fn copyToEnd(to: [*]u8, from: [*]const u8, len: usize) void {
    const wide = if (len > 2 * LONG_ROOM) len - LONG_ROOM else 0;
    if (wide != 0) copyWide(to, from, wide);
    copyExact(32, to + wide, from + wide, len - wide);
}

inline fn repeatToEnd(out: [*]u8, distance: usize, len: usize) void {
    const wide = if (len > 2 * LONG_ROOM) len - LONG_ROOM else 0;
    if (wide != 0) copyLong(out, distance, wide);
    repeatExact(out + wide, distance, len - wide);
}

inline fn copyExact(comptime most: usize, to: [*]u8, from: [*]const u8, len: usize) void {
    if (len >= most) {
        const Wide = @Vector(most, u8);
        var i: usize = 0;
        while (i + most < len) : (i += most) put(Wide, to + i, from[i..][0..most].*);
        put(Wide, to + len - most, from[len - most ..][0..most].*);
    } else if (len >= 16) {
        put(Bytes16, to, from[0..16].*);
        put(Bytes16, to + len - 16, from[len - 16 ..][0..16].*);
    } else if (len >= 8) {
        put(u64, to, @bitCast(from[0..8].*));
        put(u64, to + len - 8, @bitCast(from[len - 8 ..][0..8].*));
    } else if (len >= 4) {
        put(u32, to, @bitCast(from[0..4].*));
        put(u32, to + len - 4, @bitCast(from[len - 4 ..][0..4].*));
    } else for (0..len) |i| put(u8, to + i, from[i]);
}

inline fn repeatExact(out: [*]u8, distance: usize, len: usize) void {
    const from = out - distance;
    if (distance >= @min(32, len)) return copyExact(32, out, from, len);
    if (distance >= 16) return copyExact(16, out, from, len);
    if (len < 16) {
        for (0..len) |i| put(u8, out + i, from[i]);
        return;
    }
    const unit = shuffle(from[0..16].*, PATTERNS[distance].order[0..16].*);
    const step = 16 / distance * distance;
    var i: usize = 0;
    while (i + 16 <= len) : (i += step) put(Bytes16, out + i, unit);
    copyExact(16, out + i, out + i - step, len - i);
}

const Pattern = struct { order: [32]u8, stride: usize };

const PATTERNS: [16]Pattern = patterns: {
    var patterns: [16]Pattern = @splat(.{ .order = @splat(0), .stride = 0 });
    for (patterns[1..], 1..) |*pattern, distance| {
        for (&pattern.order, 0..) |*place, i| place.* = if (i < distance) i else pattern.order[i - distance];
        pattern.stride = 8 / distance * distance;
    }
    break :patterns patterns;
};

const Plain = struct {
    fn block(input: []const u8, output: []u8) Error!usize {
        var in: usize = 0;
        var out: usize = 0;
        while (true) {
            const token = try next(input, &in);
            var count: usize = token >> 4;
            if (count == 15) count += try rest(input, &in);
            for (0..count) |_| {
                const byte = try next(input, &in);
                if (out == output.len) return error.OutputLimitExceeded;
                output[out] = byte;
                out += 1;
            }
            if (in == input.len) return out;
            const low = try next(input, &in);
            const distance = low | @as(usize, try next(input, &in)) << 8;
            if (distance == 0 or distance > out) return error.BadOffset;
            var len: usize = token & 15;
            if (len == 15) len += try rest(input, &in);
            for (0..len + 4) |_| {
                if (out == output.len) return error.OutputLimitExceeded;
                output[out] = output[out - distance];
                out += 1;
            }
        }
    }

    fn next(input: []const u8, in: *usize) error{Truncated}!u8 {
        if (in.* == input.len) return error.Truncated;
        defer in.* += 1;
        return input[in.*];
    }

    fn rest(input: []const u8, in: *usize) error{Truncated}!usize {
        var sum: usize = 0;
        while (true) {
            const more = try next(input, in);
            sum += more;
            if (more != 255) return sum;
        }
    }
};

const Built = struct {
    bytes: [8192]u8 = undefined,
    len: usize = 0,
    plain: usize = 0,

    fn fill(self: *Built, random: std.Random) void {
        self.len = 0;
        self.plain = 0;
        for (0..random.uintLessThan(usize, 9)) |_| {
            const count = any(random);
            const len = any(random);
            self.run(random, count, len);
            const distance = switch (random.uintLessThan(u8, 64)) {
                0 => 0,
                1 => self.plain + 1,
                else => 1 + random.uintLessThan(usize, @max(1, if (random.boolean()) @min(self.plain, 40) else self.plain)),
            };
            self.match(distance, len);
        }
        self.run(random, random.uintLessThan(usize, 40), 0);
    }

    fn any(random: std.Random) usize {
        return switch (random.uintLessThan(u8, 8)) {
            0 => 15 + random.uintLessThan(usize, 60),
            1 => 15 + random.uintLessThan(usize, 600),
            else => random.uintLessThan(usize, 15),
        };
    }

    fn run(self: *Built, random: std.Random, count: usize, len: usize) void {
        self.bytes[self.len] = @intCast(@as(usize, @min(count, 15)) << 4 | @as(usize, @min(len, 15)));
        self.len += 1;
        self.extend(count);
        random.bytes(self.bytes[self.len..][0..count]);
        self.len += count;
        self.plain += count;
    }

    fn match(self: *Built, distance: usize, len: usize) void {
        std.mem.writeInt(u16, self.bytes[self.len..][0..2], @intCast(distance), .little);
        self.len += 2;
        self.extend(len);
        self.plain += len + 4;
    }

    fn extend(self: *Built, value: usize) void {
        if (value < 15) return;
        var rest = value - 15;
        while (rest >= 255) : (rest -= 255) {
            self.bytes[self.len] = 255;
            self.len += 1;
        }
        self.bytes[self.len] = @intCast(rest);
        self.len += 1;
    }
};

test "[property] - [lz4 block]: built and damaged blocks give a plain decoder's bytes or error and touch nothing outside" {
    const page = std.heap.pageSize();
    const pages = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), 6 * std.heap.page_size_max);
    defer std.heap.page_allocator.free(pages);
    const barrier: []align(std.heap.page_size_min) u8 = @alignCast(pages[3 * std.heap.page_size_max ..][0..page]);
    try std.process.protectMemory(barrier, .{});
    defer std.process.protectMemory(barrier, .{ .read = true, .write = true }) catch unreachable;
    const before = pages[0 .. 3 * std.heap.page_size_max];
    const expected = try std.testing.allocator.alloc(u8, 12288);
    defer std.testing.allocator.free(expected);
    const actual = try std.testing.allocator.alloc(u8, 12288);
    defer std.testing.allocator.free(actual);
    var random = std.Random.DefaultPrng.init(78);
    const r = random.random();
    var built: Built = .{};

    for (0..3000) |round| {
        built.fill(r);
        const given = if (round % 4 == 1) r.uintLessThan(usize, built.len) else built.len;
        const input = before[before.len - given ..];
        @memcpy(input, built.bytes[0..given]);
        if (round % 3 == 0 and given != 0) for (0..1 + r.uintLessThan(usize, 2)) |_| {
            input[r.uintLessThan(usize, input.len)] = r.int(u8);
        };
        for ([_]usize{ built.plain, built.plain -| 1, built.plain + r.uintLessThan(usize, 80), r.uintLessThan(usize, built.plain + 1) }) |room| {
            const wanted = Plain.block(input, expected[0..room]);
            @memset(actual[room..][0..64], 0xA5);
            const got = block(input, actual[0..room]);
            try std.testing.expectEqual(wanted, got);
            if (wanted) |n| try std.testing.expectEqualSlices(u8, expected[0..n], actual[0..n]) else |_| {}
            for (actual[room..][0..64]) |byte| try std.testing.expectEqual(0xA5, byte);
        }
    }

    for (0..40) |more| {
        const input = before[before.len - (5 + more) ..];
        @memset(input, 0xFF);
        @memcpy(input[0..4], "\x1Fa\x01\x00");
        input[4 + more] = 0;
        const plain = 1 + 19 + 255 * more;
        try std.testing.expectError(error.Truncated, block(input, actual[0 .. plain + 100]));
        try std.testing.expectError(error.Truncated, block(input, actual[0..plain]));
        try std.testing.expectError(error.OutputLimitExceeded, block(input, actual[0 .. plain - 1]));
    }
}

test "[failure] - [lz4 block]: each fault has its error, and what only writers must not do is accepted" {
    const Case = struct { input: []const u8, room: usize = 64, result: Error!usize };
    for ([_]Case{
        .{ .input = "", .result = error.Truncated },
        .{ .input = "\x00", .result = 0 },
        .{ .input = "\x00", .room = 0, .result = 0 },
        .{ .input = "\x30abc", .result = 3 },
        .{ .input = "\x3Fabc", .result = 3 },
        .{ .input = "\x30abc", .room = 2, .result = error.OutputLimitExceeded },
        .{ .input = "\x40abc", .result = error.Truncated },
        .{ .input = "\x40abc", .room = 3, .result = error.Truncated },
        .{ .input = "\x40abc", .room = 2, .result = error.OutputLimitExceeded },
        .{ .input = &("\x1Fa\x01\x00".* ++ @as([16]u8, @splat(0xFF)) ++ "\x00".*), .result = error.OutputLimitExceeded },
        .{ .input = "\xF0", .result = error.Truncated },
        .{ .input = "\xF0\xFF", .result = error.Truncated },
        .{ .input = "\x10a\x01", .result = error.Truncated },
        .{ .input = "\x10a\x01\x00", .result = error.Truncated },
        .{ .input = "\x1Fa\x01\x00\xFF", .result = error.Truncated },
        .{ .input = "\x10a\x00\x00\x00", .result = error.BadOffset },
        .{ .input = "\x10a\x02\x00\x00", .result = error.BadOffset },
        .{ .input = "\x1Fa\x02\x00", .result = error.BadOffset },
        .{ .input = "\x10a\x01\x00\x00", .result = 5 },
        .{ .input = "\x10a\x01\x00\x00", .room = 5, .result = 5 },
        .{ .input = "\x10a\x01\x00\x00", .room = 4, .result = error.OutputLimitExceeded },
        .{ .input = "\x10a\x01\x00\x10b", .result = 6 },
    }) |case| {
        var output: [64]u8 = undefined;
        try std.testing.expectEqual(case.result, block(case.input, output[0..case.room]));
    }
}

test "[edge] - [lz4 block]: lengths around each further byte are read whole, near the end of a block and far from it" {
    var random = std.Random.DefaultPrng.init(15);
    const r = random.random();
    var built: Built = .{};
    var expected: [2048]u8 = undefined;
    var actual: [2048]u8 = undefined;
    for ([_]usize{ 0, 12, 13, 14, 15, 16, 268, 269, 270, 271, 523, 524, 525, 526 }) |value| {
        for ([_][2]usize{ .{ value, 0 }, .{ 1, value }, .{ value, value } }) |lengths| {
            for ([_]usize{ 0, 5, 120 }) |last| {
                built.len = 0;
                built.plain = 0;
                built.run(r, 9, lengths[1]);
                built.match(9, lengths[1]);
                built.run(r, lengths[0], lengths[1]);
                built.match(1, lengths[1]);
                built.run(r, last, 0);
                const n = try Plain.block(built.bytes[0..built.len], &expected);
                try std.testing.expectEqual(built.plain, n);
                try std.testing.expectEqual(n, try block(built.bytes[0..built.len], actual[0..n]));
                try std.testing.expectEqualSlices(u8, expected[0..n], actual[0..n]);
            }
        }
    }
}

test "[edge] - [lz4 block]: a length past the largest usize of a 32-bit system is too long and not short again" {
    if (@bitSizeOf(usize) > 32) return error.SkipZigTest;
    const wraps_to_zero = std.math.maxInt(u32) / 255;
    const input = try std.testing.allocator.alloc(u8, 4 + wraps_to_zero + 1 + 20);
    defer std.testing.allocator.free(input);
    var output: [256]u8 = undefined;

    @memset(input, 0xFF);
    input[1 + wraps_to_zero] = 1;
    try std.testing.expectError(error.Truncated, block(input[0 .. 1 + wraps_to_zero + 1 + 20], &output));

    @memset(input, 0xFF);
    @memcpy(input[0..4], "\x1Fa\x01\x00");
    input[4 + wraps_to_zero] = 1;
    try std.testing.expectError(error.OutputLimitExceeded, block(input, &output));
}
