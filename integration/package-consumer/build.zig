//! An outside package that depends on zipir by path, as a dependent project does, and tests the public module, in the
//! program itself and in an object built for release. The object takes the portable kernels: the others have one name
//! in the whole program, so two copies of zipir would clash.

const std = @import("std");

const FAST: std.builtin.OptimizeMode = if (@hasField(std.builtin.OptimizeMode, "ReleaseFast")) .ReleaseFast else .fast;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zipir = b.dependency("zipir", .{ .target = target, .optimize = optimize });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zipir", .module = zipir.module("zipir") }},
        }),
    });
    const portable = b.dependency("zipir", .{ .target = target, .optimize = FAST, .@"kernel-backend" = .portable });
    const object = b.addObject(.{
        .name = "package_object",
        .root_module = b.createModule(.{
            .root_source_file = b.path("object.zig"),
            .target = target,
            .optimize = FAST,
            .imports = &.{.{ .name = "zipir", .module = portable.module("zipir") }},
        }),
    });
    tests.root_module.addObject(object);
    tests.root_module.addAnonymousImport("package_object", .{ .root_source_file = object.getEmittedBin() });
    b.step("test", "Test the zipir module from an outside package").dependOn(&b.addRunArtifact(tests).step);
}
