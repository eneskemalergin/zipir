//! The fast decoder of raw Snappy elements. `run` decodes a block of `size` plain bytes into `output`, which is also
//! the history, and returns whether it did. `false` names no fault: the caller then decodes the block again, exactly.
//! The buffers must not overlap; nothing outside them is read or written; `output` past `size` is unspecified, and all
//! of it after `false`. What bounds a Snappy decoder is the way from one tag to the next. So `build` reads every byte
//! of a window as if a copy started there, before anyone knows which bytes are tags, and `walk` then steps from copy
//! to copy with one load each, taking the short literal after a copy along. An offset of 0 in the index stops the walk:
//! at literals, at copies with a four-byte offset, and at the window's end. So does a copy that reads what is not
//! written yet, its own bytes or the literal before it, and one too long for the current `Width`. Those are decoded one
//! at a time. The last input is decoded from `front`, padded with bytes that stop the walk, and the last output into
//! `back`, so neither end needs a loop of its own. `copyExact` copies between ranges that do not overlap.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("kernel_options");
const cpu = @import("cpu.zig");
const shuffle = @import("shuffle.zig").shuffle;

extern fn zipir_snappy_loop_x86_avx2_run([*]const u8, usize, [*]u8, usize, usize) callconv(.c) bool;

pub fn run(input: []const u8, output: []u8, size: usize) bool {
    if (options.snappy_loop_x86_avx2 != .object or !cpu.has(.{ .avx2 = true })) return decode(input, output, size);
    return zipir_snappy_loop_x86_avx2_run(input.ptr, input.len, output.ptr, output.len, size);
}

const WINDOW = 512;
const STEP_MAX = 64;
const INPUT_ROOM = 128;
const OUTPUT_ROOM = 256;
const HISTORY = 1024;
const SHORT_LITERAL_MAX = 60;
const LITERAL_READ = 9;
const LONG_COPY = 4096;

const Bytes16 = @Vector(16, u8);
const Bytes32 = @Vector(32, u8);

const Index = struct {
    step: [WINDOW + STEP_MAX]u8 align(64),
    length: [WINDOW + STEP_MAX]u8 align(64),
    literal: [WINDOW + STEP_MAX]u8 align(64),
    offset: [WINDOW + STEP_MAX]u16 align(64),
};

pub fn decode(input: []const u8, output: []u8, size: usize) bool {
    var index: Index = undefined;
    var front: [WINDOW + 2 * INPUT_ROOM]u8 = undefined;
    var back: [HISTORY + 2 * OUTPUT_ROOM]u8 = undefined;
    var block: Block = .init(input, output, size);
    var width: Width = .{};
    while (block.rest != 0) {
        if (passed(block.place.out, block.out_end)) return false;
        if (block.rest < WINDOW + INPUT_ROOM and !block.in_front) block.moveInput(&front);
        if (block.in[0] & 3 == 0) {
            if (!block.leadingLiteral()) return false;
            continue;
        }
        const count = @min(WINDOW, (block.rest + 32) & ~@as(usize, 31));
        if (!block.in_front) prefetch(block.in + WINDOW);
        build(&index, block.in, count);
        @memset(index.offset[count..][0..STEP_MAX], 0);
        @memset(index.length[count..][0..STEP_MAX], 1);
        width.narrow();
        block.place.at = 0;
        block.place.literal = 0;
        while (true) {
            const stopped = switch (width.now) {
                .narrow => walk(16, &index, block.in, block.base, block.last, &block.place),
                .middle => walk(32, &index, block.in, block.base, block.last, &block.place),
                .wide => walk(64, &index, block.in, block.base, block.last, &block.place),
            };
            if (!stopped) {
                @branchHint(.unlikely);
                if (block.in_back or block.roomy) return false;
                block.moveOutput(&back);
                continue;
            }
            switch (block.element(&index, count, &width)) {
                .done => {},
                .window_end => break,
                .wrong => return false,
            }
        }
        if (!block.endWindow()) return false;
    }
    return block.finish(output[0..size]);
}

const Place = struct { at: usize, out: [*]u8, literal: usize };

