//! CRC-32C by the CPU's instruction, for 8 or more bytes: imported directly when the target guarantees it (SSE4.2 and
//! PCLMUL on x86-64, `crc` and `aes` on aarch64), otherwise built as an object that exports a C symbol. The instruction
//! takes 8 bytes a step; from `THREE_LANES_MIN` bytes on it runs in three lanes, whose registers are joined by a
//! carry-less multiplication with `x^(64n - 33)` for a distance of `n` words. `distance` makes that constant from two
//! short tables, for up to 8,191 words, and it is ready long before the lanes are. The last 1 to 7 bytes take one step
//! of their own, joined with the register and shifted to the top of a word: zero bytes leave a register of zero as it
//! is.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("kernel_options");

const POLY: u32 = 0x82F63B78;
const THREE_LANES_MIN: usize = 168;
pub const LANE_MAX: usize = 4000;

comptime {
    if (options.as_object) @export(&updateExport, .{ .name = "zipir_crc32c_lanes_update" });
}

fn updateExport(crc_in: u32, data: [*]const u8, len: usize) callconv(.c) u32 {
    return update(crc_in, data[0..len]);
}

pub fn update(crc_in: u32, data: []const u8) u32 {
    std.debug.assert(data.len >= 8);
    var crc: u64 = crc_in;
    var at: usize = 0;
    while (data.len - at >= THREE_LANES_MIN) {
        const words: usize = @min((data.len - at) / 24, LANE_MAX);
        const lane = 8 * words;
        const two_lanes = distance(2 * words);
        const one_lane = distance(words);
        var second: u64 = 0;
        var third: u64 = 0;
        const last = at + lane - 8;
        while (at != last) : (at += 8) {
            crc = step(crc, load(data, at));
            second = step(second, load(data, at + lane));
            third = step(third, load(data, at + 2 * lane));
        }
        crc = step(crc, load(data, at));
        second = step(second, load(data, at + lane));
        crc = step(third, load(data, at + 2 * lane) ^ times(crc, two_lanes) ^ times(second, one_lane));
        at += 2 * lane + 8;
    }
    while (data.len - at >= 8) : (at += 8) crc = step(crc, load(data, at));
    const bits: u6 = @intCast(8 * (data.len - at));
    const rest = load(data, data.len - 8) >> (63 - bits) >> 1;
    return @truncate(step(0, (rest ^ crc) << (63 - bits) << 1) ^ crc >> bits);
}

inline fn load(data: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, data[at..][0..8], .little);
}

inline fn step(crc: u64, word: u64) u64 {
    return switch (comptime builtin.cpu.arch) {
        .x86_64 => asm ("crc32q %[word], %[crc]"
            : [crc] "=r" (-> u64),
            : [_] "0" (crc),
              [word] "r" (word),
        ),
        .aarch64 => asm ("crc32cx %[out:w], %[crc:w], %[word:x]"
            : [out] "=r" (-> u64),
            : [crc] "r" (crc),
              [word] "r" (word),
        ),
        else => comptime unreachable,
    };
}

inline fn times(a: u64, b: u64) u64 {
    const X = @Vector(2, u64);
    return switch (comptime builtin.cpu.arch) {
        .x86_64 => asm ("pclmulqdq $0, %[b], %[out]"
            : [out] "=x" (-> X),
            : [_] "0" (X{ a, 0 }),
              [b] "x" (X{ b, 0 }),
        ),
        .aarch64 => asm ("pmull %[out].1q, %[a].1d, %[b].1d"
            : [out] "=w" (-> X),
            : [a] "w" (X{ a, 0 }),
              [b] "w" (X{ b, 0 }),
        ),
        else => comptime unreachable,
    }[0];
}

inline fn distance(words: usize) u64 {
    return step(0, times(NEAR[words % 64], FAR[words / 64]));
}

const NEAR = powers(64, 64);
const FAR = powers(128, 64 * 64);

comptime {
    std.debug.assert(2 * LANE_MAX / NEAR.len < FAR.len);
}

fn powers(comptime count: usize, comptime apart: usize) [count]u32 {
    @setEvalBranchQuota(20_000);
    const ORDER = (1 << 31) - 1;
    const ratio = power(apart);
    var t: [count]u32 = undefined;
    t[0] = power(ORDER - 33);
    for (t[1..], t[0 .. count - 1]) |*entry, before| entry.* = product(before, ratio);
    return t;
}

fn power(comptime n: usize) u32 {
    var result: u32 = 1 << 31;
    var square: u32 = 1 << 30;
    var left = n;
    while (left != 0) : (left >>= 1) {
        if (left & 1 != 0) result = product(result, square);
        square = product(square, square);
    }
    return result;
}

fn product(a: u32, b: u32) u32 {
    var sum: u32 = 0;
    var moved = b;
    for (0..32) |i| {
        if (a >> 31 - i & 1 != 0) sum ^= moved;
        moved = moved >> 1 ^ (if (moved & 1 != 0) POLY else 0);
    }
    return sum;
}
