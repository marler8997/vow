//! What vow logs about a sop that it asked to print its stack and exit, but
//! that didn't exit, or that the app asked about. sop's main thread can be in an uninterruptible wait in
//! the kernel, which runs no signal handler, or another thread can be stuck in
//! the kernel, which keeps sop from exiting. The kernel shows a parent each
//! thread's state, kernel wait, and syscall, with the user stack and
//! instruction pointers. It lets the parent read sop's memory too, but it
//! doesn't show the other registers, so vow can't unwind the stacks. vow logs
//! each stack's words that point just past a call instruction instead, which
//! include its return addresses, and sop's executable mappings to place them
//! in. A child process reads sop's mappings and memory, which can wait
//! forever (see scanInChild).

const max_threads = 64;
/// How long the scan of sop's mappings and stacks can take.
pub const scan_wait_ms = 1000;

pub fn logStuckSop(pid: std.os.linux.pid_t) void {
    var threads: Threads = .{};
    logThreadsInto(pid, &threads) catch return;
    scanInChild(pid, &threads) catch return;
}

/// Each thread's state and kernel wait, for a sop that doesn't exit.
pub fn logThreads(pid: std.os.linux.pid_t) void {
    var threads: Threads = .{};
    logThreadsInto(pid, &threads) catch {};
}

const Thread = struct {
    tid: std.os.linux.pid_t,
    sp: u64,
    /// The end of the mapping that holds sp.
    stack_end: ?u64 = null,
};

/// The threads whose stack pointers the kernel shows.
const Threads = struct {
    items: [max_threads]Thread = undefined,
    count: u8 = 0,
};

fn logThreadsInto(pid: std.os.linux.pid_t, threads: *Threads) error{Stop}!void {
    var path_buffer: [64]u8 = undefined;
    const path = procPath(&path_buffer, "/proc/{d}/task", .{pid});
    const dir = try openProc(path, .{ .DIRECTORY = true });
    defer linux.close(.ignore_flush_error, dir);
    var buffer: [4096]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    while (true) {
        const rc = std.os.linux.getdents64(dir, &buffer, buffer.len);
        const size = switch (std.os.linux.errno(rc)) {
            .SUCCESS => rc,
            else => |e| return procFailed("getdents64", path, e),
        };
        if (size == 0) return;
        var offset: usize = 0;
        while (offset < size) {
            const entry: *align(1) const std.os.linux.dirent64 = @ptrCast(&buffer[offset]);
            offset += entry.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            if (name[0] == '.') continue;
            const tid = std.fmt.parseInt(std.os.linux.pid_t, name, 10) catch
                std.debug.panic("{s} has '{s}', which isn't a thread id", .{ path, name });
            // a thread vow can't read about doesn't keep it from the others
            const sp = (logThread(pid, tid) catch continue) orelse continue;
            if (threads.count == max_threads) {
                log.err("  (the scans below leave out thread {d})", .{tid});
                continue;
            }
            threads.items[threads.count] = .{ .tid = tid, .sp = sp };
            threads.count += 1;
        }
    }
}

