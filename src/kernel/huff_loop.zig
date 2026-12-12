//! The DEFLATE fast decode loop as a leaf routine: it decodes from `State` while one worst-case step fits in both
//! buffers and reports why it stopped. A build whose target lacks SSE4.1, BMI1 or BMI2 also carries the loop compiled
//! with them and takes that copy when the running CPU has them. Table entries are libdeflate's (MIT; notice in
//! `NOTICE`): low byte the bits to consume, bits 8 to 11 the code length, bit 31 a literal in bits 16 to 23, and with
//! `PAIR` a second literal in bits 8 to 15 and the first code's length in bits 24 to 27. With `Pairs.lengths` a length
//! entry may also carry a literal below 128 in bits 24 to 30 that comes before it, flagged by bit 14, which the match
//! path stores without a branch; that mode needs one more byte of room. `copyMatch` writes at most 31 bytes past a
//! match; its one split is at distance 8, because arrays of 8-byte numbers mix distances of 8, 16 and more. The caller
//! assumes nothing about `out[0..]` past the returned position. The loop's speed depends on where its code falls in
//! cache lines, so each function that holds a copy is aligned to `LINE` and starts with `anchor` at the offset that
//! suits its code: then no change to the code around it can move it.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("kernel_options");
const cpu = @import("cpu.zig");

extern fn zipir_huff_loop_x86_bmi2_run(state: *State, variant: u32) callconv(.c) u32;

pub const LINE = 64;

pub inline fn anchor(comptime offset: u6) void {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.zig_backend != .stage2_llvm) return;
    asm volatile (std.fmt.comptimePrint(".nops {d}", .{offset}));
}

pub const LIT_TABLEBITS = 11;
pub const DIST_TABLEBITS = 8;

pub const LITERAL: u32 = 0x8000_0000;
pub const EXCEPTIONAL: u32 = 0x8000;
pub const SUBTABLE: u32 = 0x4000;
pub const END_OF_BLOCK: u32 = 0x2000;
pub const PAIR: u32 = 0x4000_0000;

pub const ROOM = 2 + 2 + 258 + 31;

pub const Pairs = enum(u2) { none, literals, lengths };

pub fn room(comptime pairs: Pairs) usize {
    return if (pairs == .lengths) ROOM + 1 else ROOM;
}

pub const READ = (63 + 2 * LIT_TABLEBITS + 20 + 28 + 7) / 8 + 8;

pub const State = extern struct {
    src: [*]const u8,
    src_len: usize,
    at: usize,
    out: [*]u8,
    out_len: usize,
    out_pos: usize,
    lit: [*]const u32,
    dist: [*]const u32,
    mask: u64,
    history: u64,
    bits: u64,
    nbits: u32,
};

pub const Result = enum(u32) { more, end, bad_symbol, bad_distance };

pub const HAS_BACKEND = options.huff_loop_x86_bmi2 == .object;

pub fn useBackend() bool {
    return cpu.has(.{ .sse4_1 = true, .bmi = true, .bmi2 = true });
}

pub fn backend(state: *State, comptime full_history: bool, comptime pairs: Pairs) Error!bool {
    const variant = @as(u32, @intFromBool(full_history)) | @as(u32, @intFromEnum(pairs)) << 1;
    return switch (@as(Result, @enumFromInt(zipir_huff_loop_x86_bmi2_run(state, variant)))) {
        .more => false,
        .end => true,
        .bad_symbol => error.BadSymbol,
        .bad_distance => error.BadDistance,
    };
}

pub inline fn varbits(word: u64, count: u32) u64 {
    return word & ((@as(u64, 1) << @as(u6, @truncate(count))) - 1);
}

pub inline fn subtableEntry(table: [*]const u32, entry: u32, bits: u64) u32 {
    return table[(entry >> 16) + @as(u32, @intCast(varbits(bits, (entry >> 8) & 0x3f)))];
}

inline fn putLiteral(out: [*]u8, entry: anytype, comptime pairs: Pairs) [*]u8 {
    if (pairs == .none) {
        out[0] = entry;
        return out + 1;
    }
    std.mem.writeInt(u16, out[0..2], @truncate(entry >> 8), .big);
    return out + (entry >> 30) - 1;
}

const SHUFFLE = options.kernel_backend != .portable and builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .ssse3);

const Unit = if (SHUFFLE) [16]u8 else [8]u8;

const STEP: [8]u8 = blk: {
    var steps: [8]u8 = @splat(0);
    for (steps[1..], 1..) |*step, distance| step.* = @sizeOf(Unit) / distance * distance;
    break :blk steps;
};

const ORDER: [8][16]u8 = blk: {
    var orders: [8][16]u8 = @splat(@splat(0));
    for (orders[1..], 1..) |*order, distance| for (order, 0..) |*from, at| {
        from.* = at % distance;
    };
    break :blk orders;
};

