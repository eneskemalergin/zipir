//! The LZ4 and Snappy suites as one test program.

comptime {
    _ = @import("lz4.zig");
    _ = @import("snappy.zig");
}