/// Returns the thread's user stack pointer, if the kernel shows it.
fn logThread(pid: std.os.linux.pid_t, tid: std.os.linux.pid_t) error{Stop}!?u64 {
    var path_buffer: [64]u8 = undefined;
    var stat_buffer: [1024]u8 = undefined;
    const stat_path = procPath(&path_buffer, "/proc/{d}/task/{d}/stat", .{ pid, tid });
    // "tid (name) state ...", where the name can hold any byte; the kernel
    // appends fields, so only a prefix holds the ones read here
    const stat = try readProc(stat_path, &stat_buffer, .{ .prefix = true });
    const name_start = std.mem.indexOfScalar(u8, stat, '(');
    const name_end = std.mem.lastIndexOfScalar(u8, stat, ')');
    if (name_start == null or name_end == null or name_end.? + 2 >= stat.len) std.debug.panic(
        "{s} is '{s}'",
        .{ stat_path, stat },
    );
    const name = stat[name_start.? + 1 .. name_end.?];
    const state = stat[name_end.? + 2];
    // after the state: ppid, pgrp, session, tty_nr, tpgid, then flags
    var fields = std.mem.tokenizeScalar(u8, stat[name_end.? + 4 ..], ' ');
    for (0..5) |_| _ = fields.next();
    const flags = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch
        std.debug.panic("{s} is '{s}'", .{ stat_path, stat });
    if (state == 'Z') {
        log.err("sop thread {d} ({s}): state Z", .{ tid, name });
        return null;
    }
    var wchan_buffer: [1024]u8 = undefined;
    const wchan = try readProc(
        procPath(&path_buffer, "/proc/{d}/task/{d}/wchan", .{ pid, tid }),
        &wchan_buffer,
        .{},
    );
    // Once a thread exits, its memory is gone, and the kernel shows nothing
    // more of it but its wait. One can take long to exit, as NVIDIA's driver
    // does to close its device files.
    const pf_exiting = 0x4;
    if (flags & pf_exiting != 0) {
        log.err("sop thread {d} ({s}): state {c}, exiting, waiting in {s}", .{
            tid,
            name,
            state,
            wchan,
        });
        return null;
    }
    var syscall_buffer: [256]u8 = undefined;
    const syscall_path = procPath(&path_buffer, "/proc/{d}/task/{d}/syscall", .{ pid, tid });
    const syscall = std.mem.trimEnd(u8, try readProc(syscall_path, &syscall_buffer, .{}), "\n");
    log.err("sop thread {d} ({s}): state {c}, waiting in {s}, syscall {s}", .{
        tid,
        name,
        state,
        wchan,
        syscall,
    });
    // "running", or the syscall's number and arguments, or -1 outside a
    // syscall, then the stack pointer and the instruction pointer
    if (std.mem.eql(u8, syscall, "running")) return null;
    const pc_space = std.mem.lastIndexOfScalar(u8, syscall, ' ') orelse
        std.debug.panic("{s} is '{s}'", .{ syscall_path, syscall });
    const sp_space = std.mem.lastIndexOfScalar(u8, syscall[0..pc_space], ' ') orelse
        std.debug.panic("{s} is '{s}'", .{ syscall_path, syscall });
    const sp = syscall[sp_space + 1 .. pc_space];
    if (std.mem.startsWith(u8, sp, "0x")) {
        if (std.fmt.parseInt(u64, sp[2..], 16)) |value| return value else |_| {}
    }
    std.debug.panic("{s} is '{s}'", .{ syscall_path, syscall });
}

