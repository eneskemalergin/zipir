//! The gzip, zlib, raw DEFLATE, BGZF, tar, and reader suites as one test program.

comptime {
    _ = @import("gzip.zig");
    _ = @import("zlib.zig");
    _ = @import("deflate.zig");
    _ = @import("bgzf.zig");
    _ = @import("tar.zig");
    _ = @import("reader.zig");
}
