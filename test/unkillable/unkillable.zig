//! Gpu.deinit where the kernel keeps a wait from ending, which the test makes
//! with a FUSE file system of its own whose reads it doesn't answer. deinit has
//! to give up, log where the wait is, and still release everything of vow's in
//! the app: its fds and its mappings.
//! - sop that SIGKILL can't end: the test layer holds sop's vkCreateDevice in
//!   a read of the file.
//! - vow's scan of a stuck sop that can't finish: the layer leaves a pointer
//!   into the mapped file on the stack of a hang that blocks every signal, so
//!   vow scans sop's stack from outside and faults in the file's page through
//!   sop, holding sop's mmap_lock.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { main },
    .ImageId = enum { main },
}, .{
    .application_name = "unkillable",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .window_buffering = .double_buffered,
    .images = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
});

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const layer_dir = args.next() orelse errExit("missing the test layer's directory", .{});
    const mount_dir = args.next() orelse errExit("missing the directory to mount on", .{});
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    // each deinit waits out sop's stack, then the scan or sop's exit
    deadline.start(.{ .seconds = 60, .on_expire = cleanUp });
    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    control = .listen(cleanUp);
    const environ = control.environ(init.environ, layer_dir);
    deadline.waitFor("the FUSE mount");
    server.mount(mount_dir, init.environ);
    mounted = .{ .environ = init.environ };
    var path_buffer: [layer_control.path_size]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ mount_dir, fuse.file_name }) catch
        errExit("{s} is too long a path", .{mount_dir});
    checkUnkillableSop(environ, path);
    checkStuckScan(environ, path);
    deadline.waitFor("the FUSE unmount");
    mounted = null;
    server.unmount(init.environ);
}

fn checkUnkillableSop(environ: std.process.Environ, path: []const u8) void {
    var before: Resources = .{};
    before.read();
    const log_start = vow_log.text().len;
    var gpu: vow.Gpu = undefined;
    startGpu(&gpu, environ);
    control.hangNextInRead("vkCreateDevice", path);
    awaitHang(&gpu);
    server.awaitHeldRead();
    const sop_pid = gpu.impl.sop_pid;
    deadline.waitFor("Gpu.deinit with a sop SIGKILL can't end");
    gpu.deinit(.default);

    const log = vow_log.text()[log_start..];
    const gave_up = std.mem.indexOf(u8, log, "sop didn't exit within") orelse
        errExit("vow didn't log giving up on sop's exit", .{});
    // after that, the line for sop's main thread, which waits in the read
    var buffer: [64]u8 = undefined;
    const main_thread = std.fmt.bufPrint(&buffer, "sop thread {d} (", .{sop_pid}) catch
        unreachable;
    const line = logLine(log[gave_up..], main_thread) orelse
        errExit("vow logged no line for sop's main thread once it gave up on sop", .{});
    if (std.mem.indexOf(u8, line, "state D") == null or
        std.mem.indexOf(u8, line, "waiting in request_wait_answer") == null)
    {
        errExit("vow logged '{s}' for sop's main thread, held in a FUSE read", .{line});
    }
    var after: Resources = .{};
    after.read();
    after.expectSame(&before, control.layer.?);

    server.answerHeldRead();
    deadline.waitFor("sop to exit once its read was answered");
    awaitChildren();
}

fn checkStuckScan(environ: std.process.Environ, path: []const u8) void {
    var before: Resources = .{};
    before.read();
    const log_start = vow_log.text().len;
    var gpu: vow.Gpu = undefined;
    startGpu(&gpu, environ);
    control.hangNextPointingInto("vkCreateDevice", path);
    awaitHang(&gpu);
    const sop_pid = gpu.impl.sop_pid;
    deadline.waitFor("Gpu.deinit with sop's stack pointing into the FUSE file");
    gpu.deinit(.default);
    if (server.held.load(.acquire) == 0) errExit("vow's scan of sop didn't read the file", .{});

    const log = vow_log.text()[log_start..];
    var buffer: [80]u8 = undefined;
    const timed_out = std.fmt.bufPrint(
        &buffer,
        "the scan of thread {d}'s stack didn't finish within",
        .{sop_pid},
    ) catch unreachable;
    if (std.mem.indexOf(u8, log, timed_out) == null) errExit(
        "vow didn't log that the scan of sop's main thread timed out",
        .{},
    );
    const line = logLine(log, "the scan waits in ") orelse
        errExit("vow didn't log where its scan waits", .{});
    if (std.mem.indexOf(u8, line, "the scan waits in request_wait_answer") == null) errExit(
        "vow logged '{s}' for a scan held in a FUSE read",
        .{line},
    );
    if (std.mem.indexOf(u8, log, "the scan of sop didn't exit within") == null) errExit(
        "vow didn't log giving up on reaping its killed scan",
        .{},
    );
    var after: Resources = .{};
    after.read();
    after.expectSame(&before, control.layer.?);

    server.answerHeldRead();
    deadline.waitFor("vow's scan to exit once its read was answered");
    awaitChildren();
}

