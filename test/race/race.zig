//! Races between sop and vow, each forced through ptrace, which stops sop where
//! the race needs it without changing sop.
//!
//! An empty frame eventfd pass: vow submits a second window's frame after sop
//! read the eventfd for the first's, so sop takes both, and the second wake
//! finds no frame. vow claims sop during that pass, and sop's returned has to
//! name the pass.
//!
//! A torn read of sop's operation: vow claims sop between sop's store of an
//! operation's start time and its store of the operation, so vow reads the
//! last operation with the next one's time. The next operation hangs in the
//! driver, and vow's timeout has to name it, with its timeout.
//!
//! The test is both windows' Wayland compositor, over a socketpair, so it
//! needs no display server.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { first, second },
}, .{
    .application_name = "race",
    .application_version = 0,
    .windows = .{
        .first = .{ .max_passes = 1, .max_draws = 0 },
        .second = .{ .max_passes = 1, .max_draws = 0 },
    },
});

pub const std_options: std.Options = .{ .logFn = logFn };

const width = 64;
const height = 48;
const surfaces: [2]u32 = .{ 3, 4 };
const buffers: [2][2]u32 = .{ .{ 5, 6 }, .{ 7, 8 } };
/// The second race's: longer than sop's stop, so vow's claim sees sop go on.
const first_frame_timeout_ms = 1000;
/// Different from the first's, so the timeout names which one ran out.
const second_frame_timeout_ms = 300;

/// Beside the other tests, which create devices too, NVIDIA's vkCreateDevice
/// can take longer than vow's default.
const device_timeout_ms = 60_000;

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const layer_dir = args.next() orelse errExit("missing the test layer's directory", .{});
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    deadline.start(.{ .on_expire = printSopLog });
    const sockets = switch (linux.socketpair(.stream, .{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
    };
    const compositor = sockets[0];
    defer linux.close(.socket, compositor);
    defer linux.close(.socket, sockets[1]);

    createSopLog();
    var control: layer_control.Control = .listen(printSopLog);
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = control.environ(init.environ, layer_dir),
            .display = .{ .wayland = .{ .socket = sockets[1], .main_device = null } },
            .sop_stderr = .{ .fd = sop_log },
            .sop_log_level = .info,
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err, .{ .timeout = .{ .millis = device_timeout_ms } }) catch
            errExit("vow error: {f}", .{err});
    }
    control.accept();
    createDevice(&gpu);
    inline for ([_]vow.WindowId{ .first, .second }) |id| {
        const index = @backingInt(id);
        {
            var err: vow.AttachWindowError = undefined;
            gpu.attachWindow(&err, id, .{
                .width = width,
                .height = height,
                .handle = .{ .wayland = surfaces[index] },
            }, .{}) catch errExit("vow error: {f}", .{err});
        }
        {
            var err: vow.NewWindowImagesError = undefined;
            _ = (gpu.newWindowImages(&err, id, .{}) catch errExit("vow error: {f}", .{err})) orelse
                errExit("no images for window {t}", .{id});
        }
        {
            var err: vow.SetWindowBuffersError = undefined;
            gpu.setWindowBuffers(&err, id, .{ .ids = &buffers[index], .explicit_sync = null }, .{}) catch
                errExit("vow error: {f}", .{err});
        }
        if (!gpu.windowReady(id)) errExit("window {t} isn't ready for a frame", .{id});
        const frame = gpu.beginFrame(id);
        frame.pass(.{ 0, 0, 1, 1 });
        // the compositor keeps both buffers, so sop leaves the next frame
        // pending, with no GPU work to finish
        for (buffers[index]) |buffer| {
            gpu.submit(id, .{});
            deadline.waitFor("a frame before the races");
            expectFrame(&gpu, compositor, id, buffer);
        }
    }

    // an empty frame eventfd pass
    var tracee: Tracee = .seize(gpu.impl.sop_pid);
    gpu.submit(.first, .{});
    deadline.waitFor("sop to read the frame eventfd for the first window's frame");
    tracee.runTo(.exit, .frame_eventfd_read);
    gpu.submit(.second, .{});
    deadline.waitFor("sop to read the frame eventfd again, with both frames taken");
    tracee.runTo(.entry, .frame_eventfd_read);
    const owner = gpu.impl.shared.status.owner.load(.acquire);
    if (owner != .operating) errExit("sop is {t}, reading the frame eventfd", .{owner});
    {
        var claim: Claim = .{ .gpu = &gpu };
        const thread = claim.start();
        awaitClaim(&gpu, "vow to claim sop in the empty frame eventfd pass");
        tracee.detach();
        thread.join();
        if (claim.result) |message| errExit("vow error: {f}", .{&message});
    }
    // the frames sop left pending draw into the buffers the compositor gives
    // back
    for ([_]vow.WindowId{ .first, .second }) |id| {
        gpu.releaseWindowBuffer(id, 0);
        deadline.waitFor("a pending frame, once its buffer was released");
        expectFrame(&gpu, compositor, id, buffers[@backingInt(id)][0]);
    }

    // a torn read of sop's operation: the first window's frame stays pending,
    // and the second's draws, into a buffer the compositor gave back, until
    // its submit hangs
    gpu.releaseWindowBuffer(.second, 1);
    control.hangNext("vkQueueSubmit", .{});
    tracee = .seize(gpu.impl.sop_pid);
    gpu.submit(.first, .{ .timeout = .{ .millis = first_frame_timeout_ms } });
    gpu.submit(.second, .{ .timeout = .{ .millis = second_frame_timeout_ms } });
    deadline.waitFor("sop to read the frame eventfd for both frames");
    tracee.runTo(.exit, .frame_eventfd_read);
    deadline.waitFor("sop to store the second frame's start before the operation");
    const first: proto.Operation = .{ .kind = .take_frame, .index = 0 };
    const first_since_ns = while (true) {
        tracee.singleStep();
        if (gpu.impl.shared.status.operation.load(.acquire) == first) {
            break gpu.impl.shared.status.operation_since_ns.load(.monotonic);
        }
    };
    const status = gpu.impl.shared.status;
    while (status.operation_since_ns.load(.monotonic) == first_since_ns) tracee.singleStep();
    if (gpu.impl.shared.status.operation.load(.acquire) != first) errExit(
        "sop is {f}, between storing the next operation's start and the operation",
        .{gpu.impl.shared.status.operation.load(.acquire)},
    );
    {
        var claim: Claim = .{ .gpu = &gpu };
        const thread = claim.start();
        awaitClaim(&gpu, "vow to claim sop between its two stores");
        tracee.detach();
        control.awaitAnswer(.hung, "vkQueueSubmit");
        deadline.waitFor("vow's timeout of the second window's frame");
        thread.join();
        const message = claim.result orelse
            errExit("allocDeviceList succeeded with sop hung in a frame", .{});
        const timed_out = switch (message) {
            .sop_timed_out => |timed_out| timed_out,
            else => errExit("vow error: {f}", .{&message}),
        };
        const second: proto.Operation = .{ .kind = .take_frame, .index = 1 };
        if (timed_out.operation != second or timed_out.ms != second_frame_timeout_ms) errExit(
            "vow timed out sop {f} after {d} ms, not {f} after {d} ms",
            .{ timed_out.operation, timed_out.ms, second, second_frame_timeout_ms },
        );
    }
    gpu.deinit(.{ .timeout = .{ .millis = 200 } });
}

