//! Incremental CRC-32C (Castagnoli): four interleaved chains of tables, or the CPU's instruction, which x86-64 asks for
//! at run time and aarch64 when it is built. The chains each take every fourth word of 8 bytes, so four look-ups run at
//! once where one chain would wait for each. `oneBase` hides a table's address from the compiler, which otherwise loads
//! the address of each of its eight parts anew for every look-up.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("kernel_options");
const cpu = @import("cpu.zig");

const HAVE_ARM = builtin.cpu.arch == .aarch64 and options.kernel_backend != .portable and
    std.Target.aarch64.featureSetHasAll(builtin.cpu.features, .{ .crc, .aes });
const DIRECT = HAVE_ARM or options.crc32c_lanes == .direct;
const lanes = if (DIRECT) @import("crc32c_lanes.zig") else struct {};

extern fn zipir_crc32c_lanes_update(crc_in: u32, data: [*]const u8, len: usize) callconv(.c) u32;

const POLY: u32 = 0x82F63B78;
const LANES_FROM: usize = 8;
const CHAINS_FROM: usize = 64;

pub const Crc32c = struct {
    state: u32 = 0xffffffff,

    pub fn init() Crc32c {
        return .{};
    }

    pub fn update(self: *Crc32c, bytes: []const u8) void {
        self.state = updateState(self.state, bytes);
    }

    pub fn final(self: Crc32c) u32 {
        return ~self.state;
    }

    pub fn hash(bytes: []const u8) u32 {
        return ~updateState(0xffffffff, bytes);
    }
};

fn updateState(crc: u32, data: []const u8) u32 {
    if (data.len < LANES_FROM or !useLanes()) return updatePortable(crc, data);
    if (comptime DIRECT) return lanes.update(crc, data);
    return zipir_crc32c_lanes_update(crc, data.ptr, data.len);
}

inline fn useLanes() bool {
    if (comptime HAVE_ARM) return true;
    if (comptime options.crc32c_lanes == .absent) return false;
    return cpu.has(.{ .sse4_2 = true, .pclmul = true });
}

const SLICES = blk: {
    @setEvalBranchQuota(20_000);
    var t: [8][256]u32 = undefined;
    for (&t[0], 0..) |*entry, i| {
        var crc: u32 = i;
        for (0..8) |_| crc = crc >> 1 ^ (if (crc & 1 != 0) POLY else 0);
        entry.* = crc;
    }
    for (1..8) |k| {
        for (&t[k], t[k - 1]) |*entry, before| entry.* = before >> 8 ^ t[0][before & 0xff];
    }
    break :blk t;
};

const CHAINS = blk: {
    @setEvalBranchQuota(400_000);
    var t: [8][256]u32 = undefined;
    for (&t, SLICES) |*table, slices| {
        for (table, slices) |*entry, before| entry.* = slice(slice(slice(before)));
    }
    break :blk t;
};

inline fn lookup(tables: *const [8][256]u32, word: u64) u32 {
    var crc: u32 = 0;
    inline for (0..8) |i| crc ^= tables[7 - i][@as(u8, @truncate(word >> 8 * i))];
    return crc;
}

fn slice(word: u64) u32 {
    return lookup(&SLICES, word);
}

inline fn oneBase(tables: *const [8][256]u32) *const [8][256]u32 {
    if (builtin.zig_backend != .stage2_llvm) return tables;
    return asm (""
        : [out] "=r" (-> *const [8][256]u32),
        : [in] "0" (tables),
    );
}

inline fn load(data: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, data[at..][0..8], .little);
}

fn updatePortable(crc_in: u32, data: []const u8) u32 {
    const slices = oneBase(&SLICES);
    var crc = crc_in;
    var at: usize = 0;
    if (data.len >= CHAINS_FROM) {
        const chains = oneBase(&CHAINS);
        var second: u32 = 0;
        var third: u32 = 0;
        var fourth: u32 = 0;
        while (data.len - at >= 64) : (at += 32) {
            const words: [4]u64 = .{
                load(data, at) ^ crc,
                load(data, at + 8) ^ second,
                load(data, at + 16) ^ third,
                load(data, at + 24) ^ fourth,
            };
            crc = lookup(chains, words[0]);
            second = lookup(chains, words[1]);
            third = lookup(chains, words[2]);
            fourth = lookup(chains, words[3]);
        }
        crc = lookup(slices, load(data, at) ^ crc);
        crc = lookup(slices, load(data, at + 8) ^ second ^ crc);
        crc = lookup(slices, load(data, at + 16) ^ third ^ crc);
        crc = lookup(slices, load(data, at + 24) ^ fourth ^ crc);
        at += 32;
    }
    while (data.len - at >= 8) : (at += 8) crc = lookup(slices, load(data, at) ^ crc);
    for (data[at..]) |byte| crc = crc >> 8 ^ slices[0][@as(u8, @truncate(crc)) ^ byte];
    return crc;
}

test "[unit] - [crc32c]: matches the published check value" {
    try std.testing.expectEqual(0xe3069283, Crc32c.hash("123456789"));
}

test "[property] - [crc32c]: every length up to 700 at every alignment matches a CRC taken bit by bit, whole and cut" {
    var bytes: [701 + 8]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0x5407);
    random.fill(&bytes);
    for (0..8) |offset| {
        var plain: u32 = 0xffffffff;
        for (0..701) |length| {
            const data = bytes[offset..][0..length];
            const expected = ~plain;
            plain ^= bytes[offset + length];
            for (0..8) |_| plain = plain >> 1 ^ (if (plain & 1 != 0) POLY else 0);
            try std.testing.expectEqual(expected, Crc32c.hash(data));
            try std.testing.expectEqual(expected, ~updatePortable(0xffffffff, data));
            const cut = (length * 7 + offset) % (length + 1);
            var parts: Crc32c = .init();
            parts.update(data[0..cut]);
            parts.update(data[cut..]);
            try std.testing.expectEqual(expected, parts.final());
        }
    }
}

test "[edge] - [crc32c]: lanes at and past their longest match the portable path" {
    const LONGEST = 24 * @import("crc32c_lanes.zig").LANE_MAX;
    const data = try std.testing.allocator.alloc(u8, LONGEST + 400);
    defer std.testing.allocator.free(data);
    var random = std.Random.DefaultPrng.init(0x5eed);
    random.fill(data);
    for ([_]usize{ 65536, LONGEST - 1, LONGEST, LONGEST + 23, LONGEST + 24, data.len }) |length| {
        const expected = updatePortable(0x1234_5678, data[0..length]);
        try std.testing.expectEqual(expected, updateState(0x1234_5678, data[0..length]));
    }
}
