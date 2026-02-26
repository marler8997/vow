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
//! A frame left pending at Gpu.deinit, with the compositor holding every
//! buffer, has sop log what it waits for.
//!
//! The test is both windows' Wayland compositor, over a socketpair, so it
//! needs no display server.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { first, second },
    .ImageId = enum { main },
}, .{
    .application_name = "race",
    .application_version = 0,
    .windows = .{
        .first = .{ .max_passes = 1, .max_draws = 0 },
        .second = .{ .max_passes = 1, .max_draws = 0 },
    },
    .window_buffering = .double_buffered,
    .images = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
});

pub const std_options: std.Options = .{ .logFn = vow_log.logFn };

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

const vk_error_invalid_external_handle = -1000072003;

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const layer_dir = args.next() orelse errExit("missing the test layer's directory", .{});
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    const tracer_sockets = switch (linux.socketpair(.seqpacket, .{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
    };
    switch (linux.fork()) {
        .child => {
            linux.close(.socket, tracer_sockets[0]);
            tracer_socket = tracer_sockets[1];
        },
        .parent => |app_pid| {
            linux.close(.socket, tracer_sockets[1]);
            trace(tracer_sockets[0], app_pid);
        },
        .parent_errno => |e| errExit("fork failed, errno {d}", .{@backingInt(e)}),
    }
    // twice the longest call's timeout, so the call's own, which names sop's
    // step, ends a hang first
    deadline.start(.{
        .seconds = 2 * device_timeout_ms / std.time.ms_per_s,
        .on_expire = printLogs,
    });
    const sockets = switch (linux.socketpair(.stream, .{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
    };
    const compositor = sockets[0];
    defer linux.close(.socket, compositor);
    defer linux.close(.socket, sockets[1]);

    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    checkClaimAfterReply(init.environ, &sop_read_buffer, &sop_write_buffer);
    checkReplyCutShort(init.environ, &sop_read_buffer, &sop_write_buffer);
    var control: layer_control.Control = .listen(sop_log.print);
    checkFdsReplyCutShort(
        control.environ(init.environ, layer_dir),
        &control,
        &sop_read_buffer,
        &sop_write_buffer,
    );
    checkPendingAtHangUp(init.environ, &sop_read_buffer, &sop_write_buffer);
    var gpu = while (true) {
        var started = blk: {
            var err: vow.InitError = undefined;
            break :blk vow.Gpu.init(&err, .{
                .environ = control.environ(init.environ, layer_dir),
                .display = .{ .wayland = .{ .socket = sockets[1], .main_device = null } },
                .sop_stderr = .{ .fd = sop_log.fd() },
                .sop_log_level = .info,
                .sop_read_buffer = &sop_read_buffer,
                .sop_write_buffer = &sop_write_buffer,
            }) catch errExit("vow error: {f}", .{err});
        };
        {
            var err: vow.LoadVulkanError = undefined;
            started.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch
                errExit("vow error: {f}", .{err});
        }
        control.accept();
        devices.pickAndCreate(&started, device_timeout_ms) catch continue;
        break started;
    };
    inline for ([_]vow.WindowId{ .first, .second }) |id| {
        const index = @backingInt(id);
        {
            var err: vow.AttachWindowError = undefined;
            gpu.attachWindow(&err, id, .{
                .width = width,
                .height = height,
                .handle = .{ .wayland = surfaces[index] },
            }, .default) catch errExit("vow error: {f}", .{err});
        }
        {
            var err: vow.NewWindowImagesError = undefined;
            _ = (gpu.newWindowImages(&err, id, .default) catch errExit("vow error: {f}", .{err})) orelse
                errExit("no images for window {t}", .{id});
        }
        {
            var err: vow.SetWindowBuffersError = undefined;
            gpu.setWindowBuffers(&err, id, .{ .ids = &buffers[index], .explicit_sync = null }, .default) catch
                errExit("vow error: {f}", .{err});
        }
        if (!gpu.windowReady(id)) errExit("window {t} isn't ready for a frame", .{id});
        const frame = gpu.beginFrame(id);
        frame.pass(.{ .clear = .{ 0, 0, 1, 1 } });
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
    gpu.submit(.first, .{ .frame_timeout = .{ .millis = first_frame_timeout_ms } });
    gpu.submit(.second, .{ .frame_timeout = .{ .millis = second_frame_timeout_ms } });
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
    gpu.deinit(.{ .millis = 200 });
}

/// With sop held between a request's reply and its return to its main loop,
/// the next call's claim has to time out at that call's timeout, not the
/// request's.
fn checkClaimAfterReply(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = startHeadless(environ, sop_read_buffer, sop_write_buffer);
    var tracee: Tracee = .seize(gpu.impl.sop_pid);
    // on another thread, since vow waits for the ack with no timeout
    var load: Load = .{ .gpu = &gpu, .timeout = .default };
    const thread = std.Thread.spawn(.{}, Load.run, .{&load}) catch |e|
        errExit("spawn of the thread that loads Vulkan failed with {t}", .{e});
    deadline.waitFor("sop to ack loadVulkan");
    tracee.runTo(.exit, .socket_write);
    deadline.waitFor("sop to reply to loadVulkan");
    tracee.runTo(.exit, .socket_write);
    thread.join();
    if (load.result) |message| errExit("vow error: {f}", .{&message});
    const timeout_ms = 300;
    {
        var err: vow.AllocDeviceListError = undefined;
        if (gpu.allocDeviceList(&err, .{ .millis = timeout_ms })) |_| {
            errExit("allocDeviceList succeeded with sop held in loadVulkan", .{});
        } else |_| {}
        const timed_out = switch (err.message) {
            .sop_timed_out => |timed_out| timed_out,
            else => errExit("vow error: {f}", .{&err}),
        };
        const load_vulkan: proto.Operation = .{
            .kind = .request,
            .index = @backingInt(proto.RequestTag.load_vulkan),
        };
        if (timed_out.operation != load_vulkan or
            timed_out.ms != timeout_ms or
            timed_out.wait != .return_for_request) errExit(
            "vow timed out sop {f} after {d} ms waiting for {t}, not {f} after {d} ms " ++
                "waiting for return_for_request",
            .{ timed_out.operation, timed_out.ms, timed_out.wait, load_vulkan, timeout_ms },
        );
    }
    tracee.detach();
    const count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceListResume(&err, .default) catch
            errExit("vow error: {f}", .{err});
    };
    for (0..count) |_| {
        var err: vow.ReadDeviceError = undefined;
        _ = gpu.readDevice(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    gpu.deinit(.default);
}

/// With sop held between a reply's header and the rest of it, a Resume has to
/// time out waiting for the rest, at its own timeout, and the next Resume has
/// to take the whole reply.
fn checkReplyCutShort(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = startHeadless(environ, sop_read_buffer, sop_write_buffer);
    var tracee: Tracee = .seize(gpu.impl.sop_pid);
    // on another thread, since vow waits for the ack with no timeout
    var load: Load = .{ .gpu = &gpu, .timeout = .{ .millis = 0 } };
    const thread = std.Thread.spawn(.{}, Load.run, .{&load}) catch |e|
        errExit("spawn of the thread that loads Vulkan failed with {t}", .{e});
    deadline.waitFor("sop to ack loadVulkan");
    tracee.runTo(.exit, .socket_write);
    thread.join();
    const reply_wait = switch (load.result orelse
        errExit("loadVulkan succeeded at 0 ms with sop held at its ack", .{})) {
        .sop_timed_out => |timed_out| timed_out.wait,
        else => |message| errExit("vow error: {f}", .{&message}),
    };
    if (reply_wait != .reply) errExit(
        "loadVulkan at 0 ms timed out waiting for {t}",
        .{reply_wait},
    );
    deadline.waitFor("sop to reply to loadVulkan");
    tracee.runTo(.entry, .socket_write);
    tracee.sendFirstByteOnly();
    deadline.waitFor("sop to send the reply's header");
    tracee.runTo(.exit, .socket_write);
    deadline.waitFor("sop to start sending the rest of the reply");
    tracee.runTo(.entry, .socket_write);
    const timeout_ms = 300;
    {
        var err: vow.LoadVulkanError = undefined;
        if (gpu.loadVulkanResume(&err, .{ .millis = timeout_ms })) |_| {
            errExit("loadVulkanResume succeeded with the rest of the reply held", .{});
        } else |_| {}
        const timed_out = switch (err.message) {
            .sop_timed_out => |timed_out| timed_out,
            else => errExit("vow error: {f}", .{&err}),
        };
        if (timed_out.ms != timeout_ms or timed_out.wait != .rest_of_message) errExit(
            "vow timed out after {d} ms waiting for {t}, not after {d} ms waiting for " ++
                "rest_of_message",
            .{ timed_out.ms, timed_out.wait, timeout_ms },
        );
    }
    tracee.detach();
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkanResume(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    gpu.deinit(.default);
}

/// sop sends a reply that carries fds in one sendmsg, and exits if the send
/// is short. The test cuts createImage's reply to its header, which carries
/// the pixels' fd. vow then has to report sop_exited and close the fd. The
/// layer fails sop's memfd import, so sop exports the pixels. The layer also
/// makes the export a pipe, so the test runs on any driver.
fn checkFdsReplyCutShort(
    environ: std.process.Environ,
    control: *layer_control.Control,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = while (true) {
        var started = startHeadless(environ, sop_read_buffer, sop_write_buffer);
        {
            var err: vow.LoadVulkanError = undefined;
            started.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch
                errExit("vow error: {f}", .{err});
        }
        control.accept();
        control.failNextHostImport(vk_error_invalid_external_handle);
        devices.pickAndCreate(&started, device_timeout_ms) catch continue;
        break started;
    };
    if (gpu.impl.state.created.host_memory != .dma_buf) errExit(
        "sop imports memfds with the import failed",
        .{},
    );
    control.unmappableNextExport();
    awaitSopIdle(&gpu);
    const before: Fds = .take();
    var tracee: Tracee = .seize(gpu.impl.sop_pid);
    // on another thread, since vow waits for the ack with no timeout
    var create: CreateImage = .{ .gpu = &gpu };
    const thread = std.Thread.spawn(.{}, CreateImage.run, .{&create}) catch |e|
        errExit("spawn of the thread that creates the image failed with {t}", .{e});
    deadline.waitFor("sop to ack createImage");
    tracee.runTo(.exit, .socket_write);
    deadline.waitFor("sop to reply to createImage");
    tracee.runTo(.entry, .socket_write);
    tracee.sendFirstByteOnly();
    tracee.detach();
    deadline.waitFor("createImage with its reply cut short");
    thread.join();
    const message = create.result orelse
        errExit("createImage succeeded with its reply cut short", .{});
    if (message != .sop_exited) errExit("vow error: {f}", .{&message});
    const after: Fds = .take();
    for (after.list()) |fd| if (std.mem.indexOfScalar(i32, before.list(), fd) == null) errExit(
        "vow left fd {d} open after sop exited mid-reply",
        .{fd},
    );
    var log_buffer: [64 * 1024]u8 = undefined;
    const log = switch (linux.preadAll(sop_log.fd(), &log_buffer, 0)) {
        .full => &log_buffer,
        .eof => |size| log_buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{@backingInt(fail.errno)}),
    };
    const expected = "sent 1 of the ";
    if (std.mem.indexOf(u8, log, expected) == null) errExit(
        "sop's log doesn't have '{s}', but this:\n{s}",
        .{ expected, log },
    );
    gpu.deinit(.default);
}

const CreateImage = struct {
    gpu: *vow.Gpu,
    /// The error, if createImage failed.
    result: ?proto.ErrorMessage = null,

    fn run(create: *CreateImage) void {
        var err: vow.CreateImageError = undefined;
        create.gpu.createImage(&err, .main, 4, 4, .default) catch {
            create.result = err.message;
        };
    }
};

/// The test's open fds, but the one that lists them.
const Fds = struct {
    fds: [256]i32,
    count: usize,

    fn take() Fds {
        var result: Fds = .{ .fds = undefined, .count = 0 };
        const dir = switch (linux.open(.cwd, "/proc/self/fd", .{ .DIRECTORY = true }, 0)) {
            .fd => |fd| fd,
            .errno => |e| errExit("open of /proc/self/fd failed, errno {d}", .{@backingInt(e)}),
        };
        var buffer: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) =
            undefined;
        var entries: linux.DirIterator = .{ .fd = dir, .buf = &buffer };
        while (true) switch (entries.next()) {
            .entry => |entry| {
                const fd = std.fmt.parseInt(i32, entry.name, 10) catch
                    errExit("/proc/self/fd has '{s}'", .{entry.name});
                if (fd == dir) continue;
                if (result.count == result.fds.len) errExit("the test has over {d} fds", .{
                    result.fds.len,
                });
                result.fds[result.count] = fd;
                result.count += 1;
            },
            .end => break,
            .errno => |e| errExit("getdents64 of /proc/self/fd failed, errno {d}", .{
                @backingInt(e),
            }),
        };
        linux.close(.ignore_flush_error, dir);
        return result;
    }

    fn list(fds: *const Fds) []const i32 {
        return fds.fds[0..fds.count];
    }
};

fn awaitSopIdle(gpu: *const vow.Gpu) void {
    deadline.waitFor("sop to reach its main loop");
    while (gpu.impl.shared.status.owner.load(.acquire) != .idle) {
        const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
            .SUCCESS, .INTR => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
}

fn checkPendingAtHangUp(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const sockets = switch (linux.socketpair(.stream, .{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
    };
    const compositor = sockets[0];
    defer linux.close(.socket, compositor);
    defer linux.close(.socket, sockets[1]);
    var gpu = while (true) {
        var started = blk: {
            var err: vow.InitError = undefined;
            break :blk vow.Gpu.init(&err, .{
                .environ = environ,
                .display = .{ .wayland = .{ .socket = sockets[1], .main_device = null } },
                .sop_stderr = .{ .fd = sop_log.fd() },
                .sop_log_level = .info,
                .sop_read_buffer = sop_read_buffer,
                .sop_write_buffer = sop_write_buffer,
            }) catch errExit("vow error: {f}", .{err});
        };
        {
            var err: vow.LoadVulkanError = undefined;
            started.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch
                errExit("vow error: {f}", .{err});
        }
        devices.pickAndCreate(&started, device_timeout_ms) catch continue;
        break started;
    };
    {
        var err: vow.AttachWindowError = undefined;
        gpu.attachWindow(&err, .first, .{
            .width = width,
            .height = height,
            .handle = .{ .wayland = surfaces[0] },
        }, .default) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.NewWindowImagesError = undefined;
        _ = (gpu.newWindowImages(&err, .first, .default) catch errExit("vow error: {f}", .{err})) orelse
            errExit("no images for window first", .{});
    }
    {
        var err: vow.SetWindowBuffersError = undefined;
        gpu.setWindowBuffers(&err, .first, .{ .ids = &buffers[0], .explicit_sync = null }, .default) catch
            errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginFrame(.first);
    frame.pass(.{ .clear = .{ 0, 0, 1, 1 } });
    for (buffers[0]) |buffer| {
        gpu.submit(.first, .{});
        deadline.waitFor("a frame before the pending one");
        expectFrame(&gpu, compositor, .first, buffer);
    }
    gpu.submit(.first, .{});
    deadline.waitFor("sop to take the frame it leaves pending");
    const submitted = &gpu.impl.shared.window_syncs[0].submitted;
    while (submitted.load(.acquire) == .set) {
        const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
            .SUCCESS, .INTR => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
    gpu.deinit(.default);
    var log_buffer: [64 * 1024]u8 = undefined;
    const sop_text = switch (linux.preadAll(sop_log.fd(), &log_buffer, 0)) {
        .full => &log_buffer,
        .eof => |size| log_buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{@backingInt(fail.errno)}),
    };
    const expected = "window first's frame never drew: the compositor never released a buffer";
    if (std.mem.indexOf(u8, sop_text, expected) == null) errExit(
        "sop didn't log its pending frame at Gpu.deinit",
        .{},
    );
}

/// A Gpu with no display, once sop reached its main loop.
fn startHeadless(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) vow.Gpu {
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = environ,
            .display = .headless,
            .sop_stderr = .{ .fd = sop_log.fd() },
            .sop_log_level = .info,
            .sop_read_buffer = sop_read_buffer,
            .sop_write_buffer = sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    awaitSopIdle(&gpu);
    return gpu;
}

const Load = struct {
    gpu: *vow.Gpu,
    timeout: vow.Timeout,
    /// The error, if loadVulkan failed.
    result: ?proto.ErrorMessage = null,

    fn run(load: *Load) void {
        var err: vow.LoadVulkanError = undefined;
        load.gpu.loadVulkan(&err, load.timeout) catch {
            load.result = err.message;
        };
    }
};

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
            break :blk claim.gpu.allocDeviceList(&err, .default) catch {
                claim.result = err.message;
                return;
            };
        };
        for (0..count) |_| {
            var read_err: vow.ReadDeviceError = undefined;
            _ = claim.gpu.readDevice(&read_err, .default) catch {
                claim.result = read_err.message;
                return;
            };
        }
        {
            var dealloc_err: vow.DeallocDeviceListError = undefined;
            claim.gpu.deallocDeviceList(&dealloc_err, .default) catch {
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

/// The socket to the tracer, the test's parent process. With Yama's
/// ptrace_scope 1, only an ancestor of sop can trace it. sop's parent can't
/// trace it either, since waitid reports sop's ptrace stops to its tracer,
/// and vow's check of whether sop exited would get them.
var tracer_socket: std.os.linux.fd_t = undefined;

const Command = union(enum) {
    seize: std.os.linux.pid_t,
    run_to: struct { stop: Traced.Stop, syscall: Traced.Syscall },
    single_step,
    detach,
    send_first_byte_only,
};

/// sop's main thread, traced by the tracer on this process's commands.
const Tracee = struct {
    /// Stops sop at its main loop's poll.
    fn seize(pid: std.os.linux.pid_t) Tracee {
        send(.{ .seize = pid });
        return .{};
    }

    /// Runs sop to the syscall, stopped at its entry or exit.
    fn runTo(_: *Tracee, stop: Traced.Stop, syscall: Traced.Syscall) void {
        send(.{ .run_to = .{ .stop = stop, .syscall = syscall } });
    }

    fn singleStep(_: *Tracee) void {
        send(.single_step);
    }

    /// Lets sop run on, untraced.
    fn detach(_: *const Tracee) void {
        send(.detach);
    }

    /// Has the sendmsg sop is entering send only its first byte, so sop sends
    /// the rest with another.
    fn sendFirstByteOnly(_: *const Tracee) void {
        send(.send_first_byte_only);
    }

    /// Sends the command, and waits for the tracer to finish it.
    fn send(command: Command) void {
        switch (linux.write(tracer_socket, std.mem.asBytes(&command))) {
            .size => |size| if (size != @sizeOf(Command)) errExit(
                "wrote {d} of a command's {d} bytes to the tracer",
                .{ size, @sizeOf(Command) },
            ),
            .errno => |e| errExit("write to the tracer failed, errno {d}", .{@backingInt(e)}),
        }
        var done: u8 = undefined;
        switch (linux.read(tracer_socket, std.mem.asBytes(&done))) {
            .size => |size| if (size == 0) errExit("the tracer exited", .{}),
            .errno => |e| errExit("read from the tracer failed, errno {d}", .{@backingInt(e)}),
        }
    }
};

/// The test's parent process. It runs the app's commands on sop, answering
/// each with a byte, then exits as the app did.
fn trace(socket: std.os.linux.fd_t, app_pid: std.os.linux.pid_t) noreturn {
    var traced: Traced = undefined;
    while (true) {
        var command: Command = undefined;
        switch (linux.read(socket, std.mem.asBytes(&command))) {
            .size => |size| if (size != @sizeOf(Command)) {
                if (size == 0) break;
                tracerExit("a command of {d} bytes", .{size});
            },
            .errno => |e| tracerExit("read of a command failed, errno {d}", .{@backingInt(e)}),
        }
        switch (command) {
            .seize => |pid| traced = .seize(pid),
            .run_to => |run_to| traced.runTo(run_to.stop, run_to.syscall),
            .single_step => traced.singleStep(),
            .detach => traced.detach(),
            .send_first_byte_only => traced.sendFirstByteOnly(),
        }
        switch (linux.write(socket, &.{0})) {
            .size => {},
            .errno => |e| tracerExit("write of a command's end failed, errno {d}", .{
                @backingInt(e),
            }),
        }
    }
    const status = switch (linux.waitpid(.block, app_pid)) {
        .status => |status| status,
        .errno => |e| tracerExit("waitpid on the app failed, errno {d}", .{@backingInt(e)}),
    };
    if (std.os.linux.W.IFEXITED(status)) std.os.linux.exit_group(std.os.linux.W.EXITSTATUS(status));
    tracerExit("the app died of signal {d}", .{std.os.linux.W.TERMSIG(status)});
}

fn tracerExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, "tracer: " ++ format, args), null);
}

/// sop's main thread, in the tracer. Its other threads are the driver's, and
/// run on.
const Traced = struct {
    pid: std.os.linux.pid_t,
    /// The syscall sop entered, from its entry stop, which its exit stop
    /// doesn't repeat.
    entered: ?Entry = null,

    const Entry = struct {
        nr: u64,
        fd: u64,
        /// sendmsg's msghdr.
        message: u64,

        fn is(entry: Entry, syscall: Syscall) bool {
            return switch (syscall) {
                .frame_eventfd_read => entry.nr == @backingInt(std.os.linux.SYS.read) and
                    entry.fd == proto.fds.frame_eventfd,
                .socket_write => entry.nr == @backingInt(std.os.linux.SYS.sendmsg) and
                    entry.fd == proto.fds.socket,
                // its restart, after the stop that seize interrupted it with,
                // can be restart_syscall
                .poll => entry.nr == @backingInt(poll_syscall) or
                    entry.nr == @backingInt(std.os.linux.SYS.restart_syscall),
            };
        }
    };

    const Stop = enum { entry, exit };

    const Syscall = enum {
        frame_eventfd_read,
        /// One message to vow, which sop flushes in one sendmsg.
        socket_write,
        /// sop's main loop's, so sop finished any pass it was in.
        poll,
    };

    const poll_syscall: std.os.linux.SYS = if (@hasField(std.os.linux.SYS, "poll"))
        .poll
    else
        .ppoll;

    /// Stops sop at its main loop's poll.
    fn seize(pid: std.os.linux.pid_t) Traced {
        ptrace("PTRACE_SEIZE", std.os.linux.PTRACE.SEIZE, pid, std.os.linux.PTRACE.O.TRACESYSGOOD);
        ptrace("PTRACE_INTERRUPT", std.os.linux.PTRACE.INTERRUPT, pid, 0);
        var tracee: Traced = .{ .pid = pid };
        const status = tracee.awaitStop();
        if (status >> 16 != std.os.linux.PTRACE.EVENT.STOP) {
            tracerExit("sop stopped with status 0x{x}, not PTRACE_INTERRUPT's", .{status});
        }
        tracee.runTo(.entry, .poll);
        return tracee;
    }

    /// Runs sop to the syscall, stopped at its entry or exit.
    fn runTo(tracee: *Traced, stop: Stop, syscall: Syscall) void {
        while (true) {
            ptrace("PTRACE_SYSCALL", std.os.linux.PTRACE.SYSCALL, tracee.pid, 0);
            const status = tracee.awaitStop();
            const syscall_stop = @backingInt(std.os.linux.SIG.TRAP) | 0x80;
            if (status >> 8 & 0xff != syscall_stop) {
                tracerExit("sop stopped with status 0x{x}, not at a syscall", .{status});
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
                        .message = info.data.entry.args[1],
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
                else => |op| tracerExit("PTRACE_GET_SYSCALL_INFO gave op {d}", .{@backingInt(op)}),
            };
            if (reached) return;
        }
    }

    fn singleStep(tracee: *Traced) void {
        tracee.entered = null;
        ptrace("PTRACE_SINGLESTEP", std.os.linux.PTRACE.SINGLESTEP, tracee.pid, 0);
        const status = tracee.awaitStop();
        if (status >> 8 != @backingInt(std.os.linux.SIG.TRAP)) {
            tracerExit("sop stopped with status 0x{x}, not after a step", .{status});
        }
    }

    /// Lets sop run on, untraced.
    fn detach(tracee: *const Traced) void {
        ptrace("PTRACE_DETACH", std.os.linux.PTRACE.DETACH, tracee.pid, 0);
    }

    fn awaitStop(tracee: *const Traced) u32 {
        var signed_status: i32 = undefined;
        switch (std.os.linux.errno(std.os.linux.waitpid(tracee.pid, &signed_status, 0))) {
            .SUCCESS => {},
            else => |e| tracerExit("waitpid on traced sop failed, errno {d}", .{@backingInt(e)}),
        }
        const status: u32 = @bitCast(signed_status);
        if (status & 0xff != 0x7f) tracerExit("traced sop ended with status 0x{x}", .{status});
        return status;
    }

    /// Has the sendmsg sop is entering send only its first byte, so sop sends
    /// the rest with another.
    fn sendFirstByteOnly(tracee: *const Traced) void {
        const entry = tracee.entered orelse tracerExit("sop isn't entering a syscall", .{});
        var message: std.os.linux.msghdr_const = undefined;
        tracee.read(std.mem.asBytes(&message), entry.message);
        if (message.iovlen == 0) tracerExit("sop's sendmsg has no iovecs", .{});
        var first: std.posix.iovec_const = undefined;
        tracee.read(std.mem.asBytes(&first), @intFromPtr(message.iov));
        if (first.len < 2) tracerExit("sop's sendmsg starts with {d} bytes", .{first.len});
        first.len = 1;
        message.iovlen = 1;
        tracee.write(std.mem.asBytes(&first), @intFromPtr(message.iov));
        tracee.write(std.mem.asBytes(&message), entry.message);
    }

    fn read(tracee: *const Traced, bytes: []u8, address: usize) void {
        const local = [_]std.posix.iovec{.{ .base = bytes.ptr, .len = bytes.len }};
        const remote = [_]std.posix.iovec_const{.{ .base = @ptrFromInt(address), .len = bytes.len }};
        const rc = std.os.linux.process_vm_readv(tracee.pid, &local, &remote, 0);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => if (rc != bytes.len) tracerExit("process_vm_readv read {d} of {d} bytes", .{
                rc,
                bytes.len,
            }),
            else => |e| tracerExit("process_vm_readv failed, errno {d}", .{@backingInt(e)}),
        }
    }

    fn write(tracee: *const Traced, bytes: []const u8, address: usize) void {
        const local = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
        const remote = [_]std.posix.iovec_const{.{ .base = @ptrFromInt(address), .len = bytes.len }};
        const rc = std.os.linux.process_vm_writev(tracee.pid, &local, &remote, 0);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => if (rc != bytes.len) tracerExit("process_vm_writev wrote {d} of {d} bytes", .{
                rc,
                bytes.len,
            }),
            else => |e| tracerExit("process_vm_writev failed, errno {d}", .{@backingInt(e)}),
        }
    }

    fn ptrace(name: []const u8, request: u32, pid: std.os.linux.pid_t, data: usize) void {
        const addr: usize = if (request == std.os.linux.PTRACE.GET_SYSCALL_INFO)
            @sizeOf(SyscallInfo)
        else
            0;
        switch (std.os.linux.errno(std.os.linux.ptrace(request, pid, addr, data, 0))) {
            .SUCCESS => {},
            else => |e| tracerExit("{s} of sop failed, errno {d}", .{ name, @backingInt(e) }),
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
        surface, 24 << 16 | 2, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32), // damage of all of it
        surface, 8 << 16 | 6, // commit
    };
    if (!std.mem.eql(u32, &actual, &expected)) errExit(
        "sop sent {any}, not attach, damage and commit {any}",
        .{ actual, expected },
    );
    if (!gpu.frameRendered(id)) errExit("window {t}'s frame was committed but not rendered", .{id});
    gpu.frameShown(id);
}

/// sop's log, then vow's.
fn printLogs() void {
    sop_log.print();
    std.debug.print("vow's log:\n{s}", .{vow_log.text()});
    sop_log.printLayerExits();
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &printLogs);
}

const std = @import("std");
const deadline = @import("deadline");
const layer_control = @import("layer_control");
const linux = @import("linux");
const sop_log = @import("sop_log");
const proto = @import("proto");
const vow_log = @import("vow_log");
const devices = @import("devices").Devices(vow, &printLogs);
