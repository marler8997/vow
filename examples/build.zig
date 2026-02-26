const std = @import("std");
const vow_build = @import("vow");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const display = b.dependency("display", .{}).module("display");
    const linux = b.dependency("linux", .{}).module("linux");
    const vow_dep = b.dependency("vow", .{});
    const shader_compiler = b.dependency("shader_compiler", .{
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    }).artifact("mr_glsl");

    for ([_][]const u8{ "triangle", "video" }) |name| {
        const vow_config = b.createModule(.{
            .root_source_file = b.path(b.fmt("{s}/vow_config.zig", .{name})),
            .imports = &.{
                .{
                    .name = b.fmt("{s}.vert.spv", .{name}),
                    .module = compileShader(b, shader_compiler, b.path(b.fmt(
                        "{s}/{s}.vert",
                        .{ name, name },
                    ))),
                },
                .{
                    .name = b.fmt("{s}.frag.spv", .{name}),
                    .module = compileShader(b, shader_compiler, b.path(b.fmt(
                        "{s}/{s}.frag",
                        .{ name, name },
                    ))),
                },
            },
        });
        // vow's module, with sop built from the same vow_config
        const vow = vow_build.configure(b, vow_dep, vow_config, target, optimize);
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("{s}/{s}.zig", .{ name, name })),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "display", .module = display },
                    .{ .name = "vow", .module = vow },
                    .{ .name = "linux", .module = linux },
                },
            }),
        });
        const install = b.addInstallArtifact(exe, .{});
        b.getInstallStep().dependOn(&install.step);
        b.step(b.fmt("install-{s}", .{name}), b.fmt("Install the {s} example", .{name}))
            .dependOn(&install.step);
        const run = b.addRunArtifact(exe);
        run.step.dependOn(&install.step);
        b.step(name, b.fmt("Install and run the {s} example", .{name})).dependOn(&run.step);
    }
}

/// A module whose root file is the SPIR-V the shader compiles to, so the
/// configuration can @embedFile it by the module's name.
fn compileShader(
    b: *std.Build,
    shader_compiler: *std.Build.Step.Compile,
    src: std.Build.LazyPath,
) *std.Build.Module {
    const run = b.addRunArtifact(shader_compiler);
    run.addArgs(&.{ "--target", "Vulkan-1.3" });
    run.addFileArg(src);
    return b.createModule(.{ .root_source_file = run.addOutputFileArg("shader.spv") });
}
