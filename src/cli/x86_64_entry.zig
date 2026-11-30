//! Process start of the Linux x86-64 command when it is built for the x86-64-v3 instruction set (AVX2, BMI2, FMA,
//! and the rest of that level). `zipir_x86_64_entry` checks the CPU and the operating system's AVX state and then
//! jumps to `_start`; on a CPU without the set it writes one line to standard error and exits with status 2, where
//! the rest of the binary would stop on an illegal instruction. This file is compiled for the baseline x86-64 CPU,
//! so the check itself runs anywhere.

const std = @import("std");

const MESSAGE = "zipir: this build needs an x86-64 CPU with AVX2, BMI2, and FMA (x86-64-v3); build zipir from source for this CPU\n";

comptime {
    @export(&entry, .{ .name = "zipir_x86_64_entry" });
}

fn entry() callconv(.naked) noreturn {
    asm volatile (
        \\ movq %%rsp, %%r12
        \\ andq $-16, %%rsp
        \\ callq %[check:P]
        \\ movq %%r12, %%rsp
        \\ jmp _start
        :
        : [check] "X" (&check),
    );
}

fn check() callconv(.c) void {
    if (hasX86V3()) return;
    _ = std.os.linux.write(2, MESSAGE, MESSAGE.len);
    std.os.linux.exit_group(2);
}

fn hasX86V3() bool {
    if (cpuid(0).eax < 7) return false;
    const leaf1 = cpuid(1).ecx;
    const osxsave_and_avx = bits(&.{ 27, 28 });
    if (leaf1 & osxsave_and_avx != osxsave_and_avx or xgetbv0() & 0x6 != 0x6) return false;
    const sse_fma_movbe_popcnt_f16c = bits(&.{ 9, 12, 13, 19, 20, 22, 23, 26, 29 });
    if (leaf1 & sse_fma_movbe_popcnt_f16c != sse_fma_movbe_popcnt_f16c) return false;
    const bmi_avx2_bmi2 = bits(&.{ 3, 5, 8 });
    if (cpuid(7).ebx & bmi_avx2_bmi2 != bmi_avx2_bmi2) return false;
    if (cpuid(0x80000000).eax < 0x80000001) return false;
    const lahf_lzcnt = bits(&.{ 0, 5 });
    return cpuid(0x80000001).ecx & lahf_lzcnt == lahf_lzcnt;
}

fn bits(comptime positions: []const u5) u32 {
    var mask: u32 = 0;
    for (positions) |position| mask |= @as(u32, 1) << position;
    return mask;
}

const Leaf = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32) Leaf {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (@as(u32, 0)),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

fn xgetbv0() u32 {
    return asm volatile (
        \\xorl %%ecx, %%ecx
        \\xgetbv
        : [_] "={eax}" (-> u32),
        :
        : .{ .ecx = true, .edx = true });
}
