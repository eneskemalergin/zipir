//! Build zipir. `BACKENDS` lists every CPU-specific kernel; they are wired here and nowhere else. `zig build source`
//! writes the package that dependents fetch: every `.paths` entry of `build.zig.zon`, archived by zipir's own
//! `tar create` (owner 0, time 0, directory contents sorted), so the same tree gives the same bytes on every host.
//! The contract suites run at `TestScale.unit`; `validation/` compiles the same suite files at `full` and `long`.
//! A Linux command built for the x86-64-v3 set starts in `src/cli/x86_64_entry.zig`, which stops with a message on a
//! CPU without the set.

const std = @import("std");

const PACKAGE = @import("build.zig.zon");

const KernelBackend = enum { dispatch, portable };
const Mode = enum { direct, object, absent };

pub const TestScale = enum { unit, full, long };

const BACKENDS = [_]struct { name: []const u8, features: []const std.Target.x86.Feature }{
    .{ .name = "crc32_x86_pclmul", .features = &.{ .pclmul, .sse4_1 } },
    .{ .name = "adler32_x86_avx2", .features = &.{.avx2} },
    .{ .name = "huff_loop_x86_bmi2", .features = &.{ .bmi, .bmi2 } },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const kernel_backend = b.option(
        KernelBackend,
        "kernel-backend",
        "dispatch: pick kernels for the running CPU; portable: force every kernel to its portable twin",
    ) orelse .dispatch;

    const mod = b.addModule("zipir", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const kernel_options = b.addOptions();
    kernel_options.addOption(KernelBackend, "kernel_backend", kernel_backend);
    kernel_options.addOption(bool, "as_object", false);
    for (BACKENDS) |backend| {
        const mode = backendMode(target, backend.features);
        kernel_options.addOption(Mode, backend.name, mode);
        if (mode == .object) mod.addObject(backendObject(b, target, optimize, backend.name, backend.features));
    }
    mod.addOptions("kernel_options", kernel_options);

    const exe = b.addExecutable(.{
        .name = "zipir",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .strip = optimize == .ReleaseFast,
            .imports = &.{
                .{ .name = "zipir", .module = mod },
            },
        }),
    });
    if (target.result.cpu.arch == .x86_64 and target.result.os.tag == .linux and
        std.Target.x86.featureSetHasAll(target.result.cpu.features, .{ .avx2, .bmi, .bmi2, .fma, .f16c, .lzcnt, .movbe }))
    {
        exe.root_module.addObject(entryObject(b, target, optimize));
        exe.entry = .{ .symbol_name = "zipir_x86_64_entry" };
    }

    b.installArtifact(exe);

    const run_step = b.step("run", "Run zipir");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const scale_options = b.addOptions();
    scale_options.addOption(TestScale, "scale", .unit);
    const scale = scale_options.createModule();
    for ([_][]const u8{ "tests/gzip.zig", "tests/zlib.zig", "tests/deflate.zig", "tests/bgzf.zig", "tests/tar.zig", "tests/reader.zig", "tests/writer.zig", "tests/checksum.zig", "tests/zstd.zig" }) |suite| {
        const contracts = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(suite),
                .target = target,
                .optimize = optimize,
                .imports = &.{ .{ .name = "zipir", .module = mod }, .{ .name = "scale", .module = scale } },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(contracts).step);
    }

    const cli_options = b.addOptions();
    cli_options.addOptionPath("executable", exe.getEmittedBin());
    const cli_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cli_tests.root_module.addOptions("options", cli_options);
    test_step.dependOn(&b.addRunArtifact(cli_tests).step);

    const pack = b.addRunArtifact(exe);
    pack.setCwd(b.path("."));
    pack.addArgs(&.{ "tar", "create", "--format", "gzip", "--" });
    inline for (PACKAGE.paths) |path| pack.addArg(path);
    pack.has_side_effects = true;
    const archive_name = b.fmt("zipir-{s}-source.tar.gz", .{PACKAGE.version});
    const archive = pack.captureStdOut(.{ .basename = archive_name });
    const install_archive = b.addInstallFileWithDir(archive, .prefix, archive_name);
    b.step("source", "Write the source package dependents fetch").dependOn(&install_archive.step);
}

fn entryObject(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    var query = target.query;
    query.cpu_model = .baseline;
    query.cpu_features_add = .empty;
    query.cpu_features_sub = .empty;
    return b.addObject(.{ .name = "x86_64_entry", .use_llvm = true, .root_module = b.createModule(.{
        .root_source_file = b.path("src/cli/x86_64_entry.zig"),
        .target = b.resolveTargetQuery(query),
        .optimize = optimize,
        .single_threaded = true,
        .strip = optimize == .ReleaseFast,
    }) });
}

fn backendMode(target: std.Build.ResolvedTarget, features: []const std.Target.x86.Feature) Mode {
    if (target.result.cpu.arch != .x86_64) return .absent;
    for (features) |feature| {
        if (!std.Target.x86.featureSetHas(target.result.cpu.features, feature)) return .object;
    }
    return .direct;
}

fn backendObject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    features: []const std.Target.x86.Feature,
) *std.Build.Step.Compile {
    var query = target.query;
    query.cpu_model = .baseline;
    query.cpu_features_add = .empty;
    query.cpu_features_sub = .empty;
    for (features) |feature| query.cpu_features_add.addFeature(@intFromEnum(feature));
    const object_options = b.addOptions();
    object_options.addOption(bool, "as_object", true);
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("src/kernel/{s}.zig", .{name})),
        .target = b.resolveTargetQuery(query),
        .optimize = optimize,
        .single_threaded = true,
    });
    module.addOptions("kernel_options", object_options);
    return b.addObject(.{ .name = name, .root_module = module, .use_llvm = true });
}
