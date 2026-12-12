//! vow's tests, in a package of their own so an app that depends on vow
//! never sees their build code or dependencies.

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const variant: TestVariant = .{
        .optimize = optimize,
        .strip_sop = b.option(
            bool,
            "strip-sop",
            "Strip sop in the tests built by their own steps",
        ) orelse false,
    };
    const options: TestOptions = .{
        .skip_gpu_stalls = b.option(
            bool,
            "skip-gpu-stalls",
            "Skip the test cases that stall GPU work, which some drivers, like Mesa's, can't",
        ) orelse false,
        .skip_render_node = b.option(
            bool,
            "skip-render-node",
            "Skip the test cases whose display server needs a GPU's render node, like CI's runners",
        ) orelse false,
        .skip_desktops = b.option(
            bool,
            "skip-desktops",
            "Skip the test cases on a desktop's window manager or compositor, KWin's or GNOME's",
        ) orelse false,
    };
    const install_cycle_step = b.step("install-cycle", "Install the cycle test");
    const cycle_step = b.step("cycle", "Install and run the cycle test");
    const install_image_step = b.step("install-image", "Install the image test");
    const image_step = b.step("image", "Install and run the image test");
    const fuzz_step = b.step("fuzz", "Run the fuzz test once, or with --fuzz, fuzz it");
    const install_libvow_step = b.step("install-libvow", "Install the libvow test");
    const libvow_step = b.step("libvow", "Install and run the libvow test, of vow's C API");
    const install_race_step = b.step("install-race", "Install the race test");
    const race_step = b.step("race", "Install and run the race test");
    const install_stall_step = b.step("install-stall", "Install the stall test");
    const stall_step = b.step("stall", "Install and run the stall test");
    const install_create_step = b.step("install-create", "Install the create test");
    const create_step = b.step("create", "Install and run the create test");
    const install_orphan_step = b.step("install-orphan", "Install the orphan test");
    const orphan_step = b.step("orphan", "Install and run the orphan test");
    const install_unkillable_step = b.step("install-unkillable", "Install the unkillable test");
    const unkillable_step = b.step("unkillable", "Install and run the unkillable test");
    const errno_names_step = b.step(
        "errno-names",
        "Check that sop leaves std.os.linux.E's names out, in every build mode",
    );
    const run_examples_step = b.step(
        "run-examples",
        "Run the examples on a weston it starts itself",
    );
    const install_run_examples_step = b.step(
        "install-run-examples",
        "Install run_examples, which runs the example at a path in one mode",
    );
    const test_step = b.step(
        "test",
        "Run the tests, create in every variant, cycle on display servers it starts itself",
    );
    const shader_compiler = b.dependency("shader_compiler", .{
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    }).artifact("mr_glsl");
    const vow_dep = b.dependency("vow", .{});
    // one variant's vow_template, for the modules every variant shares
    const vow_template = vowTemplate(vow_dep, target, variant);
    const vulkan = vow_template.import_table.get("proto").?.import_table.get("vulkan").?;
    const linux = b.dependency("linux", .{}).module("linux");
    const x11 = b.dependency("x11", .{}).module("x11");
    // TODO(zig 0.18): selection gives display our x11; use .module("display")
    const display = b.createModule(.{
        .root_source_file = b.dependency("display", .{}).path("src/display.zig"),
        .imports = &.{
            .{ .name = "x11", .module = x11 },
            .{ .name = "wl", .module = b.dependency("wayland", .{}).module("wl") },
            .{ .name = "linux", .module = linux },
        },
    });
    const layer_control = b.createModule(.{
        .root_source_file = b.path("layer_control/layer_control.zig"),
    });
    const layer = b.addLibrary(.{
        .name = "VkLayer_vow_test",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("layer/layer.zig"),
            .target = target,
            .optimize = .Debug,
            // its thread runs the driver's vkSignalSemaphore, so it's a pthread
            .link_libc = true,
            .imports = &.{
                .{ .name = "vulkan", .module = vulkan },
                .{ .name = "layer_control", .module = layer_control },
            },
        }),
    });
    const layer_files = b.addWriteFiles();
    _ = layer_files.addCopyFile(layer.getEmittedBin(), "libVkLayer_vow_test.so");
    _ = layer_files.add("VkLayer_vow_test.json",
        \\{
        \\    "file_format_version": "1.2.0",
        \\    "layer": {
        \\        "name": "VK_LAYER_VOW_test",
        \\        "type": "GLOBAL",
        \\        "library_path": "./libVkLayer_vow_test.so",
        \\        "api_version": "1.3.0",
        \\        "implementation_version": "1",
        \\        "description": "Hangs or fails Vulkan commands for vow's tests"
        \\    }
        \\}
        \\
    );
    const layer_dir = layer_files.getDirectory();
    const install_layer = b.addInstallDirectory(.{
        .source_dir = layer_dir,
        .install_dir = .prefix,
        .install_subdir = "test-layer",
    });
    b.getInstallStep().dependOn(&install_layer.step);
    var shaders: std.StringArrayHashMapUnmanaged(*std.Build.Module) = .empty;
    const test_options = b.addOptions();
    test_options.addOption(bool, "skip_gpu_stalls", options.skip_gpu_stalls);
    const deadline = b.createModule(.{ .root_source_file = b.path("deadline/deadline.zig") });
    const temp_dir = b.createModule(.{
        .root_source_file = b.path("temp_dir/temp_dir.zig"),
        .imports = &.{
            .{ .name = "deadline", .module = deadline },
            .{ .name = "linux", .module = linux },
        },
    });
    const shared: TestShared = .{
        .vow_dep = vow_dep,
        .shader_compiler = shader_compiler,
        .shaders = &shaders,
        .display = display,
        .linux = linux,
        .x11 = x11,
        .deadline = deadline,
        .validation = b.createModule(.{
            .root_source_file = b.path("validation/validation.zig"),
            .imports = &.{
                .{ .name = "linux", .module = linux },
                .{ .name = "temp_dir", .module = temp_dir },
            },
        }),
        .server = b.createModule(.{
            .root_source_file = b.path("server/server.zig"),
            .imports = &.{
                .{ .name = "deadline", .module = deadline },
                .{ .name = "display", .module = display },
                .{ .name = "linux", .module = linux },
                .{ .name = "temp_dir", .module = temp_dir },
            },
        }),
        .layer_control = layer_control,
        .fuse = b.createModule(.{
            .root_source_file = b.path("fuse/fuse.zig"),
            .imports = &.{.{ .name = "linux", .module = linux }},
        }),
        .options = test_options.createModule(),
        .target = target,
        .variant = variant,
    };

    const cycle = b.addExecutable(.{
        .name = "cycle",
        .root_module = testModule(b, &shared, shared.variant, "cycle", &.{
            "cycle/cycle.vert",
            "cycle/cycle.frag",
        }),
    });
    const install_cycle = b.addInstallArtifact(cycle, .{});
    b.getInstallStep().dependOn(&install_cycle.step);
    install_cycle_step.dependOn(&install_cycle.step);
    install_cycle_step.dependOn(&install_layer.step);
    // xwayland with dri3-1.0 too fails on NVIDIA, whose Xwayland reads a dma-buf
    // without a modifier as block-linear
    for ([_][]const u8{ "xvfb", "weston_pixman", "weston_gl", "xwayland" }) |server| {
        const run = b.addRunArtifact(cycle);
        run.setName(b.fmt("cycle {s}", .{server}));
        run.addDirectoryArg(layer_dir);
        run.addArg(server);
        run.expectExitCode(0);
        cycle_step.dependOn(&run.step);
    }
    test_step.dependOn(cycle_step);

    const examples_dep = b.dependency("examples", .{
        .target = target,
        .optimize = variant.optimize,
    });
    const examples = [_]*std.Build.Step.Compile{
        examples_dep.artifact("triangle"),
        examples_dep.artifact("video"),
        examples_dep.artifact("modules"),
    };
    const run_examples = b.addExecutable(.{
        .name = "run_examples",
        .root_module = b.createModule(.{
            .root_source_file = b.path("run_examples/run_examples.zig"),
            .target = target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "linux", .module = linux },
                .{ .name = "deadline", .module = deadline },
                .{ .name = "server", .module = shared.server },
                .{ .name = "temp_dir", .module = temp_dir },
                .{ .name = "x11", .module = shared.x11 },
                .{
                    .name = "proto",
                    .module = examples[0].root_module.import_table.get("vow_template").?
                        .import_table.get("proto").?,
                },
            },
        }),
    });
    install_run_examples_step.dependOn(&b.addInstallArtifact(run_examples, .{}).step);
    for (examples) |example| {
        for ([_][]const u8{
            "x11",
            "x11_dmabuf",
            "x11_kwin",
            "wayland",
            "sop_killed",
            "sop_killed_loading",
            "sop_crash",
            "sop_abort",
            "sop_signals",
            "wayland_fake",
            "wayland_fake_restart",
            "sway",
            "sway_dmabuf",
            "kwin",
            "kwin_qpainter",
            "gnome",
            "gnome_x11",
        }) |mode| {
            if (options.skip_render_node and std.mem.eql(u8, mode, "sway_dmabuf")) continue;
            if (options.skip_desktops and isDesktopMode(mode)) continue;
            const run = b.addRunArtifact(run_examples);
            run.setName(b.fmt("run_examples {s} {s}", .{ example.name, mode }));
            run.addArtifactArg(example);
            run.addArg(mode);
            run.expectExitCode(0);
            run_examples_step.dependOn(&run.step);
        }
    }
    const c_triangle = examples_dep.artifact("c_triangle");
    for ([_][]const u8{ "x11", "x11_dmabuf", "wayland" }) |mode| {
        const run = b.addRunArtifact(run_examples);
        run.setName(b.fmt("run_examples c_triangle {s}", .{mode}));
        run.addArtifactArg(c_triangle);
        run.addArg(mode);
        run.expectExitCode(0);
        run_examples_step.dependOn(&run.step);
    }
    test_step.dependOn(run_examples_step);

    const image = b.addExecutable(.{
        .name = "image",
        .root_module = testModule(b, &shared, shared.variant, "image", &.{
            "fuzz/solid.vert",
            "fuzz/solid.frag",
            "image/rects.vert",
        }),
    });
    _ = addInstallAndRun(b, image, install_image_step, image_step, .{ .cache = true });
    test_step.dependOn(image_step);

    const libvow = b.addExecutable(.{
        .name = "libvow",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = variant.optimize,
            .link_libc = true,
        }),
    });
    libvow.root_module.addCSourceFile(.{
        .file = b.path("libvow/libvow.c"),
        .flags = &.{
            "-std=c23",
            "-Wall",
            "-Wextra",
            "-Werror",
            // clang warns about the host's GCC installs, which zig cc doesn't use
            "-Wno-gcc-install-dir-libstdcxx",
            b.fmt("-DVOW_TEST_RUNTIME_SAFETY={d}", .{@intFromBool(switch (variant.optimize) {
                .debug, .safe => true,
                .fast, .small => false,
            })}),
        },
    });
    libvow.root_module.linkLibrary(vow_dep.artifact(b.fmt("vow-{t}-{t}-unstripped", .{
        target.result.cpu.arch,
        variant.optimize,
    })));
    const libvow_shaders = b.addWriteFiles();
    for ([_][]const u8{ "fuzz/solid.vert", "fuzz/solid.frag", "image/rects.vert" }) |shader| {
        _ = libvow_shaders.addCopyFile(
            shaderModule(b, &shared, shader).root_source_file.?,
            spirvName(b, shader),
        );
    }
    libvow.root_module.addEmbedPath(libvow_shaders.getDirectory());
    _ = addInstallAndRun(b, libvow, install_libvow_step, libvow_step, .{ .cache = true });
    test_step.dependOn(libvow_step);

    const race = b.addExecutable(.{
        .name = "race",
        .root_module = testModule(b, &shared, shared.variant, "race", &.{}),
    });
    const run_race = addInstallAndRun(b, race, install_race_step, race_step, .{ .cache = true });
    run_race.addDirectoryArg(layer_dir);
    install_race_step.dependOn(&install_layer.step);
    test_step.dependOn(race_step);

    const stall = b.addExecutable(.{
        .name = "stall",
        .root_module = testModule(b, &shared, shared.variant, "stall", &.{}),
    });
    const run_stall = addInstallAndRun(b, stall, install_stall_step, stall_step, .{
        .cache = true,
    });
    run_stall.addDirectoryArg(layer_dir);
    install_stall_step.dependOn(&install_layer.step);
    test_step.dependOn(stall_step);

    const create = b.addExecutable(.{
        .name = "create",
        .root_module = testModule(b, &shared, shared.variant, "create", &.{
            "fuzz/solid.vert",
            "fuzz/solid.frag",
        }),
    });
    const run_create = addInstallAndRun(b, create, install_create_step, create_step, .{
        .cache = true,
    });
    run_create.addDirectoryArg(layer_dir);
    _ = run_create.addOutputDirectoryArg("lib");
    install_create_step.dependOn(&install_layer.step);
    // under the validation layer it skips a case, which the variants below run
    const run_create_validation = b.addRunArtifact(create);
    run_create_validation.setName("create under the validation layer");
    run_create_validation.addDirectoryArg(layer_dir);
    _ = run_create_validation.addOutputDirectoryArg("lib");
    run_create_validation.addArg("validation");
    run_create_validation.expectExitCode(0);
    test_step.dependOn(&run_create_validation.step);

    const unkillable = b.addExecutable(.{
        .name = "unkillable",
        .root_module = testModule(b, &shared, shared.variant, "unkillable", &.{}),
    });
    const run_unkillable = addInstallAndRun(
        b,
        unkillable,
        install_unkillable_step,
        unkillable_step,
        .{ .cache = true },
    );
    run_unkillable.addDirectoryArg(layer_dir);
    _ = run_unkillable.addOutputDirectoryArg("mount");
    install_unkillable_step.dependOn(&install_layer.step);
    test_step.dependOn(unkillable_step);
    // what it checks of a stuck sop's evidence depends on the variant
    for (std.enums.values(std.lang.Optimize)) |test_optimize| {
        for ([_]bool{ false, true }) |strip_sop| {
            const test_variant: TestVariant = .{
                .optimize = test_optimize,
                .strip_sop = strip_sop,
            };
            const variant_create = b.addExecutable(.{
                .name = b.fmt("create-{t}{s}", .{
                    test_optimize,
                    if (strip_sop) "-stripped" else "",
                }),
                .root_module = testModule(b, &shared, test_variant, "create", &.{
                    "fuzz/solid.vert",
                    "fuzz/solid.frag",
                }),
            });
            const run = b.addRunArtifact(variant_create);
            run.addDirectoryArg(layer_dir);
            _ = run.addOutputDirectoryArg("lib");
            run.expectExitCode(0);
            test_step.dependOn(&run.step);
        }
    }

    const errno_names = b.addExecutable(.{
        .name = "errno_names",
        .root_module = b.createModule(.{
            .root_source_file = b.path("errno_names/errno_names.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "linux", .module = linux }},
        }),
    });
    for (std.enums.values(std.lang.Optimize)) |sop_optimize| {
        // debug info names every enum value, so only stripped builds tell
        const control = b.addExecutable(.{
            .name = b.fmt("errno_names_control-{t}", .{sop_optimize}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("errno_names/control.zig"),
                .target = target,
                .optimize = sop_optimize,
                .strip = true,
            }),
        });
        const check_control = b.addRunArtifact(errno_names);
        check_control.addArg("present");
        check_control.addArtifactArg(control);
        errno_names_step.dependOn(&check_control.step);
        const check_sop = b.addRunArtifact(errno_names);
        check_sop.addArg("absent");
        check_sop.addFileArg(vow_dep.namedLazyPath(b.fmt("sop-{t}-{t}-stripped", .{
            target.result.cpu.arch,
            sop_optimize,
        })));
        errno_names_step.dependOn(&check_sop.step);
    }
    test_step.dependOn(errno_names_step);

    const orphan = b.addExecutable(.{
        .name = "orphan",
        .root_module = testModule(b, &shared, shared.variant, "orphan", &.{}),
    });
    _ = addInstallAndRun(b, orphan, install_orphan_step, orphan_step, .{ .cache = true });
    test_step.dependOn(orphan_step);

    const stackscan = b.addTest(.{
        .name = "stackscan",
        .root_module = b.createModule(.{
            .root_source_file = vow_dep.path("stackscan/stackscan.zig"),
            .target = target,
            .optimize = variant.optimize,
            .imports = &.{.{ .name = "linux", .module = linux }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(stackscan).step);

    // fuzzes sop's checks of the configuration with --fuzz
    const proto = b.addTest(.{
        .name = "proto",
        .root_module = b.createModule(.{
            .root_source_file = vow_dep.path("proto/proto.zig"),
            .target = target,
            .optimize = variant.optimize,
            .imports = &.{.{ .name = "vulkan", .module = vulkan }},
        }),
        // the fuzzer's coverage instrumentation needs LLVM
        .use_llvm = true,
    });
    test_step.dependOn(&b.addRunArtifact(proto).step);

    const test_runner = b.dependency("patch", .{
        .source = b.graph.path(.zig_lib, "compiler"),
        .patches = &[_]std.Build.LazyPath{b.path("fuzz/test-runner-fuzz-environ.patch")},
    }).namedLazyPath("patched");
    const fuzz = b.addTest(.{
        .name = "fuzz",
        .root_module = testModule(b, &shared, shared.variant, "fuzz", &.{
            "fuzz/solid.vert",
            "fuzz/solid.frag",
            "fuzz/textured.vert",
            "fuzz/textured.frag",
            "image/rects.vert",
        }),
        .test_runner = .{ .path = test_runner.path(b, "test_runner.zig"), .mode = .server },
        // the fuzzer's coverage instrumentation needs LLVM
        .use_llvm = true,
    });
    const run_fuzz = b.addRunArtifact(fuzz);
    fuzz_step.dependOn(&run_fuzz.step);
    test_step.dependOn(fuzz_step);
}

fn isDesktopMode(mode: []const u8) bool {
    for ([_][]const u8{ "x11_kwin", "kwin", "kwin_qpainter", "gnome", "gnome_x11" }) |desktop| {
        if (std.mem.eql(u8, mode, desktop)) return true;
    }
    return false;
}

const TestOptions = struct {
    skip_gpu_stalls: bool,
    /// sway's GLES2 renderer needs one.
    skip_render_node: bool,
    skip_desktops: bool,
};

/// How a test and its sop are built.
const TestVariant = struct {
    optimize: std.lang.Optimize,
    strip_sop: bool,
};

/// cache: the run's result is cached, for a test that prints nothing when
/// it passes, since Zig shows a checked run's output even then.
fn addInstallAndRun(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    run_step: *std.Build.Step,
    opt: struct { cache: bool },
) *std.Build.Step.Run {
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    install_step.dependOn(&install.step);
    const run = b.addRunArtifact(exe);
    // a run with no check and no output file reruns every time
    if (opt.cache) run.expectExitCode(0);
    run.step.dependOn(&install.step);
    run_step.dependOn(&run.step);
    return run;
}

const TestShared = struct {
    vow_dep: *std.Build.Dependency,
    shader_compiler: *std.Build.Step.Compile,
    /// Each shader's module, by its path in test, so each compiles once.
    shaders: *std.StringArrayHashMapUnmanaged(*std.Build.Module),
    display: *std.Build.Module,
    linux: *std.Build.Module,
    x11: *std.Build.Module,
    deadline: *std.Build.Module,
    server: *std.Build.Module,
    validation: *std.Build.Module,
    layer_control: *std.Build.Module,
    fuse: *std.Build.Module,
    options: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    variant: TestVariant,
};

/// The vow_template whose sop is built as the variant says.
fn vowTemplate(
    vow_dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    variant: TestVariant,
) *std.Build.Module {
    return vow_dep.module(vow_dep.builder.fmt("vow_template-{t}-{t}-{s}", .{
        target.result.cpu.arch,
        variant.optimize,
        if (variant.strip_sop) "stripped" else "unstripped",
    }));
}

/// shaders: paths in test, each imported by its basename and .spv.
fn testModule(
    b: *std.Build,
    shared: *const TestShared,
    variant: TestVariant,
    name: []const u8,
    shaders: []const []const u8,
) *std.Build.Module {
    const shader_imports = b.allocator.alloc(std.Build.Module.Import, shaders.len) catch
        @panic("OOM");
    for (shaders, shader_imports) |shader, *import| {
        import.* = .{ .name = spirvName(b, shader), .module = shaderModule(b, shared, shader) };
    }
    const variant_options = b.addOptions();
    variant_options.addOption(bool, "strip_sop", variant.strip_sop);
    const vow_template = vowTemplate(shared.vow_dep, shared.target, variant);
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("{s}/{s}.zig", .{ name, name })),
        .target = shared.target,
        .optimize = variant.optimize,
        .imports = &.{
            .{ .name = "display", .module = shared.display },
            .{ .name = "vow_template", .module = vow_template },
            .{ .name = "vow_config", .module = shared.vow_dep.module("vow_config") },
            // vow_template's own, so its types are vow's
            .{ .name = "proto", .module = vow_template.import_table.get("proto").? },
            .{ .name = "variant", .module = variant_options.createModule() },
            .{ .name = "linux", .module = shared.linux },
            .{ .name = "x11", .module = shared.x11 },
            .{ .name = "deadline", .module = shared.deadline },
            .{ .name = "server", .module = shared.server },
            .{ .name = "validation", .module = shared.validation },
            .{ .name = "layer_control", .module = shared.layer_control },
            .{ .name = "fuse", .module = shared.fuse },
            .{ .name = "options", .module = shared.options },
        },
    });
    for (shader_imports) |import| module.addImport(import.name, import.module);
    return module;
}

