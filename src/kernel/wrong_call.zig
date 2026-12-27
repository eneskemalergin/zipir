//! Ends the program in every build on a call that breaks a rule of the interface. A Zig program gets a panic, and so
//! does a root with a panic handler of its own. An object or a library that is built without safety checks, for Linux
//! or macOS, prints the message and aborts instead: a panic there would bring in the crash reporter of the standard
//! library, which is larger than any decoder here, and once more for each object. Where safety checks are on, that
//! reporter is there anyway.

const std = @import("std");
const builtin = @import("builtin");

const PANIC = std.debug.runtime_safety or builtin.output_mode == .Exe or @hasDecl(@import("root"), "panic") or
    switch (builtin.os.tag) {
        .linux, .macos => false,
        else => true,
    };

pub fn wrongCall(comptime message: []const u8) noreturn {
    @branchHint(.cold);
    if (PANIC) @panic("zipir: " ++ message);
    print("zipir: " ++ message ++ "\n");
    std.process.abort();
}

noinline fn print(text: []const u8) void {
    _ = std.posix.system.write(2, text.ptr, text.len);
}
