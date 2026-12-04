//! Incremental gzip CRC-32: portable slicing plus a PCLMUL fold chosen at run time.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("kernel_options");
const cpu = @import("cpu.zig");
const pclmul = if (options.crc32_x86_pclmul == .direct) @import("crc32_x86_pclmul.zig") else struct {};

extern fn zipir_crc32_x86_pclmul_update(crc_in: u32, data: [*]const u8, len: usize) callconv(.c) u32;
extern fn zipir_crc32_x86_pclmul_copy_update(crc_in: u32, data: [*]const u8, dest: [*]u8, len: usize) callconv(.c) u32;

const PCLMUL_MIN: usize = 16;

const POLY: u32 = 0xEDB88320;

const TABLES = blk: {
    @setEvalBranchQuota(400_000);
    var t: [8][256]u32 = undefined;
    for (0..256) |i| {
        var crc: u32 = @intCast(i);
        for (0..8) |_| {
            crc = if (crc & 1 != 0) (crc >> 1) ^ POLY else crc >> 1;
        }
        t[0][i] = crc;
    }
    for (0..256) |i| {
        var crc = t[0][i];
        for (1..8) |k| {
            crc = t[0][crc & 0xff] ^ (crc >> 8);
            t[k][i] = crc;
        }
    }
    break :blk t;
};

inline fn lookup(word: u32, comptime size: usize, comptime after: usize) u32 {
    var crc: u32 = 0;
    inline for (0..size) |i| crc ^= TABLES[after + size - 1 - i][@as(u8, @truncate(word >> 8 * i))];
    return crc;
}

inline fn tableStep(comptime Word: type, crc: u32, bytes: *const [@sizeOf(Word)]u8) u32 {
    const size = @sizeOf(Word);
    if (size == 8) {
        const low = crc ^ std.mem.readInt(u32, bytes[0..4], .little);
        return lookup(low, 4, 4) ^ lookup(std.mem.readInt(u32, bytes[4..8], .little), 4, 0);
    }
    const word = crc ^ std.mem.readInt(Word, bytes, .little);
    return if (size == 4) lookup(word, 4, 0) else crc >> 8 * size ^ lookup(word, size, 0);
}

inline fn steps(comptime step: anytype, crc_in: u32, data: []const u8) u32 {
    var crc = crc_in;
    var i: usize = 0;
    while (data.len - i >= 8) : (i += 8) crc = step(u64, crc, data[i..][0..8]);
    if (i == data.len) return crc;
    inline for (.{ u32, u16, u8 }) |Word| {
        const size = @sizeOf(Word);
        if (data.len & size != 0) {
            crc = step(Word, crc, data[i..][0..size]);
            i += size;
        }
    }
    return crc;
}

fn updatePortable(crc_in: u32, data: []const u8) u32 {
    return steps(tableStep, crc_in, data);
}

inline fn usePclmul() bool {
    if (comptime options.crc32_x86_pclmul == .absent) return false;
    return cpu.has(.{ .pclmul = true, .sse4_1 = true });
}

inline fn pclmulUpdate(crc_in: u32, data: []const u8) u32 {
    if (comptime options.crc32_x86_pclmul == .direct) return pclmul.update(crc_in, data);
    return zipir_crc32_x86_pclmul_update(crc_in, data.ptr, data.len);
}

inline fn pclmulCopyUpdate(crc_in: u32, data: []const u8, dest: []u8) u32 {
    if (comptime options.crc32_x86_pclmul == .direct) return pclmul.copyUpdate(crc_in, data, dest);
    return zipir_crc32_x86_pclmul_copy_update(crc_in, data.ptr, dest.ptr, data.len);
}

fn finish(crc_in: u32) u32 {
    return crc_in ^ 0xffffffff;
}

pub const Crc32 = struct {
    state: u32 = 0xffffffff,

    pub fn init() Crc32 {
        return .{};
    }

    pub fn update(self: *Crc32, bytes: []const u8) void {
        self.state = updateState(self.state, bytes);
    }

    pub fn copyUpdate(self: *Crc32, src: []const u8, dst: []u8) void {
        self.state = copyUpdateState(self.state, src, dst);
    }

    pub fn final(self: Crc32) u32 {
        return finish(self.state);
    }

    pub fn hash(bytes: []const u8) u32 {
        return finish(updateState(0xffffffff, bytes));
    }
};

const HAVE_ARM_CRC = options.kernel_backend != .portable and switch (builtin.cpu.arch) {
    .aarch64 => std.Target.aarch64.featureSetHas(builtin.cpu.features, .crc),
    else => false,
};

inline fn armStep(comptime Word: type, crc_in: u32, bytes: *const [@sizeOf(Word)]u8) u32 {
    const instruction = switch (Word) {
        u64 => "crc32x w0, w1, x2",
        u32 => "crc32w w0, w1, w2",
        u16 => "crc32h w0, w1, w2",
        u8 => "crc32b w0, w1, w2",
        else => unreachable,
    };
    return asm (instruction
        : [result] "={w0}" (-> u32),
        : [previous] "{w1}" (crc_in),
          [word] "{x2}" (@as(u64, std.mem.readInt(Word, bytes, .little))),
    );
}

fn updateArm(crc_in: u32, data: []const u8) u32 {
    return steps(armStep, crc_in, data);
}

fn updateState(crc_in: u32, data: []const u8) u32 {
    if (data.len == 0) return crc_in;
    if (comptime HAVE_ARM_CRC) return updateArm(crc_in, data);
    if (data.len >= PCLMUL_MIN and usePclmul()) return pclmulUpdate(crc_in, data);
    return updatePortable(crc_in, data);
}