fn spirvName(b: *std.Build, shader: []const u8) []const u8 {
    return b.fmt("{s}.spv", .{std.fs.path.basename(shader)});
}

/// The shader's module, at its path in test, compiled once.
fn shaderModule(
    b: *std.Build,
    shared: *const TestShared,
    shader: []const u8,
) *std.Build.Module {
    const entry = shared.shaders.getOrPut(b.allocator, shader) catch @panic("OOM");
    if (!entry.found_existing) entry.value_ptr.* = compileShader(
        b,
        shared.shader_compiler,
        b.path(shader),
        spirvName(b, shader),
    );
    return entry.value_ptr.*;
}

/// A module whose root file is the SPIR-V the shader compiles to, so the
/// configuration can @embedFile it by the module's name.
fn compileShader(
    b: *std.Build,
    shader_compiler: *std.Build.Step.Compile,
    src: std.Build.LazyPath,
    // with --fuzz, zig's run steps with the same arguments and output name
    // share an output directory, whatever their input files
    basename: []const u8,
) *std.Build.Module {
    const run = b.addRunArtifact(shader_compiler);
    run.addArgs(&.{ "--target", "Vulkan-1.3" });
    run.addFileArg(src);
    return b.createModule(.{ .root_source_file = run.addOutputFileArg(basename) });
}

const std = @import("std");
