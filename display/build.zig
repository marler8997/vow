const std = @import("std");

pub fn build(b: *std.Build) void {
    const imports = [_]std.Build.Module.Import{
        .{ .name = "x11", .module = b.dependency("x11", .{}).module("x11") },
        .{ .name = "wl", .module = b.dependency("wayland", .{}).module("wl") },
        .{ .name = "linux", .module = b.dependency("linux", .{}).module("linux") },
    };
    _ = b.addModule("display", .{
        .root_source_file = b.path("src/display.zig"),
        .imports = &imports,
    });

    const test_step = b.step("test", "Run the tests");
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/display.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .imports = &imports,
    }) });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
