pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // off by default, so only a build of the tests fetches their
    // dependencies, such as the shader compiler
    const test_enabled = b.option(bool, "test", "Enable tests (build option for lazy deps)") orelse false;
    addTests(b, target, optimize, test_enabled);
}

fn addTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_enabled: bool,
) void {
    const install_cycle_step = b.step("install-cycle", "Install the cycle test");
    const cycle_step = b.step("cycle", "Install and run the cycle test");
    const install_image_step = b.step("install-image", "Install the image test");
    const image_step = b.step("image", "Install and run the image test");
    const fuzz_step = b.step("fuzz", "Run the fuzz test once, or with --fuzz, fuzz it");
    const install_stall_step = b.step("install-stall", "Install the stall test");
    const stall_step = b.step("stall", "Install and run the stall test");
    const test_step = b.step("test", "Run the tests that need a GPU but no display server");
    // every lazy dependency is asked for before returning on any missing, so
    // one fetch gets them all
    const dep: union(enum) {
        tests_disabled,
        test_enabled: struct { shader_compiler: *std.Build.Dependency },
    } = if (test_enabled) blk: {
        const shader_compiler = b.lazyDependency("shader_compiler", .{
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        });
        break :blk .{ .test_enabled = .{
            .shader_compiler = shader_compiler orelse return,
        } };
    } else .tests_disabled;
    const enabled = switch (dep) {
        .tests_disabled => {
            for ([_]*std.Build.Step{
                install_cycle_step,
                cycle_step,
                install_image_step,
                image_step,
                fuzz_step,
                install_stall_step,
                stall_step,
                test_step,
            }) |step| {
                step.dependOn(&b.addFail(b.fmt(
                    "the {s} step requires the -Dtest build option",
                    .{step.name},
                )).step);
            }
            return;
        },
        .test_enabled => |enabled| enabled,
    };
    const shader_compiler = enabled.shader_compiler.artifact("mr_glsl");
    const linux = b.dependency("linux", .{}).module("linux");
    // from its source: the display package depends on vow
    const display = b.createModule(.{
        .root_source_file = b.path("display/src/display.zig"),
        .imports = &.{
            .{ .name = "x11", .module = b.dependency("x11", .{}).module("x11") },
            .{ .name = "wl", .module = b.dependency("wayland", .{}).module("wl") },
            .{ .name = "linux", .module = linux },
        },
    });
    var shaders: std.StringArrayHashMapUnmanaged(*std.Build.Module) = .empty;
    const shared: TestShared = .{
        .shader_compiler = shader_compiler,
        .shaders = &shaders,
        .display = display,
        .linux = linux,
        .target = target,
        .optimize = optimize,
    };

    const cycle = b.addExecutable(.{
        .name = "cycle",
        .root_module = testModule(b, &shared, "cycle", &.{
            "cycle/cycle.vert",
            "cycle/cycle.frag",
        }),
    });
    addInstallAndRun(b, cycle, install_cycle_step, cycle_step, .{ .cache = false });

    const image = b.addExecutable(.{
        .name = "image",
        .root_module = testModule(b, &shared, "image", &.{
            "fuzz/solid.vert",
            "fuzz/solid.frag",
            "image/rects.vert",
        }),
    });
    addInstallAndRun(b, image, install_image_step, image_step, .{ .cache = true });
    test_step.dependOn(image_step);

    const stall = b.addExecutable(.{
        .name = "stall",
        .root_module = testModule(b, &shared, "stall", &.{}),
    });
    addInstallAndRun(b, stall, install_stall_step, stall_step, .{ .cache = true });
    test_step.dependOn(stall_step);

    const test_runner = b.dependency("patch", .{
        .source = b.graph.path(.zig_lib, "compiler"),
        .patches = &[_]std.Build.LazyPath{b.path("test/fuzz/test-runner-fuzz-environ.patch")},
    }).namedLazyPath("patched");
    const fuzz = b.addTest(.{
        .name = "fuzz",
        .root_module = testModule(b, &shared, "fuzz", &.{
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
    // what it does depends on the display servers it's given
    run_fuzz.has_side_effects = true;
    fuzz_step.dependOn(&run_fuzz.step);
}

/// cache: the run's result is cached, for a test that prints nothing when
/// it passes, since Zig shows a checked run's output even then.
fn addInstallAndRun(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    run_step: *std.Build.Step,
    opt: struct { cache: bool },
) void {
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    install_step.dependOn(&install.step);
    const run = b.addRunArtifact(exe);
    // a run with no check and no output file reruns every time
    if (opt.cache) run.expectExitCode(0);
    run.step.dependOn(&install.step);
    run_step.dependOn(&run.step);
}

const TestShared = struct {
    shader_compiler: *std.Build.Step.Compile,
    /// Each shader's module, by its path in test, so each compiles once.
    shaders: *std.StringArrayHashMapUnmanaged(*std.Build.Module),
    display: *std.Build.Module,
    linux: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
};

/// shaders: paths in test, each imported by its basename and .spv.
fn testModule(
    b: *std.Build,
    shared: *const TestShared,
    name: []const u8,
    shaders: []const []const u8,
) *std.Build.Module {
    const shader_imports = b.allocator.alloc(std.Build.Module.Import, shaders.len) catch
        @panic("OOM");
    for (shaders, shader_imports) |shader, *import| {
        const spirv = b.fmt("{s}.spv", .{std.fs.path.basename(shader)});
        const entry = shared.shaders.getOrPut(b.allocator, shader) catch @panic("OOM");
        if (!entry.found_existing) entry.value_ptr.* = compileShader(
            b,
            shared.shader_compiler,
            b.path(b.fmt("test/{s}", .{shader})),
            spirv,
        );
        import.* = .{ .name = spirv, .module = entry.value_ptr.* };
    }
    const vow_config = b.createModule(.{
        .root_source_file = b.path(b.fmt("test/{s}/vow_config.zig", .{name})),
        .imports = shader_imports,
    });
    return b.createModule(.{
        .root_source_file = b.path(b.fmt("test/{s}/{s}.zig", .{ name, name })),
        .target = shared.target,
        .optimize = shared.optimize,
        .imports = &.{
            .{ .name = "display", .module = shared.display },
            .{
                .name = "vow",
                .module = configureFrom(
                    b,
                    b,
                    vow_config,
                    shared.target,
                    shared.optimize,
                    .{ .test_hooks = true },
                ),
            },
            .{ .name = "linux", .module = shared.linux },
        },
    });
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

/// vow's module for an app, built with its vow_config module, which vow
/// re-exports as vow.config. sop is built with the same vow_config
/// and embedded in the module.
pub fn configure(
    b: *std.Build,
    vow_dep: *std.Build.Dependency,
    vow_config: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    return configureFrom(
        b,
        vow_dep.builder,
        vow_config,
        target,
        optimize,
        .{ .test_hooks = false },
    );
}

/// What every configuration of vow shares, since none of it depends on
/// vow_config, made by the first configureFrom so a build has one of each:
/// two modules of one root file in a compilation fail it.
var singletons: ?Singletons = null;

const Singletons = struct {
    vow_builder: *std.Build,
    vow_types: *std.Build.Module,
    vulkan: *std.Build.Module,
    placeholders: *std.Build.Module,
    sop_layout: *std.Build.Step.Compile,
    test_hooks_enabled: *std.Build.Module,
    test_hooks_disabled: *std.Build.Module,
    libc_stubs: std.EnumMap(std.Target.Cpu.Arch, std.Build.LazyPath) = .{},

    fn get(vow_builder: *std.Build) *Singletons {
        if (singletons) |*made| {
            if (made.vow_builder != vow_builder) std.debug.panic(
                "configure got a vow dependency other than the one it got first",
                .{},
            );
            return made;
        }
        const vulkan_zig = vow_builder.dependency("vulkan", .{});
        const vulkan_headers = vow_builder.dependency("vulkan_headers", .{});
        const vulkan_generator = vow_builder.addRunArtifact(
            vulkan_zig.artifact("vulkan-zig-generator"),
        );
        vulkan_generator.addFileArg(vulkan_headers.path("registry/vk.xml"));
        const placeholders_module = vow_builder.createModule(.{
            .root_source_file = vow_builder.path("placeholders/placeholders.zig"),
        });
        const linux = vow_builder.dependency("linux", .{}).module("linux");
        const vulkan = vow_builder.createModule(.{
            .root_source_file = vulkan_generator.addOutputFileArg("vk.zig"),
        });
        singletons = .{
            .vow_builder = vow_builder,
            .vow_types = vow_builder.createModule(.{
                .root_source_file = vow_builder.path("types/types.zig"),
            }),
            .vulkan = vulkan,
            .placeholders = placeholders_module,
            .sop_layout = vow_builder.addExecutable(.{
                .name = "sop_layout",
                .root_module = vow_builder.createModule(.{
                    .root_source_file = vow_builder.path("sop_layout/sop_layout.zig"),
                    .target = vow_builder.graph.host,
                    .imports = &.{
                        .{ .name = "linux", .module = linux },
                        .{ .name = "placeholders", .module = placeholders_module },
                    },
                }),
            }),
            .test_hooks_enabled = vow_builder.createModule(.{
                .root_source_file = vow_builder.path("test/hooks/enabled.zig"),
                .imports = &.{
                    .{ .name = "linux", .module = linux },
                    .{ .name = "vulkan", .module = vulkan },
                },
            }),
            .test_hooks_disabled = vow_builder.createModule(.{
                .root_source_file = vow_builder.path("test/hooks/disabled.zig"),
            }),
        };
        return &singletons.?;
    }

    fn libcStub(made: *Singletons, arch: std.Target.Cpu.Arch) std.Build.LazyPath {
        if (made.libc_stubs.get(arch)) |stub| return stub;
        const vow_builder = made.vow_builder;
        const libc_stub = vow_builder.addSystemCommand(&.{
            vow_builder.graph.zig_exe,
            "build-lib",
            "-dynamic",
        });
        libc_stub.addArgs(&.{ "-target", vow_builder.fmt("{t}-linux-none", .{arch}) });
        libc_stub.addArg("-fsoname=" ++ placeholders.libc);
        // It's never run, and Debug would bring in runtimes that need symbols
        // from a real libc, such as __tls_get_addr.
        libc_stub.addArg("-OReleaseSmall");
        const stub = libc_stub.addPrefixedOutputFileArg("-femit-bin=", "libc_stub.so");
        libc_stub.addFileArg(vow_builder.path("sop/libc_stub.zig"));
        made.libc_stubs.put(arch, stub);
        return stub;
    }
};

/// configure, from vow's own builder, which is b itself in vow's build.
fn configureFrom(
    b: *std.Build,
    vow_builder: *std.Build,
    vow_config: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    opt: struct {
        /// vow and sop get test/hooks/enabled.zig, which only vow's tests
        /// ask for, instead of test/hooks/disabled.zig.
        test_hooks: bool,
    },
) *std.Build.Module {
    const made = Singletons.get(vow_builder);
    const vow_types = made.vow_types;
    const vulkan = made.vulkan;
    const linux = vow_builder.dependency("linux", .{}).module("linux");
    const x11 = vow_builder.dependency("x11", .{}).module("x11");
    const wl = vow_builder.dependency("wayland", .{}).module("wl");
    vow_config.addImport("vow_types", vow_types);
    const vowproto = b.createModule(.{
        .root_source_file = vow_builder.path("vowproto/vowproto.zig"),
        .imports = &.{
            .{ .name = "vulkan", .module = vulkan },
            .{ .name = "vow_config", .module = vow_config },
            .{ .name = "vow_types", .module = vow_types },
        },
    });
    const test_hooks = if (opt.test_hooks) made.test_hooks_enabled else made.test_hooks_disabled;

    // A dynamic linker this long has room for any system's.
    const sop_target = b.resolveTargetQuery(.{
        .cpu_arch = target.result.cpu.arch,
        .os_tag = .linux,
        .abi = .none,
        .dynamic_linker = .init(placeholders.interp),
    });
    const sop_std = vow_builder.dependency("patch", .{
        .std_patches = &[_]std.Build.LazyPath{
            vow_builder.path("sop/std-open-proc-self-exe.patch"),
        },
    }).module("std");
    const sop = b.addExecutable(.{
        .name = "sop",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = vow_builder.path("sop/sop.zig"),
            .target = sop_target,
            .optimize = optimize,
            // Zig's start code sets up TLS only for multiple threads, and
            // here the system's dynamic linker has set it up for libc.
            .single_threaded = true,
            .imports = &.{
                .{ .name = "std", .module = sop_std },
                .{ .name = "vow_config", .module = vow_config },
                .{ .name = "linux", .module = linux },
                .{ .name = "vulkan", .module = vulkan },
                .{ .name = "vowproto", .module = vowproto },
                .{ .name = "x11", .module = x11 },
                .{ .name = "wl", .module = wl },
                .{ .name = "test_hooks", .module = test_hooks },
            },
        }),
    });
    // its soname, placeholders.libc, becomes sop's DT_NEEDED
    sop.root_module.addObjectFile(made.libcStub(target.result.cpu.arch));
    // unless stripped, as in ReleaseSmall, most of sop is the debug info
    // its stack traces read, and the app embeds it
    sop.compress_debug_sections = .zlib;
    const vow = b.createModule(.{
        .root_source_file = vow_builder.path("vow/vow.zig"),
        .imports = &.{
            .{ .name = "placeholders", .module = made.placeholders },
            .{ .name = "vow_config", .module = vow_config },
            .{ .name = "linux", .module = linux },
            .{ .name = "vowproto", .module = vowproto },
            .{ .name = "test_hooks", .module = test_hooks },
        },
    });
    vow.addAnonymousImport("sop", .{ .root_source_file = sop.getEmittedBin() });
    const sop_layout = b.addRunArtifact(made.sop_layout);
    sop_layout.addFileArg(sop.getEmittedBin());
    vow.addAnonymousImport("sop_layout", .{
        .root_source_file = sop_layout.addOutputFileArg("sop_layout.zig"),
    });
    return vow;
}

const std = @import("std");
const placeholders = @import("placeholders/placeholders.zig");