const SPREAD: [8]u64 = blk: {
    var factors: [8]u64 = @splat(0);
    for (factors[1..], 1..) |*factor, distance| for (0..8) |byte| {
        if (byte % distance == 0) factor.* |= 1 << (8 * byte);
    };
    break :blk factors;
};

inline fn repeated(src: [*]const u8, distance: usize) Unit {
    if (SHUFFLE) return shuffle(src[0..16].*, ORDER[distance]);
    const period = std.mem.readInt(u64, src[0..8], .little) & ((@as(u64, 1) << @intCast(8 * distance)) - 1);
    var unit: Unit = undefined;
    std.mem.writeInt(u64, &unit, period *% SPREAD[distance], .little);
    return unit;
}

inline fn shuffle(bytes: @Vector(16, u8), order: @Vector(16, u8)) @Vector(16, u8) {
    if (comptime std.Target.x86.featureSetHas(builtin.cpu.features, .avx)) return asm ("vpshufb %[order], %[bytes], %[out]"
        : [out] "=x" (-> @Vector(16, u8)),
        : [bytes] "x" (bytes),
          [order] "x" (order),
    );
    return asm ("pshufb %[order], %[out]"
        : [out] "=x" (-> @Vector(16, u8)),
        : [_] "0" (bytes),
          [order] "x" (order),
    );
}

inline fn copyMatch(start: [*]u8, distance: usize, length: usize) void {
    const end = start + length;
    if (distance >= 8) {
        const from: [*]const u8 = start - distance;
        inline for (.{ 0, 8, 16, 24 }) |at| start[at..][0..8].* = from[at..][0..8].*;
        var dst = start + 32;
        var src: [*]const u8 = dst - if (distance < 16) 2 * distance else distance;
        while (@intFromPtr(dst) < @intFromPtr(end)) {
            inline for (0..2) |_| {
                dst[0..16].* = src[0..16].*;
                src += 16;
                dst += 16;
            }
        }
        return;
    }
    const unit = repeated(start - distance, distance);
    const step: usize = STEP[distance];
    var dst = start;
    inline for (0..2) |_| {
        dst[0..@sizeOf(Unit)].* = unit;
        dst += step;
    }
    while (@intFromPtr(dst) < @intFromPtr(end)) {
        @branchHint(.unlikely);
        dst[0..@sizeOf(Unit)].* = unit;
        dst += step;
    }
}

pub const Error = error{ BadSymbol, BadDistance };

