//! Bare Snappy blocks, the form that other formats store. Input and output of a call must not overlap (asserted);
//! `output` past a returned length, and after an error, is unspecified. A bare block has no check, and `decodedSize`
//! only reads the length it declares.

const engine = @import("../engine/snappy/decode.zig");

pub const BlockError = engine.Error;

pub fn decodedSize(block: []const u8) BlockError!usize {
    return (try engine.readHeader(block)).size;
}

pub const BlockDecoder = struct {
    pub fn decodeBlock(_: *const BlockDecoder, block: []const u8, output: []u8) BlockError!usize {
        return engine.block(block, output);
    }
};
