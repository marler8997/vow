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
    /// For a test that kills sop while sop has a submit that never finishes.
    /// NVIDIA's kernel driver then spends about 5 s in sop's exit, holding a
    /// lock that every other process's driver calls wait for. That is past
    /// vow's default timeout, so no other test uses the GPU meanwhile.
    gpu_alone: bool = false,
};

pub fn start(options: Options) void {
    takeGpu(options.gpu_alone);
    armed_seconds = options.seconds;
    expiry_ns.store(monotonicNs() + @as(u64, options.seconds) * std.time.ns_per_s, .release);
    const thread = std.Thread.spawn(.{}, expire, .{options}) catch |e|
        errExit("spawn of the deadline's thread failed with {t}", .{e});
    thread.detach();
}

/// How many tests use the GPU at once on the machine. NVIDIA's kernel driver
/// creates and destroys one device at a time across all processes, taking
/// about 0.14 s for each. With 32 tests at once, a vkCreateDevice waits about
/// 5 s, past vow's default timeout.
const gpu_slots = 8;

const gpu_wait_minutes = 30;

/// Holds the test's share of the GPU, as flocks, until the test exits. The
/// clock starts after, so waiting for the GPU doesn't count against the test.
fn takeGpu(alone: bool) void {
    const give_up_ns = monotonicNs() + gpu_wait_minutes * std.time.ns_per_min;
    // A test waiting to run alone holds the gate, so tests that start later
    // wait for it instead of keeping the GPU busy.
    const gate_path = "/tmp/vow-test-gpu-gate";
    const gate = openLockFile(gate_path);
    waitForLock(gate, gate_path, std.posix.LOCK.EX, give_up_ns);
    const users_path = "/tmp/vow-test-gpu-users";
    const users = openLockFile(users_path);
    waitForLock(users, users_path, if (alone) std.posix.LOCK.EX else std.posix.LOCK.SH, give_up_ns);
    if (alone) return;
    closeLockFile(gate, gate_path);
    takeGpuSlot(give_up_ns);
}

/// Tests put fds at sop's fd numbers, so the lock files' fds stay above them.
const lock_fd_min = 256;

fn openLockFile(path: [*:0]const u8) std.os.linux.fd_t {
    const flags: std.os.linux.O = .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true };
    const rc = std.os.linux.open(path, flags, 0o600);
    const fd: std.os.linux.fd_t = switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |e| errExit("open {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    const dup_rc = std.os.linux.fcntl(fd, std.os.linux.F.DUPFD_CLOEXEC, lock_fd_min);
    const high_fd: std.os.linux.fd_t = switch (std.os.linux.errno(dup_rc)) {
        .SUCCESS => @intCast(dup_rc),
        else => |e| errExit("fcntl F_DUPFD_CLOEXEC of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    closeLockFile(fd, path);
    return high_fd;
}

fn closeLockFile(fd: std.os.linux.fd_t, path: [*:0]const u8) void {
    switch (std.os.linux.errno(std.os.linux.close(fd))) {
        .SUCCESS => {},
        else => |e| errExit("close {s} failed, errno {d}", .{ path, @backingInt(e) }),
    }
}

/// Returns whether the test now holds the flock.
fn tryLock(fd: std.os.linux.fd_t, path: [*:0]const u8, operation: i32) bool {
    switch (std.os.linux.errno(std.os.linux.flock(fd, operation | std.posix.LOCK.NB))) {
        .SUCCESS => return true,
        .AGAIN => return false,
        else => |e| errExit("flock {s} failed, errno {d}", .{ path, @backingInt(e) }),
    }
}

fn waitForLock(fd: std.os.linux.fd_t, path: [*:0]const u8, operation: i32, give_up_ns: u64) void {
    while (!tryLock(fd, path, operation)) {
        if (monotonicNs() >= give_up_ns) errExit(
            "{s} is still locked after {d} min",
            .{ path, gpu_wait_minutes },
        );
        sleepBeforeRetry();
    }
}

fn sleepBeforeRetry() void {
    const retry: std.os.linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
    switch (std.os.linux.errno(std.os.linux.nanosleep(&retry, null))) {
        .SUCCESS => {},
        else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
    }
}

fn takeGpuSlot(give_up_ns: u64) void {
    while (true) {
        for (0..gpu_slots) |slot| {
            var path_buffer: [64]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(
                &path_buffer,
                "/tmp/vow-test-gpu-slot-{d}",
                .{slot},
                0,
            ) catch unreachable;
            const fd = openLockFile(path);
            // the fd stays open, holding the slot, until the test exits
            if (tryLock(fd, path, std.posix.LOCK.EX)) return;
            closeLockFile(fd, path);
        }
        if (monotonicNs() >= give_up_ns) errExit(
            "every one of the {d} GPU slots (/tmp/vow-test-gpu-slot-*) is still held after {d} min",
            .{ gpu_slots, gpu_wait_minutes },
        );
        sleepBeforeRetry();
    }
}

/// Gives the test its options.seconds again from now, for a test whose
/// length is open, such as a fuzz test, which rearms it for each input.
pub fn rearm() void {
    expiry_ns.store(monotonicNs() + @as(u64, armed_seconds) * std.time.ns_per_s, .release);
}

var armed_seconds: u32 = 0;

/// Lifts the limit until start or rearm, for a test function that returns to
/// a test runner, which then waits as long as the build runner takes to send
/// its next command.
pub fn stop() void {
    expiry_ns.store(std.math.maxInt(u64), .release);
}

/// CLOCK_MONOTONIC's, when the deadline expires.
var expiry_ns: std.atomic.Value(u64) = .init(0);

fn monotonicNs() u64 {
    var now: std.os.linux.timespec = undefined;
    switch (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &now))) {
        .SUCCESS => {},
        else => |e| errExit("clock_gettime failed, errno {d}", .{@backingInt(e)}),
    }
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

/// Exits the test on a failure, with message first, so a cleanup that never
/// returns can't hide it. cleanup, such as stopping a server, has
/// cleanup_seconds before the test exits anyway, and message is printed
/// again after its output.
pub fn fail(message: []const u8, cleanup: ?*const fn () void) noreturn {
    // the test's thread and the deadline's can fail at once
    if (failing.swap(true, .acq_rel)) while (true) {
        const forever: std.os.linux.timespec = .{ .sec = 3600, .nsec = 0 };
        _ = std.os.linux.nanosleep(&forever, null);
    };
    std.log.err("{s}", .{message});
    recordSopStacks();
    if (cleanup) |clean_up| {
        const bound = std.Thread.spawn(.{}, boundCleanup, .{}) catch |e| {
            std.log.err("spawn of the cleanup's bound failed with {t}, so no cleanup", .{e});
            std.os.linux.exit_group(1);
        };
        bound.detach();
        clean_up();
        std.log.err("{s}", .{message});
    }
    std.os.linux.exit_group(1);
}

/// Has each of the test's sops print its stack to its log and exit, since a
/// failure can exit the test without the Gpu.deinit that would. The test's
/// cleanup prints sop's log.
fn recordSopStacks() void {
    const pid = std.os.linux.getpid();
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
            var comm_path_buffer: [64]u8 = undefined;
            var comm_buffer: [64]u8 = undefined;
            const comm = readProc(
                procPath(&comm_path_buffer, "/proc/{d}/comm", .{child_pid}),
                &comm_buffer,
            ) orelse continue;
            if (std.mem.eql(u8, comm, "memfd:sop\n")) recordSopStack(child_pid);
        }
    }
}

