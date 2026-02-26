//! A directory in /tmp that a child process, the remover, removes along with
//! everything in it. The remover waits for the test to close a pipe, which
//! the test's exit does too, so a panic or a SIGKILL leaves nothing behind.

pub const TempDir = struct {
    path: [path_size:0]u8,
    /// Closing it has the remover remove the directory.
    pipe: std.os.linux.fd_t,
    remover: std.os.linux.pid_t,

    pub fn create() TempDir {
        var path: [path_size:0]u8 = template.*;
        var random: [8]u8 = undefined;
        switch (linux.getrandom(&random)) {
            .SUCCESS => {},
            else => |e| exit("getrandom failed, errno {d}", .{@backingInt(e)}),
        }
        const letters = "abcdefghijklmnopqrstuvwxyz0123456789";
        for (path[path.len - random.len ..], random) |*char, byte| {
            char.* = letters[byte % letters.len];
        }
        const pipe = switch (linux.pipe2(.{})) {
            .fds => |fds| fds,
            .errno => |e| exit("pipe2 failed, errno {d}", .{@backingInt(e)}),
        };
        switch (std.os.linux.errno(std.os.linux.mkdir(&path, 0o700))) {
            .SUCCESS => {},
            else => |e| exit("mkdir of {s} failed, errno {d}", .{
                @as([]const u8, &path),
                @backingInt(e),
            }),
        }
        const remover = switch (linux.fork()) {
            .child => runRemover(pipe[0], &path),
            .parent => |pid| pid,
            .parent_errno => |e| {
                switch (std.os.linux.errno(std.os.linux.rmdir(&path))) {
                    .SUCCESS => {},
                    else => |rmdir_e| exit("rmdir of {s} failed, errno {d}", .{
                        @as([]const u8, &path),
                        @backingInt(rmdir_e),
                    }),
                }
                exit("fork of {s}'s remover failed, errno {d}", .{
                    @as([]const u8, &path),
                    @backingInt(e),
                });
            },
        };
        linux.close(.pipe, pipe[0]);
        return .{ .path = path, .pipe = pipe[1], .remover = remover };
    }

    pub fn slice(dir: *const TempDir) [:0]const u8 {
        return &dir.path;
    }

    /// Waits for the remover to remove the directory.
    pub fn remove(dir: *TempDir) void {
        linux.close(.pipe, dir.pipe);
        deadline.waitFor("the temporary directory's removal");
        const status = switch (linux.waitpid(.block, dir.remover)) {
            .status => |status| status,
            .errno => |e| exit("waitpid on {s}'s remover failed, errno {d}", .{
                dir.slice(),
                @backingInt(e),
            }),
        };
        if (!std.os.linux.W.IFEXITED(status) or std.os.linux.W.EXITSTATUS(status) != 0) {
            exit("{s}'s remover failed, status 0x{x}", .{ dir.slice(), status });
        }
    }
};

pub const path_size = template.len;
const template = "/tmp/vow-test-XXXXXXXX";

/// In the forked child, of a test that may have other threads: only syscalls.
fn runRemover(pipe: std.os.linux.fd_t, path: [:0]const u8) noreturn {
    // it outlives a test that a Ctrl+C or a closed terminal ends
    for ([_]std.os.linux.SIG{ .INT, .TERM, .HUP, .PIPE }) |sig| {
        const action: std.os.linux.Sigaction = .{
            .handler = .{ .handler = std.os.linux.SIG.IGN },
            .mask = std.os.linux.sigemptyset(),
            .flags = 0,
        };
        switch (std.os.linux.errno(std.os.linux.sigaction(sig, &action, null))) {
            .SUCCESS => {},
            else => |e| removerExit(path, "sigaction failed, errno {d}", .{@backingInt(e)}),
        }
    }
    // stdin and stdout are the build runner's, and the test's other fds would
    // keep its pipes and sockets open, among them the write end of this pipe
    for ([_][2]std.os.linux.fd_t{
        .{ 0, 1 },
        .{ 3, pipe - 1 },
        .{ pipe + 1, std.math.maxInt(std.os.linux.fd_t) },
    }) |range| {
        if (range[0] > range[1]) continue;
        switch (linux.closeRange(range[0], range[1])) {
            .SUCCESS => {},
            else => |e| removerExit(path, "close_range failed, errno {d}", .{@backingInt(e)}),
        }
    }
    var byte: [1]u8 = undefined;
    switch (linux.read(pipe, &byte)) {
        .size => |size| if (size != 0) removerExit(path, "the test wrote to its pipe", .{}),
        .errno => |e| removerExit(path, "read of the test's pipe failed, errno {d}", .{
            @backingInt(e),
        }),
    }
    removeAll(path);
    std.os.linux.exit(0);
}

/// Removes path and everything in it.
fn removeAll(path: [:0]const u8) void {
    const fd = switch (linux.open(.cwd, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0)) {
        .fd => |fd| fd,
        .errno => |e| removerExit(path, "open failed, errno {d}", .{@backingInt(e)}),
    };
    removeContents(path, fd);
    switch (std.os.linux.errno(std.os.linux.rmdir(path))) {
        .SUCCESS => {},
        else => |e| removerExit(path, "rmdir failed, errno {d}", .{@backingInt(e)}),
    }
}

/// Removes everything in the directory fd, then closes it.
fn removeContents(path: [:0]const u8, fd: std.os.linux.fd_t) void {
    var buffer: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) =
        undefined;
    var iterator: linux.DirIterator = .{ .fd = fd, .buf = &buffer };
    while (true) {
        const entry = switch (iterator.next()) {
            .entry => |entry| entry,
            .end => break,
            .errno => |e| removerExit(path, "getdents64 failed, errno {d}", .{@backingInt(e)}),
        };
        var flags: u32 = 0;
        switch (entry.type) {
            std.os.linux.DT.DIR => {
                const child = switch (linux.open(.fromFd(fd), entry.name, .{
                    .DIRECTORY = true,
                    .NOFOLLOW = true,
                }, 0)) {
                    .fd => |child| child,
                    .errno => |e| removerExit(path, "open of {s} failed, errno {d}", .{
                        entry.name,
                        @backingInt(e),
                    }),
                };
                removeContents(path, child);
                flags = std.os.linux.AT.REMOVEDIR;
            },
            std.os.linux.DT.UNKNOWN => removerExit(path, "{s} has no type", .{entry.name}),
            else => {},
        }
        switch (std.os.linux.errno(std.os.linux.unlinkat(fd, entry.name, flags))) {
            .SUCCESS => {},
            else => |e| removerExit(path, "unlink of {s} failed, errno {d}", .{
                entry.name,
                @backingInt(e),
            }),
        }
    }
    // a directory has nothing to flush
    linux.close(.flush_unreachable, fd);
}

/// std.log could wait forever on a lock another of the test's threads held
/// at the fork.
fn removerExit(path: []const u8, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("error: the remover of {s}: " ++ format ++ "\n", .{path} ++ args) catch {};
    if (linux.writeAll(2, writer.buffered())) |_| std.os.linux.exit(2);
    std.os.linux.exit(1);
}

fn exit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
