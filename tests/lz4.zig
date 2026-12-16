//! Public LZ4 contracts: an odd or damaged block has its length or the documented error, and the errors are exactly the
//! documented ones.

const std = @import("std");
const support = @import("support.zig");
const zipir = @import("zipir");
const lz4 = zipir.lz4;
const testing = std.testing;

test "[failure] - [lz4 block]: each odd or damaged block has its length or its documented error" {
    const Case = struct { []const u8, usize, lz4.BlockError!usize };
    const run = "\x1fa\x01\x00\x01";
    const far = "\xf0" ++ support.repeat("\xff", 256) ++ "\xf1" ++ support.repeat("b", 15 + 256 * 255 + 241);
    const cases = [_]Case{
        .{ "\x00", 0, 0 },
        .{ "", 0, error.Truncated },
        .{ "", 5, error.Truncated },
        .{ "\x50hello", 5, 5 },
        .{ run ++ "\x50vwxyz", 26, 26 },
        .{ "\x50hello", 9, 5 },
        .{ "\x50hello", 4, error.OutputLimitExceeded },
        .{ "\x50hel", 5, error.Truncated },
        .{ "\x50hello\x00", 5, error.Truncated },
        .{ "\x50hello\x50world", 10, error.BadOffset },
        .{ "\x1fa\x00\x00\x01\x50vwxyz", 26, error.BadOffset },
        .{ "\x1fa\x02\x00\x01\x50vwxyz", 26, error.BadOffset },
        .{ run ++ "\x40wxyz", 25, 25 },
        .{ run ++ "\x00", 21, 21 },
        .{ "\x10a\x01\x00\x50vwxyz", 10, 10 },
        .{ run, 21, error.Truncated },
        .{ "\x1fa\x01", 21, error.Truncated },
        .{ "\x5fhello", 5, 5 },
        .{ "\xf0" ++ support.repeat("\xff", 40), 64, error.Truncated },
        .{ "\x1fa\x01\x00" ++ support.repeat("\xff", 40), 64, error.Truncated },
        .{ "\x1fa\x01\x00\x15\x50vwxyz", 26, error.OutputLimitExceeded },
        .{ far ++ "\xff\xff\x10x", 15 + 256 * 255 + 241 + 5, 15 + 256 * 255 + 241 + 5 },
    };
    const room = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(room);
    var decoder: lz4.BlockDecoder = .{};
    for (cases) |case| {
        const block, const len, const expected = case;
        try testing.expectEqualDeep(expected, decoder.decodeBlock(block, room[0..len]));
    }
}

test "[unit] - [lz4]: the errors of a block are the documented ones" {
    try support.expectErrorNames(lz4.BlockError, &.{ "Truncated", "BadOffset", "OutputLimitExceeded" });
}