const Block = struct {
    in: [*]const u8,
    rest: usize,
    in_front: bool,
    start: [*]const u8,
    base: [*]u8,
    older: [*]const u8,
    kept: usize,
    in_back: bool,
    roomy: bool,
    out_end: [*]u8,
    last: usize,
    place: Place,

    const Outcome = enum { done, window_end, wrong };

    inline fn init(input: []const u8, output: []u8, size: usize) Block {
        const out_end = output.ptr + size;
        const roomy = output.len - size >= OUTPUT_ROOM;
        return .{
            .in = input.ptr,
            .rest = input.len,
            .in_front = false,
            .start = output.ptr,
            .base = output.ptr,
            .older = output.ptr,
            .kept = 0,
            .in_back = false,
            .roomy = roomy,
            .out_end = out_end,
            .last = @intFromPtr(out_end) - if (roomy) 0 else @min(size + 1, OUTPUT_ROOM),
            .place = .{ .at = 0, .out = output.ptr, .literal = 0 },
        };
    }

    inline fn moveInput(self: *Block, front: *[WINDOW + 2 * INPUT_ROOM]u8) void {
        copyExact(front, self.in, self.rest);
        @memset(front[self.rest..][0..INPUT_ROOM], 0xff);
        self.in = front;
        self.in_front = true;
    }

    inline fn moveOutput(self: *Block, back: *[HISTORY + 2 * OUTPUT_ROOM]u8) void {
        self.kept = @min(self.place.out - self.start, HISTORY);
        self.older = self.place.out - self.kept;
        const left: usize = self.out_end - self.place.out;
        copyExact(back, self.older, self.kept);
        self.base = back;
        self.place.out = self.base + self.kept;
        self.out_end = self.place.out + left;
        self.last = @intFromPtr(self.out_end);
        self.in_back = true;
    }

    inline fn leadingLiteral(self: *Block) bool {
        const literal = literalAt(self.in);
        const size = literal.head +| literal.len;
        if (size > self.rest or literal.len > self.out_end - self.place.out) return false;
        copyExact(self.place.out, self.in + literal.head, literal.len);
        self.place.out += literal.len;
        self.in += size;
        self.rest -= size;
        return true;
    }

    inline fn element(self: *Block, index: *const Index, count: usize, width: *Width) Outcome {
        const at = self.place.at;
        const literal = self.place.literal;
        const source = self.in + at - literal;
        const to = self.place.out + literal;
        if (passed(to, self.out_end)) return .wrong;
        var length: usize = index.length[at];
        var offset: usize = index.offset[at];
        var step: usize = index.step[at];
        var after: usize = index.literal[at];
        if (offset == 0) {
            if (at >= count or at >= self.rest) return .window_end;
            const kind = self.in[at] & 3;
            if (kind == 0) return self.longLiteral(count);
            if (kind != 3) return .wrong;
            offset = std.mem.readInt(u32, self.in[at + 1 ..][0..4], .little);
            if (offset == 0) return .wrong;
            length = (self.in[at] >> 2) + 1;
            step = 5;
            after = 0;
        }
        const near: usize = to - self.base;
        if (offset > literal and offset > near + (self.older - self.start)) return .wrong;
        const written = if (offset <= near) to - offset else self.older - (offset - near);
        const from = if (offset <= literal) self.in + at - offset else written;
        self.place = .{ .at = at + step, .out = to + length, .literal = after };
        if (offset < length) {
            move(64, to - literal, source);
            if (offset > 16) {
                inline for (0..4) |i| move(16, to + 16 * i, to - offset + 16 * i);
                return .done;
            }
            const last_bytes = offset > literal and near >= 16;
            var pattern: Pattern = if (last_bytes) .ending(to, offset) else .starting(from, offset);
            pattern.write64(to);
            if (length != 64 or step != 3) return .done;
            return self.run(&pattern, count);
        }
        if (offset > literal and offset < literal + length) {
            move(64, to - literal, source);
            move(64, to, from);
            return .done;
        }
        const half: Bytes32 = from[0..32].*;
        const other: Bytes32 = from[32..64].*;
        move(64, to - literal, source);
        to[0..32].* = half;
        to[32..64].* = other;
        width.widen(literal + length);
        return .done;
    }

    inline fn longLiteral(self: *Block, count: usize) Outcome {
        const at = self.place.at;
        const to = self.place.out + self.place.literal;
        move(64, self.place.out, self.in + at - self.place.literal);
        const literal = literalAt(self.in + at);
        const size = literal.head +| literal.len;
        if (size > self.rest - at or literal.len > self.out_end - to) return .wrong;
        const from = self.in + at + literal.head;
        if (literal.len <= 64) move(64, to, from) else copyExact(to, from, literal.len);
        self.place = .{ .at = at + size, .out = to + literal.len, .literal = 0 };
        return if (self.place.at >= count) .window_end else .done;
    }

    inline fn run(self: *Block, pattern: *Pattern, count: usize) Outcome {
        const tag = std.mem.readInt(u32, (self.in + self.place.at - 3)[0..4], .little) & 0xffffff;
        var at = self.place.at;
        var out = self.place.out;
        while (at + 4 <= self.rest and @intFromPtr(out) <= self.last + 64) : (at += 3) {
            if (std.mem.readInt(u32, self.in[at..][0..4], .little) & 0xffffff != tag) break;
            pattern.write64(out);
            out += 64;
        }
        self.place.at = at;
        self.place.out = out;
        return if (at >= count + STEP_MAX) .window_end else .done;
    }

    inline fn endWindow(self: *Block) bool {
        const place = &self.place;
        if (place.at > self.rest) return false;
        if (place.literal > 0) {
            move(64, place.out, self.in + place.at - place.literal);
            place.out += place.literal;
        }
        self.in += place.at;
        self.rest -= place.at;
        return true;
    }

    inline fn finish(self: *Block, output: []u8) bool {
        if (self.place.out != self.out_end) return false;
        if (!self.in_back) return true;
        const from = self.base + self.kept;
        const len: usize = self.out_end - from;
        copyExact(output[output.len - len ..].ptr, from, len);
        return true;
    }
};

