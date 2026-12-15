//! Sixteen bytes in another order: `shuffle` gives, at each place, the byte that `order` names there, or 0 where that
//! is over 127. It is one instruction where the target has it (`NATIVE`), and a loop elsewhere and in a portable build.
//! Places from 16 to 127 are not allowed: the CPUs differ on them.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("kernel_options");

pub const Bytes = @Vector(16, u8);

const AVX = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx);

pub const NATIVE = options.kernel_backend != .portable and switch (builtin.cpu.arch) {
    .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .ssse3),
    .aarch64 => true,
    else => false,
};

pub inline fn shuffle(bytes: Bytes, order: Bytes) Bytes {
    if (!NATIVE) {
        const from: [16]u8 = bytes;
        const places: [16]u8 = order;
        var out: [16]u8 = undefined;
        for (&out, places) |*byte, place| byte.* = if (place < 16) from[place] else 0;
        return out;
    }
    if (builtin.cpu.arch == .aarch64) return asm ("tbl %[out].16b, {%[bytes].16b}, %[order].16b"
        : [out] "=w" (-> Bytes),
        : [bytes] "w" (bytes),
          [order] "w" (order),
    );
    if (AVX) return asm ("vpshufb %[order], %[bytes], %[out]"
        : [out] "=x" (-> Bytes),
        : [bytes] "x" (bytes),
          [order] "x" (order),
    );
    return asm ("pshufb %[order], %[out]"
        : [out] "=x" (-> Bytes),
        : [_] "0" (bytes),
          [order] "x" (order),
    );
}

test "[property] - [shuffle]: every place takes the byte its order names, or none" {
    var random = std.Random.DefaultPrng.init(16);
    const r = random.random();
    for (0..500) |_| {
        var bytes: [16]u8 = undefined;
        r.bytes(&bytes);
        var order: [16]u8 = undefined;
        for (&order) |*place| place.* = if (r.uintLessThan(u8, 4) == 0) r.intRangeAtMost(u8, 128, 255) else r.uintLessThan(u8, 16);
        const got: [16]u8 = shuffle(bytes, order);
        for (got, order) |byte, place| try std.testing.expectEqual(if (place < 16) bytes[place] else 0, byte);
    }
}
