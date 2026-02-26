//! vow's module and library for each variant of sop.  The sop_arch option
//! also names one variant vow_template, vow and sop.  The tests and examples
//! are packages of their own.

pub fn build(b: *std.Build) void {
    const picked: ?Variant = if (b.option(
        Variant.Arch,
        "sop_arch",
        "The architecture of the embedded sop executable",
    )) |arch| .{
        .arch = arch,
        .optimize = b.option(
            Variant.Optimize,
            "sop_optimize",
            "sop's build mode (default: safe)",
        ) orelse .safe,
        .strip = b.option(
            bool,
            "sop_strip",
            "Strip sop's debug information (default: false)",
        ) orelse false,
    } else null;
    const vow_config = b.addModule("vow_config", .{
        .root_source_file = b.path("vow_config/vow_config.zig"),
    });
    const vulkan_generator = b.addRunArtifact(
        b.dependency("vulkan", .{}).artifact("vulkan-zig-generator"),
    );
    vulkan_generator.addFileArg(b.dependency("vulkan_headers", .{}).path("registry/vk.xml"));
    const vulkan = b.createModule(.{
        .root_source_file = vulkan_generator.addOutputFileArg("vk.zig"),
    });
    const linux = b.dependency("linux", .{}).module("linux");
    const x11 = b.dependency("x11", .{}).module("x11");
    const wl = b.dependency("wayland", .{}).module("wl");
    const placeholders_module = b.createModule(.{
        .root_source_file = b.path("placeholders/placeholders.zig"),
    });
    const proto = b.createModule(.{
        .root_source_file = b.path("proto/proto.zig"),
        .imports = &.{.{ .name = "vulkan", .module = vulkan }},
    });
    const stackscan = b.createModule(.{
        .root_source_file = b.path("stackscan/stackscan.zig"),
        .imports = &.{.{ .name = "linux", .module = linux }},
    });
    const sop_std = b.dependency("patch", .{
        .std_patches = &[_]std.Build.LazyPath{
            b.path("sop/std-open-proc-self-exe.patch"),
            b.path("sop/std-errno-numbers.patch"),
            b.path("sop/std-collapse-repeated-frames.patch"),
            b.path("sop/std-inline-callers.patch"),
        },
    }).module("std");
    const sop_layout = b.addExecutable(.{
        .name = "sop_layout",
        .root_module = b.createModule(.{
            .root_source_file = b.path("sop_layout/sop_layout.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "linux", .module = linux },
                .{ .name = "placeholders", .module = placeholders_module },
            },
        }),
    });
    // sop is its own binary, so the app's target, build mode and strip
    // setting can't reach it.  Only the variants an app uses build.
    for (std.enums.values(Variant.Arch)) |variant_arch| {
        const arch: std.Target.Cpu.Arch = switch (variant_arch) {
            .x86_64 => .x86_64,
            .aarch64 => .aarch64,
        };
        // their sonames become sop's DT_NEEDED entries
        const stubs = [_]std.Build.LazyPath{
            stubLibrary(b, arch, placeholders.libdl, "sop/libdl_stub.zig"),
            stubLibrary(b, arch, placeholders.libpthread, "sop/libpthread_stub.zig"),
        };
        // A dynamic linker this long has room for any system's.
        const sop_target = b.resolveTargetQuery(.{
            .cpu_arch = arch,
            .os_tag = .linux,
            .abi = .none,
            .dynamic_linker = .init(placeholders.interp),
        });
        const libvow_target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux });
        // libvow implements vow.h's declarations as this translates them
        const vow_h = b.createModule(.{ .root_source_file = b.addTranslateC(.{
            .root_source_file = b.path("include/vow.h"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = .musl }),
            .optimize = .Debug,
        }).getOutput() });
        for (std.enums.values(Variant.Optimize)) |variant_optimize| {
            const optimize: std.lang.Optimize = switch (variant_optimize) {
                .safe => .safe,
                .small => .small,
            };
            for ([_]bool{ false, true }) |strip| {
                const sop = b.addExecutable(.{
                    .name = "sop",
                    .linkage = .dynamic,
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("sop/sop.zig"),
                        .target = sop_target,
                        .optimize = optimize,
                        .strip = strip,
                        // Zig's start code sets up TLS only for multiple
                        // threads, and here the system's dynamic linker has
                        // set it up for libc.
                        .single_threaded = true,
                        .imports = &.{
                            .{ .name = "std", .module = sop_std },
                            .{ .name = "linux", .module = linux },
                            .{ .name = "vulkan", .module = vulkan },
                            .{ .name = "proto", .module = proto },
                            .{ .name = "x11", .module = x11 },
                            .{ .name = "wl", .module = wl },
                            .{ .name = "stackscan", .module = stackscan },
                        },
                    }),
                });
                for (stubs) |stub| sop.root_module.addObjectFile(stub);
                // its pthread_create, which the driver's threads start through
                sop.rdynamic = true;
                // unless the app strips it, most of sop is the debug info its
                // stack traces read, and the app embeds it
                sop.compress_debug_sections = .zlib;
                const layout = b.addRunArtifact(sop_layout);
                layout.addFileArg(sop.getEmittedBin());
                const impl = b.createModule(.{
                    .root_source_file = b.path("impl/impl.zig"),
                    .imports = &.{
                        .{ .name = "placeholders", .module = placeholders_module },
                        .{ .name = "linux", .module = linux },
                        .{ .name = "proto", .module = proto },
                        .{ .name = "stackscan", .module = stackscan },
                    },
                });
                impl.addAnonymousImport("sop", .{
                    .root_source_file = sop.getEmittedBin(),
                });
                impl.addAnonymousImport("sop_layout", .{
                    .root_source_file = layout.addOutputFileArg("sop_layout.zig"),
                });
                const vow_template = b.createModule(.{
                    .root_source_file = b.path("vow_template/vow_template.zig"),
                    .imports = &.{
                        .{ .name = "vow_config", .module = vow_config },
                        .{ .name = "proto", .module = proto },
                        .{ .name = "impl", .module = impl },
                    },
                });
                const suffix = b.fmt("-{t}-{t}-{s}", .{
                    arch,
                    optimize,
                    if (strip) "stripped" else "unstripped",
                });
                b.modules.put(
                    b.graph.arena,
                    b.fmt("vow_template{s}", .{suffix}),
                    vow_template,
                ) catch @panic("OOM");
                const libvow = b.addLibrary(.{
                    .name = b.fmt("vow{s}", .{suffix}),
                    .linkage = .static,
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("libvow/libvow.zig"),
                        .target = libvow_target,
                        .optimize = optimize,
                        .strip = strip,
                        // C programs are usually position independent
                        .pic = true,
                        // its probes call __zig_probe_stack, which only Zig's
                        // compiler_rt has
                        .stack_check = false,
                        .imports = &.{
                            .{ .name = "linux", .module = linux },
                            .{ .name = "vow_h", .module = vow_h },
                            .{ .name = "proto", .module = proto },
                            .{ .name = "impl", .module = impl },
                        },
                    }),
                });
                libvow.installHeader(b.path("include/vow.h"), "vow.h");
                b.installArtifact(libvow);
                // for the tests, which check what sop's binary holds
                b.addNamedLazyPath(b.fmt("sop{s}", .{suffix}), sop.getEmittedBin());
                const variant: Variant = .{
                    .arch = variant_arch,
                    .optimize = variant_optimize,
                    .strip = strip,
                };
                if (std.meta.eql(picked, variant)) {
                    b.modules.put(b.graph.arena, "vow_template", vow_template) catch
                        @panic("OOM");
                    // Zig finds an artifact by its own name, so the alias is a
                    // second library
                    const alias = b.addLibrary(.{
                        .name = "vow",
                        .linkage = .static,
                        .root_module = libvow.root_module,
                    });
                    alias.installHeader(b.path("include/vow.h"), "vow.h");
                    b.installArtifact(alias);
                    b.addNamedLazyPath("sop", sop.getEmittedBin());
                }
            }
        }
    }
}

