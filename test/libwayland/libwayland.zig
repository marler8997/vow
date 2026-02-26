//! Builds libwayland-server 1.22 from source, for KWin 5: KWin 5 defines its
//! own wl_shm_interface, which libwayland-server 1.23 and newer finds too old
//! to make the wl_shm global with. It links the host's libffi, and its
//! wayland-scanner links the host's expat.

/// A directory with libwayland-server.so.0, for LD_LIBRARY_PATH, or null
/// while zig build fetches the source.
pub fn serverDir(b: *std.Build) ?std.Build.LazyPath {
    const source = b.lazyDependency("libwayland_1_22", .{}) orelse return null;
    const target = b.graph.host;
    const generated = b.addWriteFiles();
    _ = generated.add("config.h", config_h);
    _ = generated.add("wayland-version.h", version_h);
    // wayland-os.c includes "../config.h"
    _ = generated.add("src/.keep", "");
    const c_flags: []const []const u8 = &.{
        "-std=c99",
        "-D_POSIX_C_SOURCE=200809L",
        "-fvisibility=hidden",
    };

    const scanner = b.addExecutable(.{
        .name = "wayland-scanner",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    scanner.root_module.addCSourceFiles(.{
        .root = source.path("src"),
        .files = &.{ "scanner.c", "wayland-util.c" },
        .flags = c_flags,
    });
    // all that scanner.c uses of config.h
    scanner.root_module.addCMacro("HAVE_STRNDUP", "1");
    scanner.root_module.addIncludePath(generated.getDirectory());
    scanner.root_module.addIncludePath(source.path("src"));
    scanner.root_module.linkSystemLibrary("expat", .{});

    const protocol = source.path("protocol/wayland.xml");
    const headers = b.addWriteFiles();
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "wayland-server-protocol.h", &.{"server-header"} },
        .{ "wayland-server-protocol-core.h", &.{ "server-header", "-c" } },
    }) |entry| {
        const name, const args = entry;
        const run = b.addRunArtifact(scanner);
        run.addArg("-s");
        run.addArgs(args);
        run.addFileArg(protocol);
        _ = headers.addCopyFile(run.addOutputFileArg(name), name);
    }
    const protocol_code = b.addRunArtifact(scanner);
    protocol_code.addArgs(&.{ "-s", "public-code" });
    protocol_code.addFileArg(protocol);
    const protocol_c = protocol_code.addOutputFileArg("wayland-protocol.c");

    const server = b.addLibrary(.{
        .name = "wayland-server",
        .linkage = .dynamic,
        .version = .{ .major = 0, .minor = 22, .patch = 0 },
        .root_module = b.createModule(.{
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    server.root_module.addCSourceFiles(.{
        .root = source.path("src"),
        .files = &.{
            "connection.c",
            "wayland-os.c",
            "wayland-util.c",
            "wayland-server.c",
            "wayland-shm.c",
            "event-loop.c",
        },
        .flags = c_flags,
    });
    server.root_module.addCSourceFile(.{ .file = protocol_c, .flags = c_flags });
    server.root_module.addIncludePath(generated.getDirectory().path(b, "src"));
    server.root_module.addIncludePath(generated.getDirectory());
    server.root_module.addIncludePath(headers.getDirectory());
    server.root_module.addIncludePath(source.path("src"));
    server.root_module.linkSystemLibrary("ffi", .{});
    server.root_module.linkSystemLibrary("m", .{});

    const dir = b.addWriteFiles();
    _ = dir.addCopyFile(server.getEmittedBin(), "libwayland-server.so.0");
    return dir.getDirectory();
}

/// What wayland's meson.build finds on Linux with glibc.
const config_h =
    \\#define PACKAGE "wayland"
    \\#define PACKAGE_VERSION "1.22.0"
    \\#define HAVE_SYS_PRCTL_H 1
    \\#define HAVE_ACCEPT4 1
    \\#define HAVE_MKOSTEMP 1
    \\#define HAVE_POSIX_FALLOCATE 1
    \\#define HAVE_PRCTL 1
    \\#define HAVE_MEMFD_CREATE 1
    \\#define HAVE_MREMAP 1
    \\#define HAVE_STRNDUP 1
    \\#define HAVE_XUCRED_CR_PID 0
    \\#define HAVE_BROKEN_MSG_CMSG_CLOEXEC 0
    \\
;

const version_h =
    \\#define WAYLAND_VERSION_MAJOR 1
    \\#define WAYLAND_VERSION_MINOR 22
    \\#define WAYLAND_VERSION_MICRO 0
    \\#define WAYLAND_VERSION "1.22.0"
    \\
;

const std = @import("std");
