//! A FUSE file system with one file, whose reads it holds until the test
//! answers them. Once a read has reached the server, the reader waits in the
//! kernel for the answer, and even SIGKILL doesn't end that wait, so a process
//! reading the file can't exit. It mounts through fusermount3, as an
//! unprivileged user.

pub const file_name = "held";

const root_node = 1;
const file_node = 2;

pub const Fuse = struct {
    dev: std.os.linux.fd_t,
    dir: [:0]const u8,
    thread: std.Thread,
    /// The futex word: 1 once a read is held.
    held: std.atomic.Value(u32) = .init(0),
    held_unique: u64 = 0,
    /// Set by answerAllReads.
    answering_all: std.atomic.Value(bool) = .init(false),

    /// Mounts on dir, an empty directory, and serves from a thread.
    pub fn mount(fuse: *Fuse, dir: [:0]const u8, environ: std.process.Environ) void {
        fuse.* = .{ .dev = undefined, .dir = dir, .thread = undefined };
        const sockets = switch (linux.socketpair(.stream, .{})) {
            .fds => |fds| fds,
            .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
        };
        var variable_buffer: [32]u8 = undefined;
        const variable = std.fmt.bufPrintSentinel(
            &variable_buffer,
            "_FUSE_COMMFD={d}",
            .{sockets[1]},
            0,
        ) catch unreachable;
        runFusermount(
            environ,
            &.{ "fusermount3", "-o", "fsname=vow-test", "--", dir },
            .{ .variable = variable, .comm = sockets[1] },
        );
        linux.close(.socket, sockets[1]);
        var byte: [1]u8 = undefined;
        var fds: [1]std.os.linux.fd_t = undefined;
        switch (linux.recvWithFds(sockets[0], &byte, &fds, 0)) {
            .received => |received| if (received.fds_count != 1) errExit(
                "fusermount3 sent {d} fds",
                .{received.fds_count},
            ),
            .errno => |e| errExit("recvmsg from fusermount3 failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        linux.close(.socket, sockets[0]);
        fuse.dev = fds[0];
        fuse.thread = std.Thread.spawn(.{}, serve, .{fuse}) catch |e|
            errExit("spawn of the FUSE server's thread failed with {t}", .{e});
    }

    pub fn unmount(fuse: *Fuse, environ: std.process.Environ) void {
        runFusermount(environ, &.{ "fusermount3", "-u", "-z", "--", fuse.dir }, null);
        fuse.thread.join();
        linux.close(.ignore_flush_error, fuse.dev);
    }

    pub fn awaitHeldRead(fuse: *Fuse) void {
        while (fuse.held.load(.acquire) == 0) {
            const wait: std.os.linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
            const rc = std.os.linux.futex_4arg(&fuse.held.raw, wait, 0, null);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS, .AGAIN, .INTR => {},
                else => |e| errExit("futex wait failed, errno {d}", .{@backingInt(e)}),
            }
        }
    }

    /// Answers the held read with EIO, so the next read is held.
    pub fn answerHeldRead(fuse: *Fuse) void {
        if (!fuse.answerIfHeld()) errExit("no read is held", .{});
    }

    /// Answers the held read and every one after it with EIO, for a test
    /// exiting on an error. A page fault whose read fails reads again.
    pub fn answerAllReads(fuse: *Fuse) void {
        fuse.answering_all.store(true, .seq_cst);
        _ = fuse.answerIfHeld();
    }

    /// Whoever takes the held read answers it.
    fn answerIfHeld(fuse: *Fuse) bool {
        if (fuse.held.swap(0, .seq_cst) == 0) return false;
        reply(fuse.dev, fuse.held_unique, -@as(i32, @backingInt(std.os.linux.E.IO)), &.{});
        return true;
    }
};

fn serve(fuse: *Fuse) void {
    // the kernel refuses a read into less than FUSE_MIN_READ_BUFFER
    var buffer: [16 * 1024]u8 align(8) = undefined;
    while (true) {
        const size = switch (linux.read(fuse.dev, &buffer)) {
            .size => |size| size,
            .errno => |e| switch (e) {
                // unmounted
                .NODEV => return,
                // the request was interrupted before it was read
                .NOENT => continue,
                else => errExit("read of /dev/fuse failed, errno {d}", .{@backingInt(e)}),
            },
        };
        if (size < @sizeOf(InHeader)) errExit("a FUSE request of {d} bytes", .{size});
        const header: *const InHeader = @ptrCast(&buffer);
        const body = buffer[@sizeOf(InHeader)..size];
        switch (header.opcode) {
            opcode.init => {
                const in: *align(1) const InitIn = @ptrCast(body.ptr);
                const out: InitOut = .{
                    .major = 7,
                    .minor = 31,
                    .max_readahead = in.max_readahead,
                    .max_background = 16,
                    .congestion_threshold = 12,
                    .max_write = 4096,
                    .time_gran = 1,
                };
                reply(fuse.dev, header.unique, 0, std.mem.asBytes(&out));
            },
            opcode.lookup => {
                const name = std.mem.sliceTo(body, 0);
                if (header.nodeid != root_node or !std.mem.eql(u8, name, file_name)) {
                    replyErrno(fuse.dev, header.unique, .NOENT);
                    continue;
                }
                const out: EntryOut = .{
                    .nodeid = file_node,
                    .generation = 1,
                    .attr = fileAttr(),
                };
                reply(fuse.dev, header.unique, 0, std.mem.asBytes(&out));
            },
            opcode.getattr => {
                const out: AttrOut = .{ .attr = switch (header.nodeid) {
                    root_node => rootAttr(),
                    file_node => fileAttr(),
                    else => errExit("getattr of node {d}", .{header.nodeid}),
                } };
                reply(fuse.dev, header.unique, 0, std.mem.asBytes(&out));
            },
            opcode.open => {
                // a direct read reaches the server, not the page cache
                const out: OpenOut = .{ .fh = 1, .open_flags = fopen_direct_io };
                reply(fuse.dev, header.unique, 0, std.mem.asBytes(&out));
            },
            opcode.read => {
                if (fuse.held.load(.acquire) != 0) errExit("a read while one is held", .{});
                fuse.held_unique = header.unique;
                fuse.held.store(1, .seq_cst);
                const wake: std.os.linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
                switch (std.os.linux.errno(std.os.linux.futex_3arg(&fuse.held.raw, wake, 1))) {
                    .SUCCESS => {},
                    else => |e| errExit("futex wake failed, errno {d}", .{@backingInt(e)}),
                }
                if (fuse.answering_all.load(.seq_cst)) _ = fuse.answerIfHeld();
            },
            opcode.flush, opcode.release => reply(fuse.dev, header.unique, 0, &.{}),
            opcode.forget, opcode.batch_forget, opcode.interrupt => {},
            else => replyErrno(fuse.dev, header.unique, .NOSYS),
        }
    }
}

fn replyErrno(dev: std.os.linux.fd_t, unique: u64, errno: std.os.linux.E) void {
    reply(dev, unique, -@as(i32, @backingInt(errno)), &.{});
}

fn reply(dev: std.os.linux.fd_t, unique: u64, errno: i32, body: []const u8) void {
    var buffer: [256]u8 = undefined;
    const size = @sizeOf(OutHeader) + body.len;
    const header: OutHeader = .{ .len = @intCast(size), .@"error" = errno, .unique = unique };
    @memcpy(buffer[0..@sizeOf(OutHeader)], std.mem.asBytes(&header));
    @memcpy(buffer[@sizeOf(OutHeader)..size], body);
    switch (linux.write(dev, buffer[0..size])) {
        .size => |written| if (written != size) errExit(
            "write of a FUSE reply wrote {d} of {d} bytes",
            .{ written, size },
        ),
        .errno => |e| switch (e) {
            // the request was interrupted, or the file system unmounted
            .NOENT, .NODEV => {},
            else => errExit("write of a FUSE reply failed, errno {d}", .{@backingInt(e)}),
        },
    }
}

fn rootAttr() Attr {
    return .{
        .ino = root_node,
        .mode = std.os.linux.S.IFDIR | 0o555,
        .nlink = 2,
        .uid = std.os.linux.getuid(),
        .gid = std.os.linux.getgid(),
    };
}

fn fileAttr() Attr {
    return .{
        .ino = file_node,
        .size = 4096,
        .blocks = 8,
        .mode = std.os.linux.S.IFREG | 0o444,
        .nlink = 1,
        .uid = std.os.linux.getuid(),
        .gid = std.os.linux.getgid(),
        .blksize = 4096,
    };
}

/// Runs fusermount3 and waits for it. comm: the socket fusermount3 sends
/// /dev/fuse over, kept open across the exec.
fn runFusermount(
    environ: std.process.Environ,
    argv: []const [:0]const u8,
    comm: ?struct { variable: [*:0]const u8, comm: std.os.linux.fd_t },
) void {
    var path_list: []const u8 = "";
    for (environ.block.slice) |maybe_entry| {
        const entry = std.mem.span(maybe_entry.?);
        if (std.mem.startsWith(u8, entry, "PATH=")) path_list = entry["PATH=".len..];
    }
    var argv_z: [8:null]?[*:0]const u8 = @splat(null);
    for (argv, 0..) |arg, index| argv_z[index] = arg.ptr;
    var envp: [2:null]?[*:0]const u8 = @splat(null);
    if (comm) |c| envp[0] = c.variable;
    const child = switch (linux.clone(.fork_pidfd, .{ .exit_signal = .CHLD })) {
        .child => {
            if (comm) |c| switch (std.os.linux.errno(std.os.linux.fcntl(
                c.comm,
                std.os.linux.F.SETFD,
                0,
            ))) {
                .SUCCESS => {},
                else => |e| childExit("fcntl", e),
            };
            childExit("execve of fusermount3", linux.execve(.search, .{
                .file = "fusermount3",
                .path_list = path_list,
            }, &argv_z, &envp));
        },
        .parent => |parent| parent,
        .parent_errno => |e| errExit("clone failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.pidfd, child.pidfd);
    switch (linux.waitid(child.pidfd, .reap)) {
        .exit => |exit| switch (exit) {
            .exited => |code| if (code != 0) errExit(
                "'{s} {s}' exited with {d}; the test needs FUSE (the fuse3 package)",
                .{ argv[0], argv[1], code },
            ),
            else => errExit("{s} exited with {any}", .{ argv[0], exit }),
        },
        .errno => |e| errExit("waitid failed, errno {d}", .{@backingInt(e)}),
    }
}

fn childExit(what: []const u8, errno: std.os.linux.E) noreturn {
    var buffer: [100]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "{s} failed, errno {d}\n", .{
        what,
        @backingInt(errno),
    }) catch unreachable;
    _ = linux.writeAll(2, message);
    std.os.linux.exit_group(127);
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

// include/uapi/linux/fuse.h

const opcode = struct {
    const lookup = 1;
    const forget = 2;
    const getattr = 3;
    const open = 14;
    const read = 15;
    const release = 18;
    const flush = 25;
    const init = 26;
    const interrupt = 36;
    const batch_forget = 42;
};

const fopen_direct_io = 1 << 0;

const InHeader = extern struct {
    len: u32,
    opcode: u32,
    unique: u64,
    nodeid: u64,
    uid: u32,
    gid: u32,
    pid: u32,
    total_extlen: u16,
    padding: u16,
};

const OutHeader = extern struct {
    len: u32,
    @"error": i32,
    unique: u64,
};

const InitIn = extern struct {
    major: u32,
    minor: u32,
    max_readahead: u32,
    flags: u32,
};

const InitOut = extern struct {
    major: u32,
    minor: u32,
    max_readahead: u32,
    flags: u32 = 0,
    max_background: u16,
    congestion_threshold: u16,
    max_write: u32,
    time_gran: u32,
    max_pages: u16 = 0,
    map_alignment: u16 = 0,
    flags2: u32 = 0,
    max_stack_depth: u32 = 0,
    request_timeout: u16 = 0,
    unused: [11]u16 = @splat(0),
};

const Attr = extern struct {
    ino: u64,
    size: u64 = 0,
    blocks: u64 = 0,
    atime: u64 = 0,
    mtime: u64 = 0,
    ctime: u64 = 0,
    atimensec: u32 = 0,
    mtimensec: u32 = 0,
    ctimensec: u32 = 0,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    rdev: u32 = 0,
    blksize: u32 = 0,
    flags: u32 = 0,
};

const EntryOut = extern struct {
    nodeid: u64,
    generation: u64,
    entry_valid: u64 = 0,
    attr_valid: u64 = 0,
    entry_valid_nsec: u32 = 0,
    attr_valid_nsec: u32 = 0,
    attr: Attr,
};

const AttrOut = extern struct {
    attr_valid: u64 = 0,
    attr_valid_nsec: u32 = 0,
    dummy: u32 = 0,
    attr: Attr,
};

const OpenOut = extern struct {
    fh: u64,
    open_flags: u32,
    backing_id: i32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(InitOut) == 64);
    std.debug.assert(@sizeOf(Attr) == 88);
    std.debug.assert(@sizeOf(EntryOut) == 128);
}

const std = @import("std");
const linux = @import("linux");
