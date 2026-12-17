//! The Snappy loop compiled with AVX2, built as an object that exports a C symbol for targets that do not guarantee it.

const options = @import("kernel_options");
const loop = @import("snappy_loop.zig");

comptime {
    if (options.as_object) @export(&runRaw, .{ .name = "zipir_snappy_loop_x86_avx2_run" });
}

fn runRaw(input: [*]const u8, input_len: usize, output: [*]u8, output_len: usize, size: usize) callconv(.c) bool {
    return loop.decode(input[0..input_len], output[0..output_len], size);
}