/// Reading sop's maps and memory takes sop's mmap_lock, which a sop thread
/// stuck in the kernel can hold, and nothing ends the wait for it but its
/// release. So a child process reads them and sends what it finds, and if it
/// takes over scan_wait_ms, vow gives up on it.
fn scanInChild(pid: std.os.linux.pid_t, threads: *Threads) error{Stop}!void {
    var maps_path_buffer: [64]u8 = undefined;
    var mem_path_buffer: [64]u8 = undefined;
    // the kernel checks the access at open, which takes no mmap_lock, so the
    // child, which Yama's ptrace_scope 1 wouldn't let open them, can read them
    const maps_path = procPath(&maps_path_buffer, "/proc/{d}/maps", .{pid});
    const maps = try openProc(maps_path, .{});
    defer linux.close(.ignore_flush_error, maps);
    const mem_path = procPath(&mem_path_buffer, "/proc/{d}/mem", .{pid});
    const mem = try openProc(mem_path, .{});
    defer linux.close(.ignore_flush_error, mem);
    const pipe = switch (linux.pipe2(.{ .cloexec = true })) {
        .fds => |fds| fds,
        .errno => |e| {
            log.err("pipe2 for the scan of sop failed, errno {d}", .{@backingInt(e)});
            return error.Stop;
        },
    };
    defer linux.close(.pipe, pipe[0]);
    const app_pid = std.os.linux.getpid();
    const child_pid = switch (linux.clone(.fork, .{ .exit_signal = null })) {
        .child => scan(app_pid, maps, mem, pipe[1], threads),
        .parent => |scan_pid| scan_pid,
        .parent_errno => |e| {
            linux.close(.pipe, pipe[1]);
            log.err("clone for the scan of sop failed, errno {d}", .{@backingInt(e)});
            return error.Stop;
        },
    };
    linux.close(.pipe, pipe[1]);

    log.err("sop's executable mappings:", .{});
    var step: union(enum) { maps, stack: std.os.linux.pid_t } = .maps;
    const deadline = linux.MonoInstant(.MONOTONIC).now().addNs(
        scan_wait_ms * std.time.ns_per_ms,
    );
    while (true) {
        const now = linux.MonoInstant(.MONOTONIC).now();
        const left_ms: i32 = switch (now.order(deadline)) {
            .lt => @intCast(std.math.divCeil(
                u64,
                now.elapsedNs(deadline),
                std.time.ns_per_ms,
            ) catch unreachable),
            .eq, .gt => 0,
        };
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = pipe[0], .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, left_ms)) {
            .ready => |ready| if (ready == 0) {
                switch (step) {
                    .maps => log.err(
                        "the read of sop's maps didn't finish within {d} ms",
                        .{scan_wait_ms},
                    ),
                    .stack => |tid| log.err(
                        "the scan of thread {d}'s stack didn't finish within {d} ms",
                        .{ tid, scan_wait_ms },
                    ),
                }
                logStuckScan(child_pid);
                // vow doesn't reap the scan before this, so its pid is still the
                // scan's
                switch (linux.kill(child_pid, .KILL)) {
                    .SUCCESS => {},
                    // it stays until sop's mmap_lock is released
                    .PERM => log.err(
                        "vow can't kill the scan: the app's credentials changed since it " ++
                            "started, or a security module denies the signal",
                        .{},
                    ),
                    else => |e| std.debug.panic("kill failed, errno {d}", .{@backingInt(e)}),
                }
                _ = reap(child_pid);
                return;
            },
            .errno => |e| std.debug.panic("poll of the scan's pipe failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        var record: Record = undefined;
        switch (linux.read(pipe[0], std.mem.asBytes(&record))) {
            .size => |size| if (size != @sizeOf(Record)) {
                if (size != 0) std.debug.panic("a scan record of {d} bytes", .{size});
                return scanExited(reap(child_pid) orelse return, "before it was done");
            },
            .errno => |e| std.debug.panic("read of the scan's pipe failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        switch (record) {
            .close_failed => |e| log.err(
                "the scan's process keeps the app's fds open: close_range failed, errno {d}",
                .{@backingInt(e)},
            ),
            .mapping => |*mapping| log.err("  {s}{s}", .{
                mapping.line[0..mapping.line_size],
                if (mapping.truncated) "..." else "",
            }),
            .executable_full => log.err("  (the scans below leave out the mapping above)", .{}),
            .stack_unmapped => |*thread| log.err(
                "thread {d}'s stack pointer 0x{x} is in none of sop's mappings",
                .{ thread.tid, thread.sp },
            ),
            .stack => |tid| {
                step = .{ .stack = tid };
                log.err(
                    "words on thread {d}'s stack that point just past a call, innermost first:",
                    .{tid},
                );
            },
            .return_address => |*address| log.err("  sp+0x{x}: 0x{x}", .{
                address.sp_offset,
                address.address,
            }),
            .scan_limit => log.err(
                "  (the scan stops at {d})",
                .{stackscan.max_return_addresses},
            ),
            .read_failed => |*failed| logProcFailure("read", switch (failed.file) {
                .maps => maps_path,
                .mem => mem_path,
            }, failed.errno),
            .sop_exited => |file| logSopExited(switch (file) {
                .maps => maps_path,
                .mem => mem_path,
            }),
            .done => break,
        }
    }
    const exit = reap(child_pid) orelse return;
    switch (exit) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    scanExited(exit, "after it was done");
}

/// The scan's child runs only syscalls and exits only once done, so only a
/// SIGKILL, as from the OOM killer, ends it early without a bug in vow.
fn scanExited(exit: linux.ProcessExit, when: []const u8) void {
    switch (exit) {
        .killed => |sig| if (sig == .KILL) {
            log.err("the scan of sop was killed {s}", .{when});
            return;
        },
        else => {},
    }
    std.debug.panic("the scan of sop exited {s}: {any}", .{ when, exit });
}

/// What the scan's child sends, in one write each, which a pipe keeps whole.
const Record = union(enum) {
    close_failed: std.os.linux.E,
    mapping: struct {
        line: [1024]u8,
        line_size: u16,
        truncated: bool,
    },
    executable_full,
    stack_unmapped: struct { tid: std.os.linux.pid_t, sp: u64 },
    /// The scan of this thread's stack starts.
    stack: std.os.linux.pid_t,
    return_address: stackscan.ReturnAddress,
    scan_limit,
    read_failed: struct { file: File, errno: std.os.linux.E },
    sop_exited: File,
    done,

    const File = enum { maps, mem };

    comptime {
        // Linux's PIPE_BUF
        std.debug.assert(@sizeOf(Record) <= 4096);
    }
};

/// The child. It runs only syscalls, since the app's other threads may have
/// held locks at the fork, and ends with a done record unless it crashes.
fn scan(
    app_pid: std.os.linux.pid_t,
    maps: std.os.linux.fd_t,
    mem: std.os.linux.fd_t,
    out: std.os.linux.fd_t,
    threads: *Threads,
) noreturn {
    // a child stuck on sop's mmap_lock would keep the app's fds open
    var keep = [_]std.os.linux.fd_t{ 2, maps, mem, out };
    std.mem.sortUnstable(std.os.linux.fd_t, &keep, {}, std.sort.asc(std.os.linux.fd_t));
    var first: std.os.linux.fd_t = 0;
    for (keep ++ [_]std.os.linux.fd_t{std.math.maxInt(std.os.linux.fd_t)}) |kept| {
        if (kept > first) switch (linux.closeRange(first, kept - 1)) {
            .SUCCESS => {},
            // Linux before 5.9, or a seccomp filter that refuses it
            .NOSYS, .PERM => {
                closeAllBut(out, &keep);
                break;
            },
            else => |e| {
                send(out, .{ .close_failed = e });
                break;
            },
        };
        first = kept +| 1;
    }
    switch (std.os.linux.errno(std.os.linux.prctl(
        @backingInt(std.os.linux.PR.SET_PDEATHSIG),
        @backingInt(std.os.linux.SIG.KILL),
        0,
        0,
        0,
    ))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("prctl PR_SET_PDEATHSIG failed, errno {d}", .{
            @backingInt(e),
        }),
    }
    // the app exited before the prctl
    if (std.os.linux.getppid() != app_pid) std.os.linux.exit_group(0);

    var executable: stackscan.Executable = .{};
    var buffer: [stackscan.Mappings.buffer_size]u8 = undefined;
    var mappings: stackscan.Mappings = .init(maps, &buffer);
    while (mappings.next() catch {
        send(out, .{ .read_failed = .{ .file = .maps, .errno = mappings.reader.errno } });
        send(out, .done);
        std.os.linux.exit_group(0);
    }) |mapping| {
        for (threads.items[0..threads.count]) |*thread| {
            if (thread.sp >= mapping.start and thread.sp < mapping.end) {
                thread.stack_end = mapping.end;
            }
        }
        if (!mapping.executable) continue;
        var record: Record = .{ .mapping = .{
            .line = undefined,
            .line_size = @intCast(@min(mapping.line.len, 1024)),
            .truncated = mapping.line.len > 1024,
        } };
        @memcpy(
            record.mapping.line[0..record.mapping.line_size],
            mapping.line[0..record.mapping.line_size],
        );
        send(out, record);
        if (!executable.add(mapping)) send(out, .executable_full);
    }
    for (threads.items[0..threads.count]) |thread| {
        scanStack(mem, out, thread, &executable);
    }
    send(out, .done);
    std.os.linux.exit_group(0);
}

/// scan's fallback when close_range fails with ENOSYS or EPERM. It closes every
/// fd that /proc/self/fd lists, except keep.
fn closeAllBut(out: std.os.linux.fd_t, keep: []const std.os.linux.fd_t) void {
    const dir = switch (linux.open(
        .cwd,
        "/proc/self/fd",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true },
        0,
    )) {
        .fd => |dir_fd| dir_fd,
        .errno => |e| return send(out, .{ .close_failed = e }),
    };
    defer linux.close(.ignore_flush_error, dir);
    var buf: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) =
        undefined;
    var it: linux.DirIterator = .{ .fd = dir, .buf = &buf };
    while (true) switch (it.next()) {
        .entry => |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) {
                continue;
            }
            const listed = std.fmt.parseInt(std.os.linux.fd_t, entry.name, 10) catch
                std.debug.panic("/proc/self/fd lists '{s}'", .{entry.name});
            if (listed == dir or std.mem.indexOfScalar(std.os.linux.fd_t, keep, listed) != null) {
                continue;
            }
            linux.close(.ignore_flush_error, listed);
        },
        .end => return,
        .errno => |e| return send(out, .{ .close_failed = e }),
    };
}