fn startGpu(gpu: *vow.Gpu, environ: std.process.Environ) void {
    {
        var err: vow.InitError = undefined;
        gpu.* = vow.Gpu.init(&err, .{
            .environ = environ,
            .display = .headless,
            .sop_stderr = .{ .fd = sop_log.fd() },
            .sop_log_level = .info,
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.LoadVulkanError = undefined;
        // NVIDIA's kernel driver tearing down the sop left in its FUSE read,
        // or another test's killed sop, holds up vkCreateInstance: a sop
        // held there waited in os_acquire_rwlock_write (12-09)
        gpu.loadVulkan(&err, .{ .millis = 60_000 }) catch
            errExit("vow error: {f}", .{err});
    }
    control.accept();
}

/// Starts createDevice, for the layer command sent before to hold.
fn awaitHang(gpu: *vow.Gpu) void {
    const index = devices.pickAny(gpu).index;
    // while sop returns from the last call, a 0 ms call times out unsent
    deadline.waitFor("sop to return to its main loop");
    while (gpu.impl.shared.status.owner.load(.acquire) != .idle) {
        const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
            .SUCCESS, .INTR => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = 0 })) {
            errExit("createDevice succeeded with vkCreateDevice held", .{});
        } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{&err});
    }
    deadline.waitFor("sop to hold vkCreateDevice");
    control.awaitAnswer(.hung, "vkCreateDevice");
}

/// The line of log that starts with start.
fn logLine(log: []const u8, start: []const u8) ?[]const u8 {
    const index = std.mem.indexOf(u8, log, start) orelse return null;
    return log[index..std.mem.indexOfScalarPos(u8, log, index, '\n').?];
}

var control: layer_control.Control = undefined;
var server: fuse.Fuse = undefined;
/// Set while the file system is mounted, for errExit to unmount it.
var mounted: ?struct { environ: std.process.Environ } = null;
var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;

