const std = @import("std");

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

    const vow_template = vow_dep.module(b.fmt("vow_template-{t}-{t}-unstripped", .{
        target.result.cpu.arch,
        optimize,
    }));
    for ([_][]const u8{ "triangle", "video", "modules" }) |name| {
        const root = b.createModule(.{
            .root_source_file = b.path(b.fmt("{s}/{s}.zig", .{ name, name })),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "display", .module = display },
                .{ .name = "vow_template", .module = vow_template },
                .{ .name = "linux", .module = linux },
            },
        });
        addShaders(b, shader_compiler, root, name);
        if (std.mem.eql(u8, name, "modules")) {
            const backdrop = b.createModule(.{
                .root_source_file = b.path("backdrop/backdrop.zig"),
                .imports = &.{.{ .name = "vow_config", .module = vow_dep.module("vow_config") }},
            });
            addShaders(b, shader_compiler, backdrop, "backdrop");
            root.addImport("backdrop", backdrop);
        }
        const exe = b.addExecutable(.{ .name = name, .root_module = root });
        const install = b.addInstallArtifact(exe, .{});
        b.getInstallStep().dependOn(&install.step);
        b.step(b.fmt("install-{s}", .{name}), b.fmt("Install the {s} example", .{name}))
            .dependOn(&install.step);
        const run = b.addRunArtifact(exe);
        run.step.dependOn(&install.step);
        b.step(name, b.fmt("Install and run the {s} example", .{name})).dependOn(&run.step);
    }

    const c_triangle = b.addExecutable(.{
        .name = "c_triangle",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    // clang warns about the host's GCC installs, which zig cc doesn't use
    const c_flags = [_][]const u8{
        "-std=c23",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-Wno-gcc-install-dir-libstdcxx",
    };
    c_triangle.root_module.addCSourceFiles(.{
        .root = b.path("c_triangle"),
        .files = &.{"triangle.c"},
        .flags = &c_flags,
    });
    c_triangle.root_module.linkLibrary(b.dependency("display", .{
        .target = target,
        .optimize = optimize,
    }).artifact("display"));
    c_triangle.root_module.linkLibrary(vow_dep.artifact(b.fmt("vow-{t}-{t}-unstripped", .{
        target.result.cpu.arch,
        optimize,
    })));
    // the triangle example's shaders, for triangle.c to #embed
    const shaders = b.addWriteFiles();
    for ([_][]const u8{ "vert", "frag" }) |stage| {
        _ = shaders.addCopyFile(
            compileShader(b, shader_compiler, b.path(b.fmt("triangle/triangle.{s}", .{stage}))),
            b.fmt("triangle.{s}.spv", .{stage}),
        );
    }
    c_triangle.root_module.addEmbedPath(shaders.getDirectory());
    const install = b.addInstallArtifact(c_triangle, .{});
    b.getInstallStep().dependOn(&install.step);
    b.step("install-c_triangle", "Install the triangle example in C").dependOn(&install.step);
    const run = b.addRunArtifact(c_triangle);
    run.step.dependOn(&install.step);
    b.step("c_triangle", "Install and run the triangle example in C").dependOn(&run.step);
}

/// <name>/<name>.vert and .frag, compiled and imported by the module as
/// <name>.vert.spv and <name>.frag.spv, so its configuration can @embedFile
/// them.
fn addShaders(
    b: *std.Build,
    shader_compiler: *std.Build.Step.Compile,
    module: *std.Build.Module,
    name: []const u8,
) void {
    for ([_][]const u8{ "vert", "frag" }) |stage| {
        module.addImport(b.fmt("{s}.{s}.spv", .{ name, stage }), b.createModule(.{
            .root_source_file = compileShader(
                b,
                shader_compiler,
                b.path(b.fmt("{s}/{s}.{s}", .{ name, name, stage })),
            ),
        }));
    }
}

/// The SPIR-V the shader compiles to.
fn compileShader(
    b: *std.Build,
    shader_compiler: *std.Build.Step.Compile,
    src: std.Build.LazyPath,
) std.Build.LazyPath {
    const run = b.addRunArtifact(shader_compiler);
    run.addArgs(&.{ "--target", "Vulkan-1.3" });
    run.addFileArg(src);
    return run.addOutputFileArg("shader.spv");
}
