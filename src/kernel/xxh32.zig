//! Streaming XXH32 with seed 0, the check of the LZ4 frame format. The length counts modulo 4 GiB, as the format
//! defines it, so a stream may be of any size. The four lanes depend on themselves only, which sets the pace on every
//! CPU, so there is no accelerated backend.

const std = @import("std");

const P1: u32 = 0x9E3779B1;
const P2: u32 = 0x85EBCA77;
const P3: u32 = 0xC2B2AE3D;
const P4: u32 = 0x27D4EB2F;
const P5: u32 = 0x165667B1;

const STRIPE = 16;

pub const Xxh32 = struct {
    lanes: [4]u32 = .{ P1 +% P2, P2, 0, 0 -% P1 },
    size: u64 = 0,
    held: [STRIPE]u8 = undefined,

    pub fn init() Xxh32 {
        return .{};
    }

    pub fn update(self: *Xxh32, bytes: []const u8) void {
        const waiting: usize = @intCast(self.size % STRIPE);
        self.size += bytes.len;
        var rest = bytes;
        if (waiting != 0) {
            const n = @min(STRIPE - waiting, rest.len);
            @memcpy(self.held[waiting..][0..n], rest[0..n]);
            if (waiting + n < STRIPE) return;
            self.stripes(&self.held);
            rest = rest[n..];
        }
        const whole = rest.len - rest.len % STRIPE;
        self.stripes(rest[0..whole]);
        @memcpy(self.held[0 .. rest.len - whole], rest[whole..]);
    }

    pub fn final(self: *const Xxh32) u32 {
        const lanes = self.lanes;
        var sum = if (self.size < STRIPE) P5 else std.math.rotl(u32, lanes[0], 1) +% std.math.rotl(u32, lanes[1], 7) +%
            std.math.rotl(u32, lanes[2], 12) +% std.math.rotl(u32, lanes[3], 18);
        sum +%= @truncate(self.size);
        return ending(sum, self.held[0..@intCast(self.size % STRIPE)]);
    }

    inline fn ending(start: u32, tail: []const u8) u32 {
        var sum = start;
        var rest = tail;
        while (rest.len >= 4) : (rest = rest[4..]) {
            sum = std.math.rotl(u32, sum +% std.mem.readInt(u32, rest[0..4], .little) *% P3, 17) *% P4;
        }
        for (rest) |byte| sum = std.math.rotl(u32, sum +% byte *% P5, 11) *% P1;
        sum = (sum ^ (sum >> 15)) *% P2;
        sum = (sum ^ (sum >> 13)) *% P3;
        return sum ^ (sum >> 16);
    }

    pub fn hash(bytes: []const u8) u32 {
        if (bytes.len < STRIPE) return ending(P5 +% @as(u32, @intCast(bytes.len)), bytes);
        var check = init();
        check.update(bytes);
        return check.final();
    }

    fn stripes(self: *Xxh32, bytes: []const u8) void {
        var lanes = self.lanes;
        var i: usize = 0;
        while (i < bytes.len) : (i += STRIPE) {
            inline for (&lanes, 0..) |*lane, k| {
                const word = std.mem.readInt(u32, bytes[i + 4 * k ..][0..4], .little);
                lane.* = std.math.rotl(u32, lane.* +% word *% P2, 13) *% P1;
            }
        }
        self.lanes = lanes;
    }
};

test "[unit] - [xxh32]: known vectors match XXH32 with seed 0" {
    const Vector = struct { text: []const u8, sum: u32 };
    for ([_]Vector{
        .{ .text = "", .sum = 0x02CC5D05 },
        .{ .text = "a", .sum = 0x550D7456 },
        .{ .text = "abc", .sum = 0x32D153FF },
        .{ .text = "Nobody inspects the spammish repetition", .sum = 0xE2293B2F },
    }) |vector| try std.testing.expectEqual(vector.sum, Xxh32.hash(vector.text));
}

test "[property] - [xxh32]: every length and every split gives the sum of an independent XXH32" {
    var bytes: [100]u8 = undefined;
    var random = std.Random.DefaultPrng.init(32);
    random.fill(&bytes);

    for (0..bytes.len + 1) |len| {
        const expected = std.hash.XxHash32.hash(0, bytes[0..len]);
        try std.testing.expectEqual(expected, Xxh32.hash(bytes[0..len]));
        for (0..len + 1) |split| {
            var check = Xxh32.init();
            check.update(bytes[0..split]);
            check.update(bytes[split..len]);
            try std.testing.expectEqual(expected, check.final());
        }
    }
}

test "[edge] - [xxh32]: a length past 4 GiB counts modulo 4 GiB" {
    var check = Xxh32.init();
    check.update("sixteen bytes in, and seven more");
    const sum = check.final();

    check.size += 1 << 32;

    try std.testing.expectEqual(sum, check.final());
}
