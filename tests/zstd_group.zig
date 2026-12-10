//! The zstd, writer, and checksum suites as one test program.

comptime {
    _ = @import("zstd.zig");
    _ = @import("writer.zig");
    _ = @import("checksum.zig");
}
