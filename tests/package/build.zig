const std = @import("std");

/// A program that depends on zeptos as a user's does, with the stand-in for the model provider.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zeptos = b.dependency("zeptos", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{ .name = "consumer", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zeptos", .module = zeptos.module("zeptos") }},
    }) });
    b.installArtifact(exe);
    b.installArtifact(zeptos.artifact("zeptos-mock"));
}