const Width = struct {
    now: enum(u2) { narrow, middle, wide } = .middle,
    hold: usize = 8,
    patience: usize = 4,
    over_16: usize = 0,
    over_32: usize = 0,

    const OVER_16_MAX = 8;
    const OVER_32_MAX = 3;
    const PATIENCE_MAX = 64;

    inline fn narrow(self: *Width) void {
        self.over_16 = 0;
        self.over_32 = 0;
        if (self.hold > 0) {
            self.hold -= 1;
        } else if (self.now != .narrow) {
            self.now = @enumFromInt(@intFromEnum(self.now) - 1);
        }
    }

    inline fn widen(self: *Width, total: usize) void {
        if (total > 32) self.over_32 += 1 else if (total > 16) self.over_16 += 1;
        if (self.now == .wide or (self.over_32 < OVER_32_MAX and self.over_16 < OVER_16_MAX)) return;
        self.now = if (self.over_32 == OVER_32_MAX) .wide else .middle;
        self.over_16 = 0;
        self.over_32 = 0;
        self.hold = self.patience;
        self.patience = @min(2 * self.patience, PATIENCE_MAX);
    }
};

inline fn passed(out: [*]const u8, end: [*]const u8) bool {
    return @intFromPtr(out) > @intFromPtr(end);
}

inline fn prefetch(from: [*]const u8) void {
    inline for (1..WINDOW / 64 + 1) |line| @prefetch(@as(*const u8, @ptrFromInt(@intFromPtr(from) + 64 * line)), .{});
}

inline fn walk(
    comptime width: usize,
    index: *const Index,
    in: [*]const u8,
    base: [*]u8,
    last: usize,
    place: *Place,
) bool {
    var hole: [64]u8 align(64) = undefined;
    const unused = opaqueValue(@as([*]u8, &hole));
    var hop: Hop = .{ .at = place.at, .step = index.step[place.at] };
    var out = place.out;
    var literal = place.literal;
    defer place.* = .{ .at = hop.at, .out = out, .literal = literal };
    while (@intFromPtr(out) <= last) {
        inline for (0..2) |_| {
            const length: usize = index.length[hop.at];
            const offset: usize = index.offset[hop.at];
            const total = literal + length;
            const to = out + literal;
            const from_address = @intFromPtr(to) -% offset;
            if (offset < total) {
                @branchHint(.unlikely);
                return true;
            }
            keepBranch();
            if (total > width) {
                @branchHint(.unlikely);
                return true;
            }
            keepBranch();
            if (from_address < @intFromPtr(base)) {
                @branchHint(.unlikely);
                return true;
            }
            keepBranch();
            const from: [*]const u8 = @ptrFromInt(from_address);
            const source = in + hop.at - literal;
            const spot = opaqueValue(pick([*]u8, literal == 0, unused, out));
            if (width == 64) {
                if (literal > 32) {
                    @branchHint(.unlikely);
                    return true;
                }
                const half: Bytes32 = from[0..32].*;
                const other: Bytes32 = from[32..64].*;
                move(32, spot, source);
                to[0..32].* = half;
                opaqueValue(pick([*]u8, length <= 32, unused, to + 32))[0..32].* = other;
            } else {
                const bytes: @Vector(width, u8) = from[0..width].*;
                move(width, spot, source);
                to[0..width].* = bytes;
            }
            literal = index.literal[hop.at];
            hop = hop.next(&index.step);
            out = to + length;
        }
    }
    return false;
}