pub fn run(
    ctx: anytype,
    lit_in: [*]const u32,
    dist_in: [*]const u32,
    mask_in: u64,
    comptime full_history: bool,
    comptime pairs: Pairs,
) Error!bool {
    const br = ctx.br;
    const output = ctx.out;
    const input = br.src;
    if (output.len - ctx.out_pos < room(pairs) or input.len - br.i < READ or br.nbits >= 64) return false;
    var bitbuf = br.bits;
    var bitsleft: u32 = br.nbits;
    var in: [*]const u8 = input.ptr + br.i;
    const in_stop: [*]const u8 = input.ptr + (input.len - READ);
    var out: [*]u8 = output.ptr + ctx.out_pos;
    const out_start = out;
    const out_stop: [*]u8 = output.ptr + (output.len - room(pairs));
    const history = ctx.position() - ctx.stream_start;
    const lit = lit_in;
    const dist = dist_in;
    const mask = mask_in;
    const Held = if (pairs != .none) u32 else u8;
    defer {
        br.bits = bitbuf;
        br.nbits = bitsleft & 0xff;
        br.i = @intFromPtr(in) - @intFromPtr(input.ptr);
        ctx.out_pos = @intFromPtr(out) - @intFromPtr(output.ptr);
    }
    bitbuf |= std.mem.readInt(u64, in[0..8], .little) << @as(u6, @truncate(bitsleft));
    in += 7 - ((bitsleft >> 3) & 7);
    bitsleft |= 56;
    var entry = lit[@intCast(bitbuf & mask)];
    while (@intFromPtr(in) <= @intFromPtr(in_stop) and @intFromPtr(out) <= @intFromPtr(out_stop)) {
        var saved = bitbuf;
        bitbuf >>= @as(u6, @truncate(entry));
        bitsleft -%= entry;
        if (entry & LITERAL != 0) {
            var literal: Held = if (pairs != .none) entry else @truncate(entry >> 16);
            entry = lit[@intCast(bitbuf & mask)];
            saved = bitbuf;
            bitbuf >>= @as(u6, @truncate(entry));
            bitsleft -%= entry;
            out = putLiteral(out, literal, pairs);
            if (entry & LITERAL != 0) {
                literal = if (pairs != .none) entry else @truncate(entry >> 16);
                entry = lit[@intCast(bitbuf & mask)];
                saved = bitbuf;
                bitbuf >>= @as(u6, @truncate(entry));
                bitsleft -%= entry;
                out = putLiteral(out, literal, pairs);
                if (entry & LITERAL != 0) {
                    literal = if (pairs != .none) entry else @truncate(entry >> 16);
                    entry = lit[@intCast(bitbuf & mask)];
                    bitbuf |= std.mem.readInt(u64, in[0..8], .little) << @as(u6, @truncate(bitsleft));
                    in += 7 - ((bitsleft >> 3) & 7);
                    bitsleft |= 56;
                    out = putLiteral(out, literal, pairs);
                    continue;
                }
            }
        }
        if (entry & EXCEPTIONAL != 0) {
            if (entry & SUBTABLE == 0) {
                if (entry & END_OF_BLOCK != 0) return true;
                return error.BadSymbol;
            }
            entry = subtableEntry(lit, entry, bitbuf);
            saved = bitbuf;
            bitbuf >>= @as(u6, @truncate(entry));
            bitsleft -%= entry;
            if (entry & LITERAL != 0) {
                const byte: u8 = @truncate(entry >> 16);
                entry = lit[@intCast(bitbuf & mask)];
                bitbuf |= std.mem.readInt(u64, in[0..8], .little) << @as(u6, @truncate(bitsleft));
                in += 7 - ((bitsleft >> 3) & 7);
                bitsleft |= 56;
                out[0] = byte;
                out += 1;
                continue;
            }
            if (entry & EXCEPTIONAL != 0) {
                if (entry & END_OF_BLOCK != 0) return true;
                return error.BadSymbol;
            }
        }
        const base = if (pairs == .lengths)
            (entry >> 16) & (@as(u32, 0x1ff) >> @as(u5, @intCast((entry >> 14) & 1)))
        else
            entry >> 16;
        const length: usize = base + @as(u32, @intCast(varbits(saved, entry) >> @as(u6, @truncate(entry >> 8))));
        if (pairs == .lengths) {
            out[0] = @truncate(entry >> 24);
            out += (entry >> 14) & 1;
        }
        entry = dist[@intCast(bitbuf & 0xff)];
        if (entry & EXCEPTIONAL != 0) {
            if (entry & SUBTABLE == 0) return error.BadSymbol;
            if (@as(u8, @truncate(bitsleft)) < 28 + LIT_TABLEBITS - 1) {
                bitbuf |= std.mem.readInt(u64, in[0..8], .little) << @as(u6, @truncate(bitsleft));
                in += 7 - ((bitsleft >> 3) & 7);
                bitsleft |= 56;
            }
            bitbuf >>= DIST_TABLEBITS;
            bitsleft -%= DIST_TABLEBITS;
            entry = subtableEntry(dist, entry, bitbuf);
            if (entry & EXCEPTIONAL != 0) return error.BadSymbol;
        } else if (@as(u8, @truncate(bitsleft)) < 21 + LIT_TABLEBITS - 1) {
            bitbuf |= std.mem.readInt(u64, in[0..8], .little) << @as(u6, @truncate(bitsleft));
            in += 7 - ((bitsleft >> 3) & 7);
            bitsleft |= 56;
        }
        saved = bitbuf;
        bitbuf >>= @as(u6, @truncate(entry));
        bitsleft -%= entry;
        const distance: usize = (entry >> 16) + @as(u32, @intCast(varbits(saved, entry) >> @as(u6, @truncate(entry >> 8))));
        if (!full_history and distance > history + (@intFromPtr(out) - @intFromPtr(out_start))) return error.BadDistance;
        const start = out;
        out += length;
        entry = lit[@intCast(bitbuf & mask)];
        bitbuf |= std.mem.readInt(u64, in[0..8], .little) << @as(u6, @truncate(bitsleft));
        in += 7 - ((bitsleft >> 3) & 7);
        bitsleft |= 56;
        copyMatch(start, distance, length);
    }
    return false;
}

test "[property] - [deflate match copy]: every distance and length repeats its bytes and stays within the room" {
    var expected: [64 + ROOM]u8 = undefined;
    var actual: [64 + ROOM]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0xc0b7);
    for (1..65) |distance| for (1..259) |length| {
        random.fill(&expected);
        actual = expected;
        for (64..64 + length) |at| expected[at] = expected[at - distance];
        copyMatch(actual[64..], distance, length);
        try std.testing.expect(std.mem.eql(u8, expected[0 .. 64 + length], actual[0 .. 64 + length]));
        const after = @min(64 + length + 31, actual.len);
        try std.testing.expect(std.mem.eql(u8, expected[after..], actual[after..]));
    };
}
