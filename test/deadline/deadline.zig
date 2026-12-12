//! One time limit on a whole test, instead of one on each of its waits,
//! which can then wait for good. A claim that something eventually happens
//! needs a clock to fail, and this is the one: a test still running past it
//! is hung, so it says what it was waiting for, and where the kernel shows
//! each thread of the test and of its descendants, such as sop, waiting,
//! then exits.

var waiting_for: std.atomic.Value([*:0]const u8) = .init("its start");

pub const Options = struct {
    /// Far past the test's run, and as long as a hung one should take to fail.
    seconds: u32 = 10,
    /// Called from the deadline's thread before it exits, after it prints
    /// the threads.
    on_expire: ?*const fn () void = null,
};

pub fn start(options: Options) void {
    const thread = std.Thread.spawn(.{}, expire, .{options}) catch |e|
        errExit("spawn of the deadline's thread failed with {t}", .{e});
    thread.detach();
}

/// What the test waits for next, for the message if it never comes.
pub fn waitFor(what: [*:0]const u8) void {
    waiting_for.store(what, .release);
}

fn expire(options: Options) void {
    const timeout: std.os.linux.timespec = .{ .sec = options.seconds, .nsec = 0 };
    switch (std.os.linux.errno(std.os.linux.nanosleep(&timeout, null))) {
        .SUCCESS => {},
        else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
    }
    printProcesses();
    if (options.on_expire) |on_expire| on_expire();
    errExit("still running after {d} s, waiting for {s}", .{
        options.seconds,
        waiting_for.load(.acquire),
    });
}

/// Where each thread of the test and of its descendants waits.
pub fn printProcesses() void {
    printProcess(std.os.linux.getpid());
    printChildren(std.os.linux.getpid());
}

/// And their children. Of every thread, since any of them can have a child.
fn printChildren(pid: std.os.linux.pid_t) void {
    var tids: [max_threads]std.os.linux.pid_t = undefined;
    for (listThreads(pid, &tids)) |tid| {
        var path_buffer: [64]u8 = undefined;
        var buffer: [1024]u8 = undefined;
        const path = procPath(&path_buffer, "/proc/{d}/task/{d}/children", .{ pid, tid });
        const children = readProc(path, &buffer) orelse continue;
        var pids = std.mem.tokenizeScalar(u8, children, ' ');
        while (pids.next()) |child| {
            const child_pid = std.fmt.parseInt(std.os.linux.pid_t, child, 10) catch {
                std.debug.print("{s} is '{s}'\n", .{ path, children });
                continue;
            };
            printProcess(child_pid);
            printChildren(child_pid);
        }
    }
}

const max_threads = 64;

fn printProcess(pid: std.os.linux.pid_t) void {
    var tids: [max_threads]std.os.linux.pid_t = undefined;
    for (listThreads(pid, &tids)) |tid| printThread(pid, tid);
}

fn listThreads(
    pid: std.os.linux.pid_t,
    tids: *[max_threads]std.os.linux.pid_t,
) []std.os.linux.pid_t {
    var path_buffer: [64]u8 = undefined;
    const path = procPath(&path_buffer, "/proc/{d}/task", .{pid});
    const rc = std.os.linux.open(path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    const fd: std.os.linux.fd_t = switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |e| {
            std.debug.print("open of {s} failed, errno {d}\n", .{ path, @backingInt(e) });
            return tids[0..0];
        },
    };
    defer closeProc(fd, path);
    var count: usize = 0;
    var buffer: [4096]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    while (true) {
        const size_rc = std.os.linux.getdents64(fd, &buffer, buffer.len);
        const size: usize = switch (std.os.linux.errno(size_rc)) {
            .SUCCESS => size_rc,
            else => |e| {
                std.debug.print("getdents64 of {s} failed, errno {d}\n", .{ path, @backingInt(e) });
                return tids[0..count];
            },
        };
        if (size == 0) return tids[0..count];
        var offset: usize = 0;
        while (offset < size) {
            const entry: *const std.os.linux.dirent64 = @ptrCast(@alignCast(&buffer[offset]));
            offset += entry.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            const tid = std.fmt.parseInt(std.os.linux.pid_t, name, 10) catch continue;
            if (count == tids.len) {
                std.debug.print("{s} has over {d} threads\n", .{ path, tids.len });
                return tids[0..count];
            }
            tids[count] = tid;
            count += 1;
        }
    }
}

