//! Bare LZ4 blocks, the form that other formats store: without a header, a length or a check. Input and output of a
//! call must not overlap (asserted); past a returned length, and after an error, `output` is unspecified.

const decode = @import("../engine/lz4/decode.zig");

pub const BlockError = decode.Error;

pub const BlockDecoder = struct {
    pub fn decodeBlock(_: *const BlockDecoder, block: []const u8, output: []u8) BlockError!usize {
        return decode.block(block, output);
    }
};

test {
    _ = decode;
}