/// The app's fds and file mappings, where vow's memfds and dma-bufs show.
const Resources = struct {
    fds: [64]Fd = undefined,
    fd_count: usize = 0,
    mappings: [16 * 1024]u8 = undefined,
    mappings_size: usize = 0,

    const Fd = struct { fd: std.os.linux.fd_t, target: [128]u8, target_size: usize };

    fn read(resources: *Resources) void {
        const dir = switch (linux.open(.cwd, "/proc/self/fd", .{ .DIRECTORY = true }, 0)) {
            .fd => |fd| fd,
            .errno => |e| errExit("open of /proc/self/fd failed, errno {d}", .{@backingInt(e)}),
        };
        defer linux.close(.ignore_flush_error, dir);
        var buffer: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) =
            undefined;
        var entries: linux.DirIterator = .{ .fd = dir, .buf = &buffer };
        while (true) switch (entries.next()) {
            .entry => |entry| {
                const fd = std.fmt.parseInt(std.os.linux.fd_t, entry.name, 10) catch
                    errExit("/proc/self/fd has '{s}'", .{entry.name});
                if (fd == dir) continue;
                if (resources.fd_count == resources.fds.len) errExit("over {d} fds", .{
                    resources.fds.len,
                });
                const item = &resources.fds[resources.fd_count];
                item.fd = fd;
                item.target_size = switch (linux.readlink(
                    .fromFd(dir),
                    entry.name,
                    &item.target,
                )) {
                    .target => |target| target.len,
                    .errno => |e| errExit("readlink of fd {d} failed, errno {d}", .{
                        fd,
                        @backingInt(e),
                    }),
                };
                resources.fd_count += 1;
            },
            .end => break,
            .errno => |e| errExit("getdents64 of /proc/self/fd failed, errno {d}", .{
                @backingInt(e),
            }),
        };

        const maps = switch (linux.open(.cwd, "/proc/self/maps", .{}, 0)) {
            .fd => |fd| fd,
            .errno => |e| errExit("open of /proc/self/maps failed, errno {d}", .{@backingInt(e)}),
        };
        defer linux.close(.ignore_flush_error, maps);
        var maps_buffer: [64 * 1024]u8 = undefined;
        const text = switch (linux.readAll(maps, &maps_buffer)) {
            .full => errExit("/proc/self/maps is over {d} bytes", .{maps_buffer.len}),
            .eof => |size| maps_buffer[0..size],
            .fail => |fail| errExit("read of /proc/self/maps failed, errno {d}", .{
                @backingInt(fail.errno),
            }),
        };
        // "start-end perms offset dev inode path"; heap, stack and anonymous
        // mappings come and go with the test's own allocations
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            for (0..5) |_| _ = fields.next();
            const mapped = fields.rest();
            if (mapped.len == 0 or mapped[0] == '[') continue;
            const end = resources.mappings_size + line.len + 1;
            if (end > resources.mappings.len) errExit("the file mappings are over {d} bytes", .{
                resources.mappings.len,
            });
            @memcpy(resources.mappings[resources.mappings_size..][0..line.len], line);
            resources.mappings[end - 1] = '\n';
            resources.mappings_size = end;
        }
    }

    /// layer: the test's connection to sop's layer, which came after before.
    fn expectSame(
        after: *const Resources,
        before: *const Resources,
        layer: std.os.linux.fd_t,
    ) void {
        var leaked = false;
        for (after.fds[0..after.fd_count]) |*fd| {
            if (fd.fd == layer) continue;
            const kept = for (before.fds[0..before.fd_count]) |*old| {
                if (old.fd == fd.fd and std.mem.eql(
                    u8,
                    old.target[0..old.target_size],
                    fd.target[0..fd.target_size],
                )) break true;
            } else false;
            if (!kept) {
                std.log.err("fd {d} ({s}) is open after Gpu.deinit", .{
                    fd.fd,
                    fd.target[0..fd.target_size],
                });
                leaked = true;
            }
        }
        const before_mappings = before.mappings[0..before.mappings_size];
        const after_mappings = after.mappings[0..after.mappings_size];
        if (!std.mem.eql(u8, before_mappings, after_mappings)) {
            std.log.err("the file mappings before Gpu.init:\n{s}after Gpu.deinit:\n{s}", .{
                before_mappings,
                after_mappings,
            });
            leaked = true;
        }
        if (leaked) errExit("Gpu.deinit left vow's resources in the app", .{});
    }
};

/// Waits for every child the test has, which vow left unreaped, each killed
/// by SIGKILL. It passes __WALL, for vow's scan, which sends no exit signal.
fn awaitChildren() void {
    var info: std.os.linux.siginfo_t = undefined;
    while (true) {
        const all = 0x40000000; // __WALL
        const rc = std.os.linux.waitid(.ALL, 0, &info, std.os.linux.W.EXITED | all, null);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .CHILD => return,
            else => |e| errExit("waitid failed, errno {d}", .{@backingInt(e)}),
        }
        const code: std.os.linux.CLD = @fromBackingInt(info.code);
        const status = info.fields.common.second.sigchld.status;
        if (code != .KILLED or status != @backingInt(std.os.linux.SIG.KILL)) errExit(
            "child {d} exited with code {d}, status {d}, not by SIGKILL",
            .{ info.fields.common.first.piduid.pid, info.code, status },
        );
    }
}

pub const std_options: std.Options = .{ .logFn = vow_log.logFn };

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &cleanUp);
}

/// Before the test exits on an error.
fn cleanUp() void {
    printLogs();
    // a read still held keeps sop or vow's scan from exiting
    if (mounted) |m| {
        mounted = null;
        server.answerAllReads();
        server.unmount(m.environ);
    }
}

/// sop's log, then vow's.
fn printLogs() void {
    sop_log.print();
    std.debug.print("{s}", .{vow_log.text()});
    sop_log.printLayerExits();
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
const sop_log = @import("sop_log");
const layer_control = @import("layer_control");
const fuse = @import("fuse");
const vow_log = @import("vow_log");
const devices = @import("devices").Devices(vow, &cleanUp);