/// Reads nothing that takes the process's mmap_lock, which a thread stuck in
/// the kernel can hold.
fn printThread(pid: std.os.linux.pid_t, tid: std.os.linux.pid_t) void {
    var path_buffer: [64]u8 = undefined;
    var stat_buffer: [1024]u8 = undefined;
    const stat_path = procPath(&path_buffer, "/proc/{d}/task/{d}/stat", .{ pid, tid });
    const stat = readProc(stat_path, &stat_buffer) orelse return;
    // "tid (name) state ...", where the name can hold any byte
    const name_start = std.mem.indexOfScalar(u8, stat, '(') orelse 0;
    const name_end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse stat.len;
    if (name_end + 2 >= stat.len) {
        std.debug.print("{s} is '{s}'\n", .{ stat_path, stat });
        return;
    }
    const name = stat[name_start + 1 .. name_end];
    const state = stat[name_end + 2];
    if (state == 'Z') {
        std.debug.print("process {d} thread {d} ({s}): state Z\n", .{ pid, tid, name });
        return;
    }
    // after the state: ppid, pgrp, session, tty_nr, tpgid, then flags
    var fields = std.mem.tokenizeScalar(u8, stat[name_end + 2 ..], ' ');
    for (0..6) |_| _ = fields.next();
    const flags = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch {
        std.debug.print("{s} is '{s}'\n", .{ stat_path, stat });
        return;
    };
    var wchan_buffer: [256]u8 = undefined;
    const wchan = readProc(
        procPath(&path_buffer, "/proc/{d}/task/{d}/wchan", .{ pid, tid }),
        &wchan_buffer,
    ) orelse return;
    // the kernel shows an exiting thread's wait, but not its syscall
    const pf_exiting = 0x4;
    if (flags & pf_exiting != 0) {
        std.debug.print("process {d} thread {d} ({s}): state {c}, exiting, waiting in {s}\n", .{
            pid,
            tid,
            name,
            state,
            wchan,
        });
        return;
    }
    var syscall_buffer: [256]u8 = undefined;
    const syscall = readProc(
        procPath(&path_buffer, "/proc/{d}/task/{d}/syscall", .{ pid, tid }),
        &syscall_buffer,
    ) orelse return;
    std.debug.print("process {d} thread {d} ({s}): state {c}, waiting in {s}, syscall {s}\n", .{
        pid,
        tid,
        name,
        state,
        wchan,
        std.mem.trimEnd(u8, syscall, "\n"),
    });
}

fn closeProc(fd: std.os.linux.fd_t, path: []const u8) void {
    switch (std.os.linux.errno(std.os.linux.close(fd))) {
        .SUCCESS => {},
        else => |e| std.debug.print("close of {s} failed, errno {d}\n", .{ path, @backingInt(e) }),
    }
}

fn procPath(buffer: *[64]u8, comptime format: []const u8, args: anytype) [:0]const u8 {
    // a pid takes at most 7 digits
    return std.fmt.bufPrintSentinel(buffer, format, args, 0) catch unreachable;
}

/// Null after printing why, as a thread can exit while it's read.
fn readProc(path: [:0]const u8, buffer: []u8) ?[]const u8 {
    const rc = std.os.linux.open(path, .{ .CLOEXEC = true }, 0);
    const fd: std.os.linux.fd_t = switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |e| {
            std.debug.print("open of {s} failed, errno {d}\n", .{ path, @backingInt(e) });
            return null;
        },
    };
    defer closeProc(fd, path);
    var size: usize = 0;
    while (size < buffer.len) {
        const read_rc = std.os.linux.read(fd, buffer[size..].ptr, buffer.len - size);
        switch (std.os.linux.errno(read_rc)) {
            .SUCCESS => {},
            else => |e| {
                std.debug.print("read of {s} failed, errno {d}\n", .{ path, @backingInt(e) });
                return null;
            },
        }
        if (read_rc == 0) return buffer[0..size];
        size += read_rc;
    }
    std.debug.print("{s} is over {d} bytes\n", .{ path, buffer.len });
    return null;
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.os.linux.exit_group(1);
}

const std = @import("std");