/// A request from another thread, which claims sop while the test holds sop
/// in an operation.
const Claim = struct {
    gpu: *vow.Gpu,
    /// The error, if the request failed.
    result: ?proto.ErrorMessage = null,

    fn start(claim: *Claim) std.Thread {
        return std.Thread.spawn(.{}, run, .{claim}) catch |e|
            errExit("spawn of the thread that claims sop failed with {t}", .{e});
    }

    fn run(claim: *Claim) void {
        const count = blk: {
            var err: vow.AllocDeviceListError = undefined;
            break :blk claim.gpu.allocDeviceList(&err, .{}) catch {
                claim.result = err.message;
                return;
            };
        };
        for (0..count) |_| {
            var read_err: vow.ReadDeviceError = undefined;
            _ = claim.gpu.readDevice(&read_err, .{}) catch {
                claim.result = read_err.message;
                return;
            };
        }
        {
            var dealloc_err: vow.DeallocDeviceListError = undefined;
            claim.gpu.deallocDeviceList(&dealloc_err, .{}) catch {
                claim.result = dealloc_err.message;
            };
        }
    }
};

/// Waits for vow to mark sop's operation for a return, so vow is claiming it.
fn awaitClaim(gpu: *const vow.Gpu, what: [*:0]const u8) void {
    deadline.waitFor(what);
    while (true) switch (gpu.impl.shared.status.owner.load(.acquire)) {
        .operating => {
            const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
            switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
                .SUCCESS, .INTR => {},
                else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
            }
        },
        .operating_return_wanted => return,
        else => |owner| errExit("sop is {t}, which the test held operating", .{owner}),
    };
}

