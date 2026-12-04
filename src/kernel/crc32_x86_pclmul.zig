//! PCLMUL CRC-32 fold for 16 or more bytes, after Intel's paper "Fast CRC Computation for Generic Polynomials Using
//! PCLMULQDQ Instruction", imported directly when the target guarantees PCLMUL and SSE4.1, otherwise built as an
//! object that exports C symbols. Four lanes fold 64 bytes at a time and one lane 16; the last 1 to 15 bytes join in
//! one fold with the 16 bytes that end the input. `FOLD_N` holds `x^(8N+32)` and `x^(8N-32)` modulo the IEEE
//! polynomial `P`, and `REDUCE` holds `floor(x^95 / P)` and `P`, for a Barrett reduction from 96 bits; all are
//! bit-reflected, and all but the quotient are shifted left once. Where the target has AVX, the instructions take
//! their three-operand form, which saves a register copy for each.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("kernel_options");

pub fn update(crc_in: u32, data: []const u8) u32 {
    return run(false, crc_in, data, &.{});
}

pub fn copyUpdate(crc_in: u32, data: []const u8, dest: []u8) u32 {
    return run(true, crc_in, data, dest);
}

comptime {
    if (options.as_object) {
        @export(&updateExport, .{ .name = "zipir_crc32_x86_pclmul_update" });
        @export(&copyUpdateExport, .{ .name = "zipir_crc32_x86_pclmul_copy_update" });
    }
}

fn updateExport(crc_in: u32, data: [*]const u8, len: usize) callconv(.c) u32 {
    return update(crc_in, data[0..len]);
}

fn copyUpdateExport(crc_in: u32, data: [*]const u8, dest: [*]u8, len: usize) callconv(.c) u32 {
    return copyUpdate(crc_in, data[0..len], dest[0..len]);
}

const X = @Vector(2, u64);
const Bytes = @Vector(16, u8);

const FOLD_64: X = .{ 0x0154442bd4, 0x01c6e41596 };
const FOLD_32: X = .{ 0x00f1da05aa, 0x015a546366 };
const FOLD_16: X = .{ 0x01751997d0, 0x00ccaa009e };
const REDUCE: X = .{ 0xb4e5b025f7011641, 0x01db710640 };

const CLEAR: u8 = 0x80;

const SHIFTS = blk: {
    var t: [48]u8 = @splat(CLEAR);
    for (t[16..32], 0..) |*byte, i| byte.* = i;
    break :blk t;
};

const AVX = std.Target.x86.featureSetHas(builtin.cpu.features, .avx);

inline fn clmul(a: X, b: X, comptime select: []const u8) X {
    if (comptime AVX) return asm ("vpclmulqdq $" ++ select ++ ", %[b], %[a], %[out]"
        : [out] "=x" (-> X),
        : [a] "x" (a),
          [b] "x" (b),
    );
    return asm ("pclmulqdq $" ++ select ++ ", %[b], %[out]"
        : [out] "=x" (-> X),
        : [_] "0" (a),
          [b] "x" (b),
    );
}

inline fn shuffle(x: X, order: Bytes) X {
    if (comptime AVX) return asm ("vpshufb %[order], %[x], %[out]"
        : [out] "=x" (-> X),
        : [x] "x" (x),
          [order] "x" (order),
    );
    return asm ("pshufb %[order], %[out]"
        : [out] "=x" (-> X),
        : [_] "0" (x),
          [order] "x" (order),
    );
}

inline fn take(comptime copying: bool, data: []const u8, dest: []u8, at: usize) X {
    const x = @as(*align(1) const X, @ptrCast(data[at..][0..16])).*;
    if (copying) @as(*align(1) X, @ptrCast(dest[at..][0..16])).* = x;
    return x;
}

inline fn fold(x: X, by: X, next: X) X {
    return clmul(x, by, "0x00") ^ clmul(x, by, "0x11") ^ next;
}

inline fn reduce(x: X) u32 {
    const short = clmul(x, FOLD_16, "0x10") ^ X{ x[1], 0 };
    const words: @Vector(4, u32) = @bitCast(short ^ clmul(clmul(short, REDUCE, "0x00"), REDUCE, "0x10"));
    return words[2];
}

fn run(comptime copying: bool, crc_in: u32, data: []const u8, dest: []u8) u32 {
    std.debug.assert(data.len >= 16);
    var x = take(copying, data, dest, 0) ^ X{ crc_in, 0 };
    var at: usize = 16;
    if (data.len >= 64) {
        var x2 = take(copying, data, dest, 16);
        var x3 = take(copying, data, dest, 32);
        var x4 = take(copying, data, dest, 48);
        at = 64;
        while (data.len - at >= 64) : (at += 64) {
            x = fold(x, FOLD_64, take(copying, data, dest, at));
            x2 = fold(x2, FOLD_64, take(copying, data, dest, at + 16));
            x3 = fold(x3, FOLD_64, take(copying, data, dest, at + 32));
            x4 = fold(x4, FOLD_64, take(copying, data, dest, at + 48));
        }
        x = fold(fold(x, FOLD_32, x3), FOLD_16, fold(x2, FOLD_32, x4));
    }
    while (data.len - at >= 16) : (at += 16) x = fold(x, FOLD_16, take(copying, data, dest, at));
    const rest = data.len - at;
    if (rest != 0) {
        const order: Bytes = SHIFTS[16 + rest ..][0..16].*;
        const last: Bytes = @bitCast(take(copying, data, dest, data.len - 16));
        const kept: Bytes = @bitCast(shuffle(x, order));
        const next = @select(u8, @as(@Vector(16, i8), @bitCast(order)) < @as(@Vector(16, i8), @splat(0)), last, kept);
        x = fold(shuffle(x, SHIFTS[rest..][0..16].*), FOLD_16, @bitCast(next));
    }
    return reduce(x);
}