fn copyUpdateState(crc_in: u32, data: []const u8, dest: []u8) u32 {
    std.debug.assert(data.len == dest.len);
    if (data.len >= PCLMUL_MIN and usePclmul()) return pclmulCopyUpdate(crc_in, data, dest);
    @memcpy(dest, data);
    return updateState(crc_in, data);
}

test "[property] - [crc]: native and portable incremental paths match independent CRC" {
    var bytes: [4096 + 64]u8 = undefined;
    var random = std.Random.DefaultPrng.init(42);
    random.fill(&bytes);
    for ([_]usize{ 0, 1, 15, 63 }) |offset| {
        for ([_]usize{ 0, 1, 7, 8, 15, 16, 63, 64, 65, 127, 128, 4096 }) |length| {
            const data = bytes[offset..][0..length];
            const expected = std.hash.crc.Crc32IsoHdlc.hash(data);
            for ([_]usize{ 1, 7, 63, 64, 65, 4096 }) |chunk| {
                var native: u32 = 0xffffffff;
                var portable: u32 = 0xffffffff;
                var i: usize = 0;
                while (i < data.len) {
                    const part = data[i..][0..@min(chunk, data.len - i)];
                    native = updateState(native, part);
                    portable = updatePortable(portable, part);
                    i += part.len;
                }
                try std.testing.expectEqual(expected, finish(native));
                try std.testing.expectEqual(expected, finish(portable));
            }
        }
    }
}

test "[property] - [crc]: every length up to 300 at every 16-byte alignment matches independent CRC, whole and copied" {
    var bytes: [300 + 16]u8 = undefined;
    var copied: [300 + 48]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0x5407);
    random.fill(&bytes);
    for (0..16) |offset| {
        var oracle = std.hash.crc.Crc32IsoHdlc.init();
        for (0..301) |length| {
            const data = bytes[offset..][0..length];
            const expected = oracle.final();
            if (length < 300) oracle.update(bytes[offset + length ..][0..1]);
            try std.testing.expectEqual(expected, Crc32.hash(data));
            try std.testing.expectEqual(expected, finish(updatePortable(0xffffffff, data)));
            @memset(&copied, 0xa5);
            const start = 31 - offset;
            try std.testing.expectEqual(expected, finish(copyUpdateState(0xffffffff, data, copied[start..][0..length])));
            try std.testing.expectEqualSlices(u8, data, copied[start..][0..length]);
            try std.testing.expect(std.mem.allEqual(u8, copied[0..start], 0xa5));
            try std.testing.expect(std.mem.allEqual(u8, copied[start + length ..], 0xa5));
        }
    }
}

test "[property] - [crc]: fused copies preserve bytes, incremental CRC and exact bounds" {
    var bytes: [8192 + 64]u8 = undefined;
    var copied: [8192 + 128]u8 = undefined;
    var random = std.Random.DefaultPrng.init(97);
    random.fill(&bytes);
    for ([_]usize{ 0, 1, 7, 15, 31, 63 }) |prefix| {
        for ([_]usize{ 0, 1, 7, 8, 15, 16, 31, 32, 63, 64, 65, 79, 80, 127, 128, 129, 255, 256, 4096, 8192 }) |length| {
            const expected = std.hash.crc.Crc32IsoHdlc.hash(bytes[0 .. prefix + length]);
            for ([_]usize{ 1, 7, 63, 64, 65, 511, 8192 }) |chunk| {
                @memset(&copied, 0xa5);
                const start = 64 - prefix;
                var value = std.hash.crc.Crc32IsoHdlc.hash(bytes[0..prefix]) ^ 0xffffffff;
                var i: usize = 0;
                while (i < length) {
                    const n = @min(chunk, length - i);
                    value = copyUpdateState(value, bytes[prefix + i ..][0..n], copied[start + i ..][0..n]);
                    i += n;
                }
                value = copyUpdateState(value, &.{}, copied[start..start]);
                try std.testing.expectEqual(expected, finish(value));
                try std.testing.expectEqualSlices(u8, bytes[prefix..][0..length], copied[start..][0..length]);
                for (copied[0..start]) |b| try std.testing.expectEqual(@as(u8, 0xa5), b);
                for (copied[start + length ..]) |b| try std.testing.expectEqual(@as(u8, 0xa5), b);
            }
        }
    }
}

test "[property] - [crc]: the PCLMUL backend matches the portable path past every lane and end" {
    if (comptime options.crc32_x86_pclmul == .absent) return error.SkipZigTest;
    if (!cpu.features().pclmul or !cpu.features().sse4_1) return error.SkipZigTest;
    var bytes: [4096 + 64]u8 = undefined;
    var copied: [4096 + 64]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0x5eed_c3c3);
    random.fill(&bytes);
    for ([_]usize{ 0, 1, 15, 63 }) |alignment| {
        const data = bytes[alignment..][0..4096];
        var length: usize = PCLMUL_MIN;
        while (length <= data.len) : (length += 13) {
            const expected = updatePortable(0xffffffff, data[0..length]);
            try std.testing.expectEqual(expected, pclmulUpdate(0xffffffff, data[0..length]));
            @memset(&copied, 0xa5);
            const dest = copied[63 - alignment ..][0..length];
            try std.testing.expectEqual(expected, pclmulCopyUpdate(0xffffffff, data[0..length], dest));
            try std.testing.expectEqualSlices(u8, data[0..length], dest);
        }
    }
    const large = try std.testing.allocator.alloc(u8, 16 << 20);
    defer std.testing.allocator.free(large);
    random.fill(large);
    try std.testing.expectEqual(updatePortable(0x1234_5678, large), pclmulUpdate(0x1234_5678, large));
}