/// sop's main thread, traced. Its other threads are the driver's, and run on.
const Tracee = struct {
    pid: std.os.linux.pid_t,
    /// The syscall sop entered, from its entry stop, which its exit stop
    /// doesn't repeat.
    entered: ?Entry = null,

    const Entry = struct {
        nr: u64,
        fd: u64,

        fn is(entry: Entry, syscall: Syscall) bool {
            return switch (syscall) {
                .frame_eventfd_read => entry.nr == @backingInt(std.os.linux.SYS.read) and
                    entry.fd == proto.fds.frame_eventfd,
                // its restart, after the stop that seize interrupted it with,
                // can be restart_syscall
                .poll => entry.nr == @backingInt(poll_syscall) or
                    entry.nr == @backingInt(std.os.linux.SYS.restart_syscall),
            };
        }
    };

    const Syscall = enum {
        frame_eventfd_read,
        /// sop's main loop's, so sop finished any pass it was in.
        poll,
    };

    const poll_syscall: std.os.linux.SYS = if (@hasField(std.os.linux.SYS, "poll"))
        .poll
    else
        .ppoll;

    /// Stops sop at its main loop's poll.
    fn seize(pid: std.os.linux.pid_t) Tracee {
        ptrace("PTRACE_SEIZE", std.os.linux.PTRACE.SEIZE, pid, std.os.linux.PTRACE.O.TRACESYSGOOD);
        ptrace("PTRACE_INTERRUPT", std.os.linux.PTRACE.INTERRUPT, pid, 0);
        var tracee: Tracee = .{ .pid = pid };
        const status = tracee.awaitStop();
        if (status >> 16 != std.os.linux.PTRACE.EVENT.STOP) {
            errExit("sop stopped with status 0x{x}, not PTRACE_INTERRUPT's", .{status});
        }
        tracee.runTo(.entry, .poll);
        return tracee;
    }

    /// Runs sop to the syscall, stopped at its entry or exit.
    fn runTo(tracee: *Tracee, stop: enum { entry, exit }, syscall: Syscall) void {
        while (true) {
            ptrace("PTRACE_SYSCALL", std.os.linux.PTRACE.SYSCALL, tracee.pid, 0);
            const status = tracee.awaitStop();
            const syscall_stop = @backingInt(std.os.linux.SIG.TRAP) | 0x80;
            if (status >> 8 & 0xff != syscall_stop) {
                errExit("sop stopped with status 0x{x}, not at a syscall", .{status});
            }
            var info: SyscallInfo = undefined;
            ptrace(
                "PTRACE_GET_SYSCALL_INFO",
                std.os.linux.PTRACE.GET_SYSCALL_INFO,
                tracee.pid,
                @intFromPtr(&info),
            );
            const reached = switch (info.op) {
                .entry => blk: {
                    const entry: Entry = .{
                        .nr = info.data.entry.nr,
                        .fd = info.data.entry.args[0],
                    };
                    tracee.entered = entry;
                    break :blk stop == .entry and entry.is(syscall);
                },
                .exit => blk: {
                    // the first stop can be the exit of the syscall seize
                    // interrupted
                    const entry = tracee.entered orelse break :blk false;
                    tracee.entered = null;
                    break :blk stop == .exit and entry.is(syscall);
                },
                else => |op| errExit("PTRACE_GET_SYSCALL_INFO gave op {d}", .{@backingInt(op)}),
            };
            if (reached) return;
        }
    }

    fn singleStep(tracee: *Tracee) void {
        tracee.entered = null;
        ptrace("PTRACE_SINGLESTEP", std.os.linux.PTRACE.SINGLESTEP, tracee.pid, 0);
        const status = tracee.awaitStop();
        if (status >> 8 != @backingInt(std.os.linux.SIG.TRAP)) {
            errExit("sop stopped with status 0x{x}, not after a step", .{status});
        }
    }

    /// Lets sop run on, untraced.
    fn detach(tracee: *const Tracee) void {
        ptrace("PTRACE_DETACH", std.os.linux.PTRACE.DETACH, tracee.pid, 0);
    }

    fn awaitStop(tracee: *const Tracee) u32 {
        var signed_status: i32 = undefined;
        switch (std.os.linux.errno(std.os.linux.waitpid(tracee.pid, &signed_status, 0))) {
            .SUCCESS => {},
            else => |e| errExit("waitpid on traced sop failed, errno {d}", .{@backingInt(e)}),
        }
        const status: u32 = @bitCast(signed_status);
        if (status & 0xff != 0x7f) errExit("traced sop ended with status 0x{x}", .{status});
        return status;
    }

    fn ptrace(name: []const u8, request: u32, pid: std.os.linux.pid_t, data: usize) void {
        const addr: usize = if (request == std.os.linux.PTRACE.GET_SYSCALL_INFO)
            @sizeOf(SyscallInfo)
        else
            0;
        switch (std.os.linux.errno(std.os.linux.ptrace(request, pid, addr, data, 0))) {
            .SUCCESS => {},
            else => |e| errExit("{s} of sop failed, errno {d}", .{ name, @backingInt(e) }),
        }
    }

    /// The kernel's struct ptrace_syscall_info.
    const SyscallInfo = extern struct {
        op: enum(u8) { none, entry, exit, seccomp, _ },
        pad: [3]u8,
        arch: u32,
        instruction_pointer: u64,
        stack_pointer: u64,
        data: extern union {
            entry: extern struct { nr: u64, args: [6]u64 },
            exit: extern struct { rval: i64, is_error: u8 },
            seccomp: extern struct { nr: u64, args: [6]u64, ret_data: u32 },
        },
    };
};

