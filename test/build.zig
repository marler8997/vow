//! vow's tests, in a package of their own so an app that depends on vow
//! never sees their build code or dependencies.

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const variant: TestVariant = .{
        .optimize = optimize,
        .sop_optimize = b.option(
            std.lang.Optimize,
            "sop-optimize",
            "sop's build mode, safe or small, in the tests built by their own steps",
        ) orelse .safe,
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
            "Skip the test cases whose display server needs a GPU's render node, like CI's " ++
                "runners, and expect shared memory where a render node would give dma-bufs",
        ) orelse false,
        .skip_desktops = b.option(
            bool,
            "skip-desktops",
            "Skip the test cases on a desktop's window manager or compositor, KWin's or GNOME's",
        ) orelse false,
        .skip_memory_exports = b.option(
            bool,
            "skip-memory-exports",
            "Skip the test cases that make sop export its memory as dma-bufs, which lavapipe " ++
                "can't without /dev/udmabuf, like on CI's runners",
        ) orelse false,
        .skip_modes = b.option(
            []const []const u8,
            "skip-mode",
            "Skip a run_examples mode, such as x11_kwin or kwin_qpainter, which a newer " ++
                "KWin doesn't have",
        ) orelse &.{},
    };
    for (options.skip_modes) |mode| known: {
        for ([_][]const []const u8{ &example_modes, &c_triangle_modes, &two_window_modes }) |modes| {
            for (modes) |known| if (std.mem.eql(u8, mode, known)) break :known;
        }
        std.log.err("-Dskip-mode={s} isn't a run_examples mode", .{mode});
        std.process.exit(1);
    }
    const install_cycle_step = b.step("install-cycle", "Install the cycle test");
    const cycle_step = b.step("cycle", "Install and run the cycle test");
    const install_image_step = b.step("install-image", "Install the image test");
    const image_step = b.step("image", "Install and run the image test");
    const fuzz_step = b.step("fuzz", "Run the fuzz test once, or with --fuzz, fuzz it");
    const install_libvow_step = b.step("install-libvow", "Install the libvow test");
    const libvow_step = b.step("libvow", "Install and run the libvow test, of vow's C API");
    const install_libc_step = b.step(
        "install-libc",
        "Install the libc test, which CI runs in containers of other distributions",
    );
    const install_race_step = b.step("install-race", "Install the race test");
    const race_step = b.step("race", "Install and run the race test");
    const install_stall_step = b.step("install-stall", "Install the stall test");
    const stall_step = b.step("stall", "Install and run the stall test");
    const install_hang_step = b.step("install-hang", "Install the hang test");
    const hang_step = b.step("hang", "Install and run the hang test");
    const install_create_step = b.step("install-create", "Install the create test");
    const create_step = b.step("create", "Install and run the create test");
    const install_orphan_step = b.step("install-orphan", "Install the orphan test");
    const orphan_step = b.step("orphan", "Install and run the orphan test");
    const install_x11_refused_step = b.step("install-x11-refused", "Install the x11_refused test");
    const x11_refused_step = b.step("x11-refused", "Install and run the x11_refused test");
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
        "Run the tests, most in every build mode, cycle on display servers it starts itself",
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
    const layer_dir = testLayer(b, target, vulkan, layer_control);
    const install_layer = b.addInstallDirectory(.{
        .source_dir = layer_dir,
        .install_dir = .prefix,
        .install_subdir = "test-layer",
    });
    b.getInstallStep().dependOn(&install_layer.step);
    var shaders: std.StringArrayHashMapUnmanaged(*std.Build.Module) = .empty;
    const test_options = b.addOptions();
    test_options.addOption(bool, "skip_gpu_stalls", options.skip_gpu_stalls);
    test_options.addOption(bool, "skip_memory_exports", options.skip_memory_exports);
    const deadline = b.createModule(.{
        .root_source_file = b.path("deadline/deadline.zig"),
        .imports = &.{.{ .name = "proto", .module = vow_template.import_table.get("proto").? }},
    });
    const temp_dir = b.createModule(.{
        .root_source_file = b.path("temp_dir/temp_dir.zig"),
        .imports = &.{
            .{ .name = "deadline", .module = deadline },
            .{ .name = "linux", .module = linux },
        },
    });
    const sop_log = b.createModule(.{
        .root_source_file = b.path("sop_log/sop_log.zig"),
        .imports = &.{.{ .name = "linux", .module = linux }},
    });
    const driver_faults = b.createModule(.{
        .root_source_file = b.path("driver_faults/driver_faults.zig"),
        .imports = &.{.{ .name = "proto", .module = vow_template.import_table.get("proto").? }},
    });
    const shared: TestShared = .{
        .vow_dep = vow_dep,
        .shader_compiler = shader_compiler,
        .shaders = &shaders,
        .display = display,
        .linux = linux,
        .x11 = x11,
        .deadline = deadline,
        .vow_log = b.createModule(.{ .root_source_file = b.path("vow_log/vow_log.zig") }),
        .sop_log = sop_log,
        .devices = b.createModule(.{
            .root_source_file = b.path("devices/devices.zig"),
            .imports = &.{
                .{ .name = "deadline", .module = deadline },
                .{ .name = "driver_faults", .module = driver_faults },
                .{ .name = "linux", .module = linux },
                .{ .name = "proto", .module = vow_template.import_table.get("proto").? },
                .{ .name = "sop_log", .module = sop_log },
            },
        }),
        .sop_stack = b.createModule(.{
            .root_source_file = b.path("sop_stack/sop_stack.zig"),
            .imports = &.{
                .{ .name = "deadline", .module = deadline },
                .{ .name = "linux", .module = linux },
                .{ .name = "sop_log", .module = sop_log },
            },
        }),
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

    const cycle_shaders: []const []const u8 = &.{ "cycle/cycle.vert", "cycle/cycle.frag" };
    const cycle = b.addExecutable(.{
        .name = "cycle",
        .root_module = testModule(b, &shared, shared.variant, "cycle", cycle_shaders),
    });
    const install_cycle = b.addInstallArtifact(cycle, .{});
    b.getInstallStep().dependOn(&install_cycle.step);
    install_cycle_step.dependOn(&install_cycle.step);
    install_cycle_step.dependOn(&install_layer.step);
    // xwayland with dri3-1.0 too fails on NVIDIA, whose Xwayland reads a dma-buf
    // without a modifier as block-linear
    for ([_][]const u8{ "xvfb", "weston_pixman", "weston_gl", "xwayland" }) |server| {
        const run = addGpuRun(b, cycle);
        run.setName(b.fmt("cycle {s}", .{server}));
        run.addDirectoryArg(layer_dir);
        run.addArg(server);
        if (std.mem.eql(u8, server, "weston_gl") or std.mem.eql(u8, server, "xwayland")) {
            run.addArg(if (options.skip_render_node) "shm" else "dmabufs");
        }
        run.expectExitCode(0);
        cycle_step.dependOn(&run.step);
    }
    test_step.dependOn(cycle_step);
    // the display servers that need no GPU, one for X11 and one for Wayland
    addVariantRuns(b, &shared, "cycle", .{
        .shaders = cycle_shaders,
        .layer_dir = layer_dir,
        .arg_lists = &.{ &.{"xvfb"}, &.{"weston_pixman"} },
    }, test_step);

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
                .{ .name = "layer_control", .module = shared.layer_control },
                .{ .name = "x11", .module = shared.x11 },
                // deadline imports this proto too, and a file can belong to
                // only one module
                .{ .name = "proto", .module = vow_template.import_table.get("proto").? },
            },
        }),
    });
    install_run_examples_step.dependOn(&b.addInstallArtifact(run_examples, .{}).step);
    const libwayland_server = if (options.skip_desktops) null else libwayland.serverDir(b);
    for (examples) |example| {
        for (example_modes) |mode| {
            if (options.skip_render_node and needsRenderNode(mode)) continue;
            if (options.skip_desktops and isDesktopMode(mode)) continue;
            if (isSkippedMode(options, mode)) continue;
            const run = addGpuRun(b, run_examples);
            run.setName(b.fmt("run_examples {s} {s}", .{ example.name, mode }));
            run.addArtifactArg(example);
            run.addArg(mode);
            if (isDmabufMode(mode)) run.addArg(expectedPresenting(options));
            if (std.mem.eql(u8, mode, "kwin") or std.mem.eql(u8, mode, "kwin_qpainter")) {
                if (libwayland_server) |dir| run.addDirectoryArg(dir);
            }
            run.expectExitCode(0);
            run_examples_step.dependOn(&run.step);
        }
    }
    // vow's present paths, which compile in the app's build mode
    for (std.enums.values(std.lang.Optimize)) |example_optimize| {
        if (example_optimize == variant.optimize) continue;
        const triangle = b.dependency("examples", .{
            .target = target,
            .optimize = example_optimize,
        }).artifact("triangle");
        for ([_][]const u8{ "x11", "x11_dmabuf", "wayland" }) |mode| {
            if (isSkippedMode(options, mode)) continue;
            const run = addGpuRun(b, run_examples);
            run.setName(b.fmt("run_examples triangle-{t} {s}", .{ example_optimize, mode }));
            run.addArtifactArg(triangle);
            run.addArg(mode);
            if (isDmabufMode(mode)) run.addArg(expectedPresenting(options));
            run.expectExitCode(0);
            run_examples_step.dependOn(&run.step);
        }
    }
    for (two_window_modes) |mode| {
        if (isSkippedMode(options, mode)) continue;
        const run = addGpuRun(b, run_examples);
        run.setName(b.fmt("run_examples triangle {s}", .{mode}));
        run.addArtifactArg(examples_dep.artifact("triangle"));
        run.addArg(mode);
        run.expectExitCode(0);
        run_examples_step.dependOn(&run.step);
    }
    const c_triangle = examples_dep.artifact("c_triangle");
    for (c_triangle_modes) |mode| {
        if (isSkippedMode(options, mode)) continue;
        // GPU work that never finishes holds a Mesa driver's sop
        if (options.skip_gpu_stalls and std.mem.eql(u8, mode, "layer_render_deadline")) continue;
        if (options.skip_render_node and needsRenderNode(mode)) continue;
        const run = addGpuRun(b, run_examples);
        run.setName(b.fmt("run_examples c_triangle {s}", .{mode}));
        run.addArtifactArg(c_triangle);
        run.addArg(mode);
        if (std.mem.startsWith(u8, mode, "layer_")) {
            run.addDirectoryArg(layer_dir);
            run.step.dependOn(&install_layer.step);
        }
        if (isDmabufMode(mode)) run.addArg(expectedPresenting(options));
        run.expectExitCode(0);
        run_examples_step.dependOn(&run.step);
    }
    test_step.dependOn(run_examples_step);

    const image_shaders: []const []const u8 = &.{
        "fuzz/solid.vert",
        "fuzz/solid.frag",
        "image/rects.vert",
        "image/textured.vert",
        "image/textured.frag",
    };
    const image = b.addExecutable(.{
        .name = "image",
        .root_module = testModule(b, &shared, shared.variant, "image", image_shaders),
    });
    _ = addInstallAndRun(b, image, install_image_step, image_step);
    test_step.dependOn(image_step);
    addVariantRuns(b, &shared, "image", .{ .shaders = image_shaders }, test_step);

    // CI runs it in its containers, not here
    const libc = b.addExecutable(.{
        .name = "libc",
        .root_module = testModule(b, &shared, shared.variant, "libc", &.{
            "fuzz/solid.vert",
            "fuzz/solid.frag",
        }),
    });
    const install_libc = b.addInstallArtifact(libc, .{});
    b.getInstallStep().dependOn(&install_libc.step);
    install_libc_step.dependOn(&install_libc.step);
    // for the libc test's crash in a musl distribution's container
    const install_musl_layer = b.addInstallDirectory(.{
        .source_dir = testLayer(b, b.resolveTargetQuery(.{
            .cpu_arch = target.result.cpu.arch,
            .os_tag = .linux,
            .abi = .musl,
        }), vulkan, layer_control),
        .install_dir = .prefix,
        .install_subdir = "test-layer-musl",
    });
    b.getInstallStep().dependOn(&install_musl_layer.step);
    install_libc_step.dependOn(&install_musl_layer.step);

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
            b.fmt("-DVOW_TEST_RUNTIME_SAFETY={d}", .{@intFromBool(switch (variant.sop_optimize) {
                .debug, .safe => true,
                .fast, .small => false,
            })}),
        },
    });
    libvow.root_module.addCSourceFile(.{
        .file = b.path("libvow/linkage.cpp"),
        .flags = &.{
            "-std=c++17",
            "-fno-exceptions",
            "-fno-rtti",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wno-gcc-install-dir-libstdcxx",
        },
    });
    const libvow_archive = vow_dep.artifact(b.fmt("vow-{t}-{t}-unstripped", .{
        target.result.cpu.arch,
        variant.sop_optimize,
    }));
    libvow.root_module.linkLibrary(libvow_archive);
    const libvow_shaders = b.addWriteFiles();
    for ([_][]const u8{ "fuzz/solid.vert", "fuzz/solid.frag", "image/rects.vert" }) |shader| {
        _ = libvow_shaders.addCopyFile(
            shaderModule(b, &shared, shader).root_source_file.?,
            spirvName(b, shader),
        );
    }
    libvow.root_module.addEmbedPath(libvow_shaders.getDirectory());
    _ = addInstallAndRun(b, libvow, install_libvow_step, libvow_step);
    const symbols = b.addExecutable(.{
        .name = "symbols",
        .root_module = b.createModule(.{
            .root_source_file = b.path("symbols/symbols.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "linux", .module = linux }},
        }),
    });
    const check_symbols = b.addRunArtifact(symbols);
    check_symbols.addFileArg(libvow_archive.getEmittedBin());
    check_symbols.expectExitCode(0);
    libvow_step.dependOn(&check_symbols.step);
    test_step.dependOn(libvow_step);

    const race = b.addExecutable(.{
        .name = "race",
        .root_module = testModule(b, &shared, shared.variant, "race", &.{}),
    });
    const run_race = addInstallAndRun(b, race, install_race_step, race_step);
    run_race.addDirectoryArg(layer_dir);
    install_race_step.dependOn(&install_layer.step);
    test_step.dependOn(race_step);
    addVariantRuns(b, &shared, "race", .{ .layer_dir = layer_dir }, test_step);

    const stall = b.addExecutable(.{
        .name = "stall",
        .root_module = testModule(b, &shared, shared.variant, "stall", &.{}),
    });
    const run_stall = addInstallAndRun(b, stall, install_stall_step, stall_step);
    run_stall.addDirectoryArg(layer_dir);
    install_stall_step.dependOn(&install_layer.step);
    test_step.dependOn(stall_step);
    addVariantRuns(b, &shared, "stall", .{ .layer_dir = layer_dir }, test_step);

    const hang = b.addExecutable(.{
        .name = "hang",
        .root_module = testModule(b, &shared, shared.variant, "hang", &.{}),
    });
    const run_hang = addInstallAndRun(b, hang, install_hang_step, hang_step);
    run_hang.addDirectoryArg(layer_dir);
    install_hang_step.dependOn(&install_layer.step);
    test_step.dependOn(hang_step);
    addVariantRuns(b, &shared, "hang", .{ .layer_dir = layer_dir }, test_step);

    const create = b.addExecutable(.{
        .name = "create",
        .root_module = testModule(b, &shared, shared.variant, "create", &.{
            "fuzz/solid.vert",
            "fuzz/solid.frag",
        }),
    });
    const run_create = addInstallAndRun(b, create, install_create_step, create_step);
    run_create.addDirectoryArg(layer_dir);
    _ = run_create.addOutputDirectoryArg("lib");
    run_create.addArg("bad-frames");
    install_create_step.dependOn(&install_layer.step);
    // under the validation layer it skips a case, which the variants below run
    const run_create_validation = addGpuRun(b, create);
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
    const run_unkillable = addInstallAndRun(b, unkillable, install_unkillable_step, unkillable_step);
    run_unkillable.addDirectoryArg(layer_dir);
    _ = run_unkillable.addOutputDirectoryArg("mount");
    install_unkillable_step.dependOn(&install_layer.step);
    test_step.dependOn(unkillable_step);
    addVariantRuns(b, &shared, "unkillable", .{
        .layer_dir = layer_dir,
        .output_dir = "mount",
    }, test_step);
    // what it checks of a stuck sop's evidence depends on the variant
    for (std.enums.values(std.lang.Optimize)) |test_optimize| {
        for ([_]std.lang.Optimize{ .safe, .small }) |sop_optimize| {
            for ([_]bool{ false, true }) |strip_sop| {
                const test_variant: TestVariant = .{
                    .optimize = test_optimize,
                    .sop_optimize = sop_optimize,
                    .strip_sop = strip_sop,
                };
                const variant_create = b.addExecutable(.{
                    .name = b.fmt("create-{t}-sop-{t}{s}", .{
                        test_optimize,
                        sop_optimize,
                        if (strip_sop) "-stripped" else "",
                    }),
                    .root_module = testModule(b, &shared, test_variant, "create", &.{
                        "fuzz/solid.vert",
                        "fuzz/solid.frag",
                    }),
                });
                const run = addGpuRun(b, variant_create);
                run.addDirectoryArg(layer_dir);
                _ = run.addOutputDirectoryArg(b.fmt("lib-{s}", .{variant_create.name}));
                run.expectExitCode(0);
                test_step.dependOn(&run.step);
            }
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
    for ([_]std.lang.Optimize{ .safe, .small }) |sop_optimize| {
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
    _ = addInstallAndRun(b, orphan, install_orphan_step, orphan_step);
    test_step.dependOn(orphan_step);
    addVariantRuns(b, &shared, "orphan", .{}, test_step);

    const x11_refused = b.addExecutable(.{
        .name = "x11_refused",
        .root_module = testModule(b, &shared, shared.variant, "x11_refused", &.{}),
    });
    _ = addInstallAndRun(b, x11_refused, install_x11_refused_step, x11_refused_step);
    test_step.dependOn(x11_refused_step);

    const stackscan = b.addTest(.{
        .name = "stackscan",
        .root_module = b.createModule(.{
            .root_source_file = vow_dep.path("stackscan/stackscan.zig"),
            .target = target,
            .optimize = variant.optimize,
            .imports = &.{.{ .name = "linux", .module = linux }},
        }),
    });
    const stackscan_step = b.step("stackscan", "Run stackscan's unit tests");
    stackscan_step.dependOn(&b.addRunArtifact(stackscan).step);
    test_step.dependOn(stackscan_step);

    const driver_faults_test = b.addTest(.{
        .name = "driver_faults",
        .root_module = b.createModule(.{
            .root_source_file = b.path("driver_faults/driver_faults.zig"),
            .target = target,
            .optimize = variant.optimize,
            .imports = &.{.{ .name = "proto", .module = vow_template.import_table.get("proto").? }},
        }),
    });
    const driver_faults_step = b.step("driver-faults", "Run driver_faults's unit tests");
    driver_faults_step.dependOn(&b.addRunArtifact(driver_faults_test).step);
    test_step.dependOn(driver_faults_step);

    const impl = b.addTest(.{
        .name = "impl",
        .root_module = createTestRootModule(
            b,
            vow_template.import_table.get("impl").?,
            target,
            variant.optimize,
        ),
    });
    const impl_step = b.step("impl", "Run impl's unit tests");
    impl_step.dependOn(&b.addRunArtifact(impl).step);
    test_step.dependOn(impl_step);

    const layouts = b.addTest(.{
        .name = "layouts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("layouts/layouts.zig"),
            .target = target,
            .optimize = variant.optimize,
            .imports = &.{
                .{
                    .name = "vow_h",
                    .module = translateHeader(b, vow_dep.path("include/vow.h"), target),
                },
                .{ .name = "display_h", .module = translateHeader(
                    b,
                    b.dependency("display", .{}).path("include/display.h"),
                    target,
                ) },
            },
        }),
    });
    const layouts_step = b.step(
        "layouts",
        "Check that vow.h's image structs have display.h's layout",
    );
    layouts_step.dependOn(&b.addRunArtifact(layouts).step);
    test_step.dependOn(layouts_step);

    // fuzzes sop's checks of the configuration with --fuzz
    const proto = b.addTest(.{
        .name = "proto",
        .root_module = b.createModule(.{
            .root_source_file = vow_dep.path("proto/proto.zig"),
            .target = target,
            .optimize = variant.optimize,
            .imports = &.{
                .{ .name = "linux", .module = linux },
                .{ .name = "vulkan", .module = vulkan },
            },
        }),
        // the fuzzer's coverage instrumentation needs LLVM
        .use_llvm = true,
    });
    const proto_step = b.step("proto", "Run proto's unit tests");
    proto_step.dependOn(&b.addRunArtifact(proto).step);
    test_step.dependOn(proto_step);

    const test_runner = b.dependency("patch", .{
        .source = b.graph.path(.zig_lib, "compiler"),
        .patches = &[_]std.Build.LazyPath{
            b.path("fuzz/test-runner-fuzz-environ.patch"),
            // fuzz sets the count back after restarting sop from a timeout
            b.path("fuzz/test-runner-pub-log-err-count.patch"),
            b.path("fuzz/test-runner-replay.patch"),
        },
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
    fuzz.root_module.addImport("driver_faults", driver_faults);
    const run_fuzz = addGpuRun(b, fuzz);
    // Its own step, since passing on the arguments after -- in the run that
    // --fuzz drives crashes zig build.
    const replay_run = addGpuRun(b, fuzz);
    replay_run.addPassthruArgs();
    b.step(
        "fuzz-replay",
        "Run the fuzz test on only one input, with -- --replay=<file>, such as the failure " ++
            "the fuzzer saved in .zig-cache/f/crash",
    ).dependOn(&replay_run.step);
    fuzz_step.dependOn(&run_fuzz.step);
    test_step.dependOn(fuzz_step);
}

/// A copy of module, with target and optimize set.  The build system requires
/// a test's root module to have both.  vow's modules have neither, since they
/// take their importer's.
fn createTestRootModule(
    b: *std.Build,
    module: *const std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    const copy = b.allocator.create(std.Build.Module) catch @panic("OOM");
    copy.init(b, .{ .existing = module });
    copy.resolved_target = target;
    copy.optimize = optimize;
    return copy;
}

/// A run_examples mode that needs a GPU's render node.
fn needsRenderNode(mode: []const u8) bool {
    for ([_][]const u8{
        "sway_dmabuf",
        "wayland_fake_refused",
        "wayland_fake_explicit_sync",
    }) |render_node_mode| {
        if (std.mem.eql(u8, mode, render_node_mode)) return true;
    }
    return false;
}

/// What a run_examples dma-buf mode's GPU can give the display server.
fn expectedPresenting(options: TestOptions) []const u8 {
    return if (options.skip_render_node) "shm" else "dmabufs";
}

/// A run_examples mode whose windows present through dma-bufs, if the GPU and
/// the display server both take them.
fn isDmabufMode(mode: []const u8) bool {
    for ([_][]const u8{
        "x11_dmabuf",
        "sway_dmabuf",
        "kwin",
        "kwin_qpainter",
        "gnome",
        "gnome_x11",
    }) |dmabuf_mode| {
        if (std.mem.eql(u8, mode, dmabuf_mode)) return true;
    }
    return false;
}

const example_modes = [_][]const u8{
    "x11",
    "x11_dmabuf",
    "x11_kwin",
    "x11_restarts",
    "wayland",
    "sop_killed",
    "sop_killed_loading",
    "sop_crash",
    "sop_abort",
    "sop_signals",
    "wayland_fake",
    "wayland_fake_restart",
    "wayland_fake_refused",
    "wayland_fake_explicit_sync",
    "sway",
    "sway_dmabuf",
    "kwin",
    "kwin_qpainter",
    "gnome",
    "gnome_x11",
};

const c_triangle_modes = [_][]const u8{
    "x11",
    "x11_dmabuf",
    "x11_restarts",
    "wayland",
    "sop_killed",
    "sop_killed_loading",
    "sop_crash",
    "sop_abort",
    "sop_signals",
    "wayland_fake_restart",
    "wayland_fake_refused",
    "wayland_fake_explicit_sync",
    "layer_device_lost",
    "layer_timed_out",
    "layer_render_deadline",
};

const two_window_modes = [_][]const u8{ "x11_two_windows", "wayland_two_windows" };

fn isSkippedMode(options: TestOptions, mode: []const u8) bool {
    for (options.skip_modes) |skipped| if (std.mem.eql(u8, mode, skipped)) return true;
    return false;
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
    skip_memory_exports: bool,
    skip_modes: []const []const u8,
};

/// How a test and its sop are built.
const TestVariant = struct {
    optimize: std.lang.Optimize,
    /// safe or small, the modes vow builds sop in
    sop_optimize: std.lang.Optimize,
    strip_sop: bool,
};

const VariantRuns = struct {
    shaders: []const []const u8 = &.{},
    /// The first argument of each run.
    layer_dir: ?std.Build.LazyPath = null,
    /// A chain of runs for each, with its arguments after layer_dir.
    arg_lists: []const []const []const u8 = &.{&.{}},
    /// Each run's last argument, an output directory of this name.
    output_dir: ?[]const u8 = null,
};

/// Builds and runs a test in every build mode, each with sop built safe and
/// built small and stripped, since what it finds of a failure depends on
/// both. The runs of a chain go one at a time, as more devices at once slow
/// a driver's calls past the tests' timeouts.
fn addVariantRuns(
    b: *std.Build,
    shared: *const TestShared,
    name: []const u8,
    runs: VariantRuns,
    step: *std.Build.Step,
) void {
    const previous = b.allocator.alloc(?*std.Build.Step, runs.arg_lists.len) catch @panic("OOM");
    @memset(previous, null);
    for (std.enums.values(std.lang.Optimize)) |test_optimize| {
        for ([_]TestVariant{
            .{ .optimize = test_optimize, .sop_optimize = .safe, .strip_sop = false },
            .{ .optimize = test_optimize, .sop_optimize = .small, .strip_sop = true },
        }) |variant| {
            const exe = b.addExecutable(.{
                .name = b.fmt("{s}-{t}-sop-{t}{s}", .{
                    name,
                    test_optimize,
                    variant.sop_optimize,
                    if (variant.strip_sop) "-stripped" else "",
                }),
                .root_module = testModule(b, shared, variant, name, runs.shaders),
            });
            for (runs.arg_lists, previous) |args, *chain_previous| {
                const run = addGpuRun(b, exe);
                if (args.len != 0) run.setName(b.fmt("{s} {s}", .{
                    exe.name,
                    std.mem.join(b.allocator, " ", args) catch @panic("OOM"),
                }));
                if (runs.layer_dir) |dir| run.addDirectoryArg(dir);
                run.addArgs(args);
                // a run with side effects names its outputs by its arguments alone
                if (runs.output_dir) |dir| {
                    _ = run.addOutputDirectoryArg(b.fmt("{s}-{s}", .{ dir, exe.name }));
                }
                run.expectExitCode(0);
                if (chain_previous.*) |previous_step| run.step.dependOn(previous_step);
                chain_previous.* = &run.step;
                step.dependOn(&run.step);
            }
        }
    }
}

/// A run of a test that uses the GPU or a display server. A driver or
/// server can fail it on any run, so it runs every time, not from the cache.
fn addGpuRun(b: *std.Build, exe: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.has_side_effects = true;
    return run;
}

fn translateHeader(
    b: *std.Build,
    header: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = .Debug,
    }).getOutput() });
}

fn addInstallAndRun(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    run_step: *std.Build.Step,
) *std.Build.Step.Run {
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    install_step.dependOn(&install.step);
    const run = addGpuRun(b, exe);
    // with a check, zig shows the run's output only when it fails
    run.expectExitCode(0);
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
    vow_log: *std.Build.Module,
    sop_log: *std.Build.Module,
    devices: *std.Build.Module,
    sop_stack: *std.Build.Module,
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
        variant.sop_optimize,
        if (variant.strip_sop) "stripped" else "unstripped",
    }));
}
/// The directory of the test layer, built for target, and its manifest.
fn testLayer(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    vulkan: *std.Build.Module,
    layer_control: *std.Build.Module,
) std.Build.LazyPath {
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
    return layer_files.getDirectory();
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
            .{ .name = "vow_log", .module = shared.vow_log },
            .{ .name = "sop_log", .module = shared.sop_log },
            .{ .name = "devices", .module = shared.devices },
            .{ .name = "sop_stack", .module = shared.sop_stack },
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
const libwayland = @import("libwayland/libwayland.zig");
