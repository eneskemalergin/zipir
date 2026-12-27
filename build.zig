//! Build zipir with Zig 0.16 or 0.17; only `FAST` and the arguments of `zig build run` depend on which. `BACKENDS`
//! lists every CPU-specific kernel; they are wired here and nowhere else. `zig build source` writes the package that
//! dependents fetch: every `.paths` entry of `build.zig.zon`, archived by zipir's own `tar create` (owner 0, time 0,
//! directory contents sorted), so the same tree gives the same bytes on every host. The contract suites run at
//! `TestScale.unit`, several to a program, because every test program carries the standard library; `validation/`
//! compiles the same suite files at `full` and `long`. The command's tests run in the folder of the command they test,
//! so a new build of it does not rebuild them. A Linux command built for the x86-64-v3 set starts in
//! `src/cli/x86_64_entry.zig`, which stops with a message on a CPU without the set.

const std = @import("std");

const PACKAGE = @import("build.zig.zon");

const KernelBackend = enum { dispatch, portable };
const Mode = enum { direct, object, absent };

pub const TestScale = enum { unit, full, long };

const FAST: std.builtin.OptimizeMode = if (@hasField(std.builtin.OptimizeMode, "ReleaseFast")) .ReleaseFast else .fast;

const SUITES = [_]struct { name: []const u8, root: []const u8, what: []const u8 }{
    .{
        .name = "deflate",
        .root = "tests/deflate_group.zig",
        .what = "Run the gzip, zlib, raw DEFLATE, BGZF, tar, and reader suites",
    },
    .{ .name = "zstd", .root = "tests/zstd_group.zig", .what = "Run the zstd, writer, and checksum suites" },
    .{ .name = "lz", .root = "tests/lz_group.zig", .what = "Run the LZ4 and Snappy suites" },
};

const BACKENDS = [_]struct { name: []const u8, features: []const std.Target.x86.Feature }{
    .{ .name = "crc32_x86_pclmul", .features = &.{ .pclmul, .sse4_1 } },
    .{ .name = "adler32_x86_avx2", .features = &.{.avx2} },
    .{ .name = "huff_loop_x86_bmi2", .features = &.{ .sse4_1, .bmi, .bmi2 } },
    .{ .name = "crc32c_lanes", .features = &.{ .sse4_2, .pclmul } },
    .{ .name = "snappy_loop_x86_avx2", .features = &.{.avx2} },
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
        const mode = if (kernel_backend == .portable) .absent else backendMode(target, backend.features);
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
            .strip = optimize == FAST,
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

    if (@hasField(std.Build, "args")) {
        if (b.args) |args| run_cmd.addArgs(args);
    } else run_cmd.addPassthruArgs();

    const test_step = b.step("test", "Run every test");
    _ = addTests(b, test_step, "Run the tests inside src/", .{ .name = "unit", .root_module = mod });

    const scale_options = b.addOptions();
    scale_options.addOption(TestScale, "scale", .unit);
    const scale = scale_options.createModule();
    for (SUITES) |suites| {
        _ = addTests(b, test_step, suites.what, .{
            .name = suites.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(suites.root),
                .target = target,
                .optimize = optimize,
                .strip = optimize == FAST,
                .imports = &.{ .{ .name = "zipir", .module = mod }, .{ .name = "scale", .module = scale } },
            }),
        });
    }

    const run_cli_tests = addTests(b, test_step, "Run the tests of the command", .{
        .name = "cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/cli.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize == FAST,
        }),
    });
    run_cli_tests.setCwd(exe.getEmittedBinDirectory());
    run_cli_tests.addFileInput(exe.getEmittedBin());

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

fn addTests(b: *std.Build, all: *std.Build.Step, what: []const u8, options: std.Build.TestOptions) *std.Build.Step.Run {
    const run = b.addRunArtifact(b.addTest(options));
    b.step(b.fmt("test-{s}", .{options.name}), what).dependOn(&run.step);
    all.dependOn(&run.step);
    return run;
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
        .strip = optimize == FAST,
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
    for (features) |feature| {
        query.cpu_features_add.addFeature(@intFromEnum(feature));
        query.cpu_features_sub.removeFeature(@intFromEnum(feature));
    }
    const object_options = b.addOptions();
    object_options.addOption(KernelBackend, "kernel_backend", .dispatch);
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
