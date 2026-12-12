//! An app exits without Gpu.deinit while sop is stopped, so sop never sees
//! the app's end of its socket close, as if it were stuck in the GPU's driver.
//! The kernel has to kill sop. The app is a child of the test, and sop starts
//! headless, so it needs no GPU and no display server.

const vow = @import("vow_template").configure(.{
    // one, since an app with none would share no memory with sop
    .WindowId = enum { main },
}, .{
    .application_name = "orphan",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
});

/// Killed when the deadline expires, so neither outlives the test, -1 until
/// the test has them.
var app_pidfd: std.atomic.Value(std.os.linux.fd_t) = .init(-1);
var sop_pidfd: std.atomic.Value(std.os.linux.fd_t) = .init(-1);

fn killChildren() void {
    for ([_]*std.atomic.Value(std.os.linux.fd_t){ &app_pidfd, &sop_pidfd }) |pidfd| {
        const fd = pidfd.load(.acquire);
        if (fd != -1) signal(fd, .KILL);
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    deadline.start(.{ .on_expire = killChildren });
    // the app sends sop's pid, then waits for the test to open a pidfd for it
    const to_test = pipe();
    const to_app = pipe();
    switch (linux.fork()) {
        .child => {
            linux.close(.pipe, to_test[0]);
            linux.close(.pipe, to_app[1]);
            runApp(init.environ, to_test[1], to_app[0]);
        },
        .parent => |app| {
            // before the test waits on it, so the deadline can kill it
            const app_fd = switch (linux.pidfdOpen(app)) {
                .fd => |fd| fd,
                .errno => |e| errExit("pidfd_open of the app failed, errno {d}", .{e}),
            };
            app_pidfd.store(app_fd, .release);
            // so the app exiting early reads as the pipe's end
            linux.close(.pipe, to_test[1]);
            linux.close(.pipe, to_app[0]);
            deadline.waitFor("the app to send sop's pid");
            var pid: std.os.linux.pid_t = undefined;
            switch (linux.readAll(to_test[0], std.mem.asBytes(&pid))) {
                .full => {},
                .eof => errExit("the app exited before it sent sop's pid", .{}),
                .fail => |fail| errExit("read of sop's pid failed, errno {d}", .{fail.errno}),
            }
            const sop = switch (linux.pidfdOpen(pid)) {
                .fd => |fd| fd,
                .errno => |e| errExit("pidfd_open of sop failed, errno {d}", .{e}),
            };
            sop_pidfd.store(sop, .release);
            if (linux.writeAll(to_app[1], "x")) |incomplete| {
                errExit("write to the app failed, errno {d}", .{incomplete.errno});
            }
            deadline.waitFor("the app to exit");
            switch (linux.waitid(app_fd, .reap)) {
                .exit => |exit| switch (exit) {
                    .exited => |status| if (status != 0) {
                        errExit("the app exited with {d}", .{status});
                    },
                    else => errExit("the app ended with {any}", .{exit}),
                },
                .errno => |e| errExit("waitid of the app failed, errno {d}", .{e}),
            }
            deadline.waitFor("sop to die after the app exited");
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = sop, .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            switch (linux.poll(&fds, -1)) {
                .ready => {},
                .errno => |e| errExit("poll of sop's pidfd failed, errno {d}", .{e}),
            }
        },
        .parent_errno => |e| errExit("fork failed, errno {d}", .{e}),
    }
}

fn runApp(
    environ: std.process.Environ,
    to_test: std.os.linux.fd_t,
    from_test: std.os.linux.fd_t,
) noreturn {
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = environ,
            .display = .headless,
            .sop_stderr = .inherit,
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    // a reply means sop exec'd, past its prctl: a sop stopped before it
    // could outlive the app
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err, .{}) catch
            if (err.kind == .sop_exited) errExit("vow error: {f}", .{err});
    }
    signal(gpu.impl.sop, .STOP);
    const pid = pidOf(gpu.impl.sop);
    if (linux.writeAll(to_test, std.mem.asBytes(&pid))) |incomplete| {
        errExit("write of sop's pid failed, errno {d}", .{incomplete.errno});
    }
    var go: [1]u8 = undefined;
    switch (linux.readAll(from_test, &go)) {
        .full => {},
        .eof => errExit("the test exited before it opened sop's pidfd", .{}),
        .fail => |fail| errExit("read from the test failed, errno {d}", .{fail.errno}),
    }
    // without gpu.deinit
    std.os.linux.exit_group(0);
}

/// From the pidfd's fdinfo.
fn pidOf(pidfd: std.os.linux.fd_t) std.os.linux.pid_t {
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/self/fdinfo/{d}", .{pidfd}, 0) catch
        unreachable;
    const fd = switch (linux.open(.cwd, path, .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open of {s} failed, errno {d}", .{ path, e }),
    };
    defer linux.close(.ignore_flush_error, fd);
    var buffer: [512]u8 = undefined;
    const size = switch (linux.readAll(fd, &buffer)) {
        .full => errExit("{s} is over {d} bytes", .{ path, buffer.len }),
        .eof => |size| size,
        .fail => |fail| errExit("read of {s} failed, errno {d}", .{ path, fail.errno }),
    };
    const info = buffer[0..size];
    const key = "\nPid:\t";
    const start = (std.mem.indexOf(u8, info, key) orelse
        errExit("{s} has no Pid: '{s}'", .{ path, info })) + key.len;
    const end = std.mem.indexOfScalarPos(u8, info, start, '\n') orelse info.len;
    return std.fmt.parseInt(std.os.linux.pid_t, info[start..end], 10) catch
        errExit("{s} has Pid '{s}'", .{ path, info[start..end] });
}

/// One that exited already is done with.
fn signal(pidfd: std.os.linux.fd_t, sig: std.os.linux.SIG) void {
    switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(pidfd, sig, null, 0))) {
        .SUCCESS, .SRCH => {},
        else => |e| errExit("pidfd_send_signal failed, errno {d}", .{@backingInt(e)}),
    }
}

fn pipe() [2]std.os.linux.fd_t {
    return switch (linux.pipe2(.{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("pipe2 failed, errno {d}", .{e}),
    };
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