fn scanStack(
    mem: std.os.linux.fd_t,
    out: std.os.linux.fd_t,
    thread: Thread,
    executable: *const stackscan.Executable,
) void {
    const stack_end = thread.stack_end orelse {
        send(out, .{ .stack_unmapped = .{ .tid = thread.tid, .sp = thread.sp } });
        return;
    };
    send(out, .{ .stack = thread.tid });
    var addresses: stackscan.ReturnAddresses = .init(
        mem,
        executable,
        thread.sp,
        @min(stack_end, thread.sp + stackscan.max_scan_size),
    );
    var found: u32 = 0;
    while (addresses.next() catch |e| switch (e) {
        error.ReadFailed => {
            send(out, .{ .read_failed = .{ .file = .mem, .errno = addresses.errno } });
            return;
        },
        error.EndOfStream => {
            send(out, .{ .sop_exited = .mem });
            return;
        },
    }) |address| {
        send(out, .{ .return_address = address });
        found += 1;
        if (found == stackscan.max_return_addresses) {
            send(out, .scan_limit);
            return;
        }
    }
}

/// In the child. vow closing its end, after the scan took too long, ends it.
fn send(out: std.os.linux.fd_t, record: Record) void {
    switch (linux.write(out, std.mem.asBytes(&record))) {
        .size => |size| if (size != @sizeOf(Record)) std.debug.panic(
            "write of a scan record wrote {d} bytes",
            .{size},
        ),
        .errno => |e| switch (e) {
            .PIPE => std.os.linux.exit_group(0),
            else => std.debug.panic("write of a scan record failed, errno {d}", .{
                @backingInt(e),
            }),
        },
    }
}