const Hop = struct {
    at: usize,
    step: usize,

    inline fn next(self: Hop, steps: [*]const u8) Hop {
        var at = self.at;
        var step = self.step;
        if (NATIVE and builtin.cpu.arch == .x86_64) {
            asm volatile (
                \\addq %[step], %[at]
                \\movzbl (%[steps],%[at]), %[step:k]
                : [at] "+r" (at),
                  [step] "+r" (step),
                : [steps] "r" (steps),
                : .{ .memory = true });
        } else {
            at += step;
            step = steps[at];
        }
        return .{ .at = at, .step = step };
    }
};

noinline fn build(index: *Index, in: [*]const u8, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 32) {
        const tag = load(in + i);
        const low = load(in + i + 1);
        const third = load(in + i + 2);
        const kind = tag & all(3);
        const upper = tag >> all(2);
        const near = kind == all(1);
        const length = @select(u8, near, (upper & all(7)) + all(4), upper + all(1));
        const high = @select(u8, near, tag >> all(5), third);
        const next = @select(u8, near, third, load(in + i + 3));
        const short = flag(next & all(3) == all(0)) & flag(next < all(4 * SHORT_LITERAL_MAX));
        const literal_step = ((next >> all(2)) + all(2)) & short;
        const copy = flag((tag +% all(1)) & all(2) != all(0));
        save(index.step[i..].ptr, literal_step + kind + all(1));
        save(index.literal[i..].ptr, literal_step -| all(1));
        save(index.length[i..].ptr, length);
        const offsets: [*]u8 = @ptrCast(index.offset[i..].ptr);
        save(offsets, @shuffle(u8, low & copy, high & copy, INTERLEAVE[0..32].*));
        save(offsets + 32, @shuffle(u8, low & copy, high & copy, INTERLEAVE[32..64].*));
    }
}

const INTERLEAVE: [64]i32 = blk: {
    var mask: [64]i32 = undefined;
    const low = @intFromBool(builtin.cpu.arch.endian() == .big);
    for (0..32) |i| {
        mask[2 * i + low] = i;
        mask[2 * i + 1 - low] = ~@as(i32, i);
    }
    break :blk mask;
};

const Repeat = struct {
    first: [17][16]u8 = @splat(@splat(0)),
    next: [17][16]u8 = @splat(@splat(0)),
    last: [17][16]u8 = @splat(@splat(0)),
};

const REPEAT: Repeat = blk: {
    @setEvalBranchQuota(4000);
    var tables: Repeat = .{};
    for (1..17) |offset| {
        for (0..16) |i| {
            tables.first[offset][i] = i % offset;
            tables.next[offset][i] = (i + 16) % offset;
            tables.last[offset][i] = 16 - offset + i % offset;
        }
    }
    break :blk tables;
};

const NATIVE = options.kernel_backend != .portable and builtin.zig_backend == .stage2_llvm;

const SHUFFLE = @import("shuffle.zig").NATIVE;

const Pattern = struct {
    bytes: Bytes16,
    offset: usize,

    inline fn starting(from: [*]const u8, offset: usize) Pattern {
        const whole = !SHUFFLE and @popCount(offset) == 1;
        const bytes = if (whole) repeated(from, offset) else shuffle(from[0..16].*, REPEAT.first[offset]);
        return .{ .offset = offset, .bytes = bytes };
    }

    inline fn ending(end: [*]const u8, offset: usize) Pattern {
        if (!SHUFFLE and @popCount(offset) == 1) return starting(end - offset, offset);
        return .{ .offset = offset, .bytes = shuffle((end - 16)[0..16].*, REPEAT.last[offset]) };
    }

    inline fn write64(self: *Pattern, to: [*]u8) void {
        const steady = !SHUFFLE and @popCount(self.offset) == 1;
        inline for (0..4) |i| {
            const spot: *align(1) volatile Bytes16 = @ptrCast(to + 16 * i);
            spot.* = self.bytes;
            if (!steady) self.bytes = shuffle(self.bytes, REPEAT.next[self.offset]);
        }
    }
};

