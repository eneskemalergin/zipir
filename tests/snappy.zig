//! Public Snappy contracts: an odd or damaged block, and its head, has its length or the documented error, and the
//! errors are exactly the documented ones.

const std = @import("std");
const support = @import("support.zig");
const zipir = @import("zipir");
const snappy = zipir.snappy;
const testing = std.testing;

test "[failure] - [snappy block]: each odd or damaged block, and its head, gives its length or its documented error" {
    const Case = struct { []const u8, usize, snappy.BlockError!usize, snappy.BlockError!usize };
    const cases = [_]Case{
        .{ "\x00", 0, 0, 0 },
        .{ "", 5, error.Truncated, error.Truncated },
        .{ "\x05\x10hello", 5, 5, 5 },
        .{ "\x05\x10hello", 9, 5, 5 },
        .{ "\x05\x10hello", 4, error.OutputLimitExceeded, 5 },
        .{ "\x85\x80\x80\x80\x00\x10hello", 5, 5, 5 },
        .{ "\x05\xf0\x04hello", 5, 5, 5 },
        .{ "\x05\xfc\x04\x00\x00\x00hello", 5, 5, 5 },
        .{ "\x05\x10hell", 5, error.Truncated, 5 },
        .{ "\x05\xf0", 5, error.Truncated, 5 },
        .{ "\x05", 5, error.Truncated, 5 },
        .{ "\x85", 5, error.Truncated, error.Truncated },
        .{ "\x85\x80\x80\x80\x80\x00\x10hello", 5, error.BadHeader, error.BadHeader },
        .{ "\xff\xff\xff\xff\x1f", 5, error.BadHeader, error.BadHeader },
        .{ "\xff\xff\xff\xff\x0f\x10hello", 5, error.OutputLimitExceeded, std.math.maxInt(u32) },
        .{ "\x05\x10hello\x00", 5, error.TrailingData, 5 },
        .{ "\x00\x00", 5, error.TrailingData, 0 },
        .{ "\x04\x10hello", 5, error.ContentSizeMismatch, 4 },
        .{ "\x0a\x10hello\x01\x05", 10, error.Truncated, 10 },
        .{ "\x09\x10hello\x01\x05", 9, 9, 9 },
        .{ "\x08\x10hello\x01\x05", 9, error.ContentSizeMismatch, 8 },
        .{ "\x08\x10hello\x0a\x05\x00", 9, 8, 8 },
        .{ "\x08\x10hello\x0b\x05\x00\x00\x00", 9, 8, 8 },
        .{ "\x09\x10hello\x01\x06", 9, error.BadOffset, 9 },
        .{ "\x09\x10hello\x01\x00", 9, error.BadOffset, 9 },
        .{ "\x04\x01\x01", 9, error.BadOffset, 4 },
        .{ "\x09\x10hello\x01", 9, error.Truncated, 9 },
    };
    const decoder: snappy.BlockDecoder = .{};
    var room: [16]u8 = undefined;
    for (cases) |case| {
        const block, const len, const expected, const declared = case;
        try testing.expectEqualDeep(expected, decoder.decodeBlock(block, room[0..len]));
        try testing.expectEqualDeep(declared, snappy.decodedSize(block));
    }
}

test "[unit] - [snappy]: the errors of a block are the documented ones" {
    try support.expectErrorNames(snappy.BlockError, &.{
        "Truncated", "BadHeader", "BadOffset", "ContentSizeMismatch", "TrailingData", "OutputLimitExceeded",
    });
}