/// sop's frame for the window on the compositor's end, then the window's
/// frame done.
fn expectFrame(
    gpu: *vow.Gpu,
    compositor: std.os.linux.fd_t,
    id: vow.WindowId,
    buffer: u32,
) void {
    var actual: [13]u32 = undefined;
    const bytes = std.mem.asBytes(&actual);
    var received_size: usize = 0;
    while (received_size < bytes.len) {
        received_size += switch (linux.recv(compositor, bytes[received_size..], 0)) {
            .size => |received| if (received == 0)
                errExit("sop's end of the Wayland socket closed", .{})
            else
                received,
            .errno => |e| errExit("recv failed, errno {d}", .{@backingInt(e)}),
        };
    }
    const surface = surfaces[@backingInt(id)];
    const expected = [13]u32{
        surface, 20 << 16 | 1, buffer, 0, 0, // attach at 0,0
        surface, 24 << 16 | 2, 0, 0, width, height, // damage of all of it
        surface, 8 << 16 | 6, // commit
    };
    if (!std.mem.eql(u32, &actual, &expected)) errExit(
        "sop sent {any}, not attach, damage and commit {any}",
        .{ actual, expected },
    );
    if (!gpu.frameRendered(id)) errExit("window {t}'s frame was committed but not rendered", .{id});
    gpu.frameShown(id);
}

fn createDevice(gpu: *vow.Gpu) void {
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{&err});
    };
    var best: ?struct { index: u32, rank: u2 } = null;
    for (0..device_count) |index| {
        const device = blk: {
            var err: vow.ReadDeviceError = undefined;
            break :blk gpu.readDevice(&err, .{}) catch errExit("vow error: {f}", .{err});
        };
        if (device.missing != .nothing) continue;
        const rank: u2 = switch (device.type) {
            .discrete_gpu => 3,
            .integrated_gpu => 2,
            else => 1,
        };
        if (best == null or rank > best.?.rank) best = .{ .index = @intCast(index), .rank = rank };
    }
    const picked = best orelse errExit("vow found no GPU it can use", .{});
    var attempt: u8 = 1;
    while (true) : (attempt += 1) {
        {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(&err, picked.index, &.{}, .{
                .timeout = .{ .millis = device_timeout_ms },
            }) catch {
                // NVIDIA's vkCreateDevice sometimes fails with device_lost
                if (err.kind == .device_lost and attempt < 3) continue;
                errExit("vow error: {f}", .{&err});
            };
        }
        break;
    }
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
}

var vow_log: [64 * 1024]u8 = undefined;
var vow_log_size: usize = 0;

/// Keeps vow's log, which errExit prints.
fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (scope != .vow) return std.log.defaultLog(level, scope, format, args);
    const line = std.fmt.bufPrint(vow_log[vow_log_size..], format ++ "\n", args) catch
        std.debug.panic("vow's log is over {d} bytes", .{vow_log.len});
    vow_log_size += line.len;
}

/// sop's stderr, which errExit prints, so a test that passes prints nothing
/// and its run step can cache.
var sop_log: std.os.linux.fd_t = -1;

fn createSopLog() void {
    sop_log = switch (linux.memfdCreate("sop log", .{})) {
        .fd => |memfd| memfd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    if (sop_log != -1) printSopLog();
    std.debug.print("vow's log:\n{s}", .{vow_log[0..vow_log_size]});
    std.log.err(format, args);
    std.process.exit(1);
}

fn printSopLog() void {
    var buffer: [4096]u8 = undefined;
    var offset: u63 = 0;
    while (true) {
        const size = switch (linux.preadAll(sop_log, &buffer, offset)) {
            .full => buffer.len,
            .eof => |size| size,
            .fail => |fail| {
                std.log.err("read of sop's log failed, errno {d}", .{@backingInt(fail.errno)});
                return;
            },
        };
        std.debug.print("{s}", .{buffer[0..size]});
        if (size < buffer.len) return;
        offset += buffer.len;
    }
}

const std = @import("std");
const deadline = @import("deadline");
const layer_control = @import("layer_control");
const linux = @import("linux");
const proto = @import("proto");