/// As long as Gpu.deinit waits for sop's stack.
const stack_wait_ms = 2000;

/// A thread stuck in the kernel runs no signal handler, so for a sop that
/// doesn't exit, it prints what the kernel shows of sop instead.
fn recordSopStack(pid: std.os.linux.pid_t) void {
    const pidfd_rc = std.os.linux.pidfd_open(pid, 0);
    const pidfd: std.os.linux.fd_t = switch (std.os.linux.errno(pidfd_rc)) {
        .SUCCESS => @intCast(pidfd_rc),
        else => |e| return std.debug.print("pidfd_open of sop {d} failed, errno {d}\n", .{
            pid,
            @backingInt(e),
        }),
    };
    defer switch (std.os.linux.errno(std.os.linux.close(pidfd))) {
        .SUCCESS => {},
        else => |e| std.debug.print("close of sop {d}'s pidfd failed, errno {d}\n", .{
            pid,
            @backingInt(e),
        }),
    };
    switch (std.os.linux.errno(std.os.linux.kill(pid, proto.stack_signal))) {
        .SUCCESS => {},
        else => |e| return std.debug.print("kill of sop {d} failed, errno {d}\n", .{
            pid,
            @backingInt(e),
        }),
    }
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = pidfd, .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    const rc = std.os.linux.poll(&fds, fds.len, stack_wait_ms);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => if (rc == 1) return,
        else => |e| return std.debug.print("poll of sop {d}'s pidfd failed, errno {d}\n", .{
            pid,
            @backingInt(e),
        }),
    }
    std.debug.print(
        "sop {d} didn't print its stack within {d} ms of the failure, and the kernel " ++
            "shows this of it:\n",
        .{ pid, stack_wait_ms },
    );
    printProcess(pid);
}

/// For a failure message formatted on the stack.
pub const max_message_size = 2048;

/// Formats a failure's message into buffer, cut short if it doesn't fit.
pub fn formatMessage(
    buffer: *[max_message_size]u8,
    comptime fmt: []const u8,
    args: anytype,
) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print(fmt, args) catch {};
    return writer.buffered();
}

var failing: std.atomic.Value(bool) = .init(false);

/// Whether the test is failing, so that its cleanup, which has
/// cleanup_seconds, need not let processes exit gracefully.
pub fn isFailing() bool {
    return failing.load(.acquire);
}

const cleanup_seconds = 30;

fn boundCleanup() void {
    const timeout: std.os.linux.timespec = .{ .sec = cleanup_seconds, .nsec = 0 };
    switch (std.os.linux.errno(std.os.linux.nanosleep(&timeout, null))) {
        .SUCCESS => {},
        else => |e| std.log.err("nanosleep failed, errno {d}", .{@backingInt(e)}),
    }
    std.log.err("the cleanup is still running after {d} s, so the test exits without it", .{
        cleanup_seconds,
    });
    printProcesses();
    std.os.linux.exit_group(1);
}

/// What the test waits for next, for the message if it never comes.
pub fn waitFor(what: [*:0]const u8) void {
    waiting_for.store(what, .release);
}

fn expire(options: Options) void {
    while (true) {
        const now = monotonicNs();
        const expiry = expiry_ns.load(.acquire);
        if (now >= expiry) break;
        const left = expiry - now;
        const timeout: std.os.linux.timespec = .{
            .sec = @intCast(left / std.time.ns_per_s),
            .nsec = @intCast(left % std.time.ns_per_s),
        };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&timeout, null))) {
            .SUCCESS => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
    printProcesses();
    var buffer: [max_message_size]u8 = undefined;
    fail(formatMessage(&buffer, "still running after {d} s, waiting for {s}", .{
        armed_seconds,
        waiting_for.load(.acquire),
    }), options.on_expire);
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
const proto = @import("proto");