/// A shared library with soname, which sop links against for its DT_NEEDED.
/// It's never run, and Debug would bring in runtimes that need symbols from
/// a real libc, such as __tls_get_addr.
fn stubLibrary(
    b: *std.Build,
    arch: std.Target.Cpu.Arch,
    soname: []const u8,
    root: []const u8,
) std.Build.LazyPath {
    const stub = b.addSystemCommand(&.{ b.graph.zig_exe, "build-lib", "-dynamic" });
    stub.addArgs(&.{ "-target", b.fmt("{t}-linux-none", .{arch}) });
    stub.addArg(b.fmt("-fsoname={s}", .{soname}));
    stub.addArg("-OReleaseSmall");
    const so = stub.addPrefixedOutputFileArg("-femit-bin=", "stub.so");
    stub.addFileArg(b.path(root));
    return so;
}

const Variant = struct {
    arch: Arch,
    optimize: Optimize,
    strip: bool,

    const Arch = enum { x86_64, aarch64 };
    /// sop's work is the GPU's, so it's built only ReleaseSafe or
    /// ReleaseSmall, never for speed, and ReleaseSafe's checks leave Debug
    /// nothing.
    const Optimize = enum { safe, small };
};

const std = @import("std");
const placeholders = @import("placeholders/placeholders.zig");