inline fn repeated(from: [*]const u8, offset: usize) Bytes16 {
    const native = builtin.cpu.arch.endian();
    const word: u64 = switch (offset) {
        1 => from[0] * @as(u64, 0x0101_0101_0101_0101),
        2 => std.mem.readInt(u16, from[0..2], native) * @as(u64, 0x0001_0001_0001_0001),
        4 => std.mem.readInt(u32, from[0..4], native) * @as(u64, 0x0000_0001_0000_0001),
        8 => std.mem.readInt(u64, from[0..8], native),
        else => return from[0..16].*,
    };
    return @bitCast(@as(@Vector(2, u64), @splat(word)));
}

const Literal = struct { head: usize, len: usize };

inline fn literalAt(in: [*]const u8) Literal {
    const upper: usize = in[0] >> 2;
    const extra = upper -| (SHORT_LITERAL_MAX - 1);
    const bytes = std.mem.readInt(u64, in[1..LITERAL_READ], .little);
    const long: usize = @intCast(bytes & ((@as(u64, 1) << @intCast(8 * extra)) - 1));
    return .{ .head = 1 + extra, .len = opaqueValue(pick(usize, extra == 0, upper, long)) +| 1 };
}

pub inline fn copyExact(to: [*]u8, from: [*]const u8, len: usize) void {
    if (len >= LONG_COPY) {
        @memcpy(to[0..len], from[0..len]);
    } else if (len >= 32) {
        var i: usize = 0;
        while (i + 32 <= len) : (i += 32) put(32, to + i, from + i);
        put(32, to + len - 32, from + len - 32);
    } else if (len >= 16) {
        put(16, to, from);
        put(16, to + len - 16, from + len - 16);
    } else if (len >= 8) {
        put(8, to, from);
        put(8, to + len - 8, from + len - 8);
    } else if (len >= 4) {
        put(4, to, from);
        put(4, to + len - 4, from + len - 4);
    } else {
        for (0..len) |i| put(1, to + i, from + i);
    }
}

inline fn put(comptime len: usize, to: [*]u8, from: [*]const u8) void {
    const Unit = switch (len) {
        1 => u8,
        4 => u32,
        8 => u64,
        else => @Vector(len, u8),
    };
    const bytes: *align(1) const Unit = @ptrCast(from);
    const spot: *align(1) volatile Unit = @ptrCast(to);
    spot.* = bytes.*;
}

inline fn move(comptime len: usize, to: [*]u8, from: [*]const u8) void {
    if (len == 64) {
        const half: Bytes32 = from[0..32].*;
        const other: Bytes32 = from[32..64].*;
        to[0..32].* = half;
        to[32..64].* = other;
    } else {
        to[0..len].* = @as(@Vector(len, u8), from[0..len].*);
    }
}

inline fn load(from: [*]const u8) Bytes32 {
    const bytes: *align(1) const volatile Bytes32 = @ptrCast(from);
    return bytes.*;
}

inline fn save(to: [*]u8, bytes: Bytes32) void {
    const spot: *align(1) volatile Bytes32 = @ptrCast(to);
    spot.* = bytes;
}

inline fn all(byte: u8) Bytes32 {
    return @splat(byte);
}

inline fn flag(condition: @Vector(32, bool)) Bytes32 {
    return @select(u8, condition, all(0xff), all(0));
}

inline fn pick(T: type, condition: bool, yes: T, no: T) T {
    if (condition) {
        @branchHint(.unpredictable);
        return yes;
    }
    return no;
}

inline fn keepBranch() void {
    if (builtin.zig_backend == .stage2_llvm) asm volatile ("");
}

inline fn opaqueValue(value: anytype) @TypeOf(value) {
    if (builtin.zig_backend != .stage2_llvm) return value;
    return asm (""
        : [out] "=r" (-> @TypeOf(value)),
        : [in] "0" (value),
    );
}