/// Logs where the scan's child waits in the kernel.
fn logStuckScan(child_pid: std.os.linux.pid_t) void {
    var path_buffer: [64]u8 = undefined;
    var wchan_buffer: [1024]u8 = undefined;
    const wchan = readProc(
        procPath(&path_buffer, "/proc/{d}/wchan", .{child_pid}),
        &wchan_buffer,
        .{},
    ) catch return;
    var syscall_buffer: [256]u8 = undefined;
    const syscall = std.mem.trimEnd(u8, readProc(
        procPath(&path_buffer, "/proc/{d}/syscall", .{child_pid}),
        &syscall_buffer,
        .{},
    ) catch return, "\n");
    log.err(
        "the scan waits in {s}, syscall {s}; reading sop's maps and memory waits for " ++
            "sop's mmap_lock, which a sop thread stuck in the kernel can hold",
        .{ wchan, syscall },
    );
}

/// Reaps the scan, which exits or was killed, waiting up to scan_wait_ms. A
/// scan stuck on sop's mmap_lock can outlast even SIGKILL, and then vow leaves
/// it, returning null.
fn reap(pid: std.os.linux.pid_t) ?linux.ProcessExit {
    const deadline = linux.MonoInstant(.MONOTONIC).now().addNs(scan_wait_ms * std.time.ns_per_ms);
    while (true) {
        switch (linux.waitidPid(.nohang, pid, .reap)) {
            .exit => |exit| return exit,
            .running => {},
            .errno => |e| std.debug.panic("waitid of the scan of sop failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        if (linux.MonoInstant(.MONOTONIC).now().order(deadline) != .lt) {
            log.err("the scan of sop didn't exit within {d} ms, so vow leaves it", .{
                scan_wait_ms,
            });
            return null;
        }
        const interval: std.os.linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&interval, null))) {
            .SUCCESS, .INTR => {},
            else => |e| std.debug.panic("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
}

fn procPath(buffer: *[64]u8, comptime format: []const u8, args: anytype) [:0]const u8 {
    // a pid takes at most 7 digits
    return std.fmt.bufPrintSentinel(buffer, format, args, 0) catch unreachable;
}

/// The file's contents, which Linux's format bounds to fit in buffer, or with
/// prefix, its first buffer.len bytes.
fn readProc(
    path: [:0]const u8,
    buffer: []u8,
    options: struct { prefix: bool = false },
) error{Stop}![]u8 {
    const fd = try openProc(path, .{});
    defer linux.close(.ignore_flush_error, fd);
    return switch (linux.readAll(fd, buffer)) {
        .full => if (options.prefix) buffer else std.debug.panic(
            "{s} is over {d} bytes",
            .{ path, buffer.len },
        ),
        .eof => |size| buffer[0..size],
        .fail => |fail| procFailed("read", path, fail.errno),
    };
}

fn openProc(path: [:0]const u8, flags: linux.OpenFlags) error{Stop}!std.os.linux.fd_t {
    return switch (linux.open(.cwd, path, flags, 0)) {
        .fd => |fd| fd,
        .errno => |e| procFailed("open", path, e),
    };
}

/// sop can exit while vow reads about it, and the kernel can refuse vow, as
/// with Yama's ptrace_scope 3.
fn procFailed(call: []const u8, path: []const u8, errno: std.os.linux.E) error{Stop} {
    logProcFailure(call, path, errno);
    return error.Stop;
}

fn logProcFailure(call: []const u8, path: []const u8, errno: std.os.linux.E) void {
    switch (errno) {
        .SRCH => logSopExited(path),
        .NOENT => log.err("{s} of {s} failed with ENOENT: sop exited, or /proc isn't mounted", .{
            call,
            path,
        }),
        else => log.err("{s} of {s} failed, errno {d}", .{ call, path, @backingInt(errno) }),
    }
}

fn logSopExited(path: []const u8) void {
    log.err("sop exited while vow read {s}", .{path});
}

const log = std.log.scoped(.vow);

const std = @import("std");
const linux = @import("linux");
const stackscan = @import("stackscan");
