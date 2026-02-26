//! For each place sop can hang outside createDevice and destroyDevice, which
//! test/create covers, the test layer or the test's display server holds sop
//! there. The call waiting for sop has to fail with timed_out once its
//! timeout passes. Gpu.deinit then has to log which wait ran out and what sop
//! was doing, and sop's log has to show where it's held. The cases:
//! - readDevice, with sop held in the driver before it sends the last device,
//!   on a system with two devices or more.
//! - attachWindow, resizeWindow and detachWindow, held in the driver.
//! - A request behind a window's frame, with sop held in each driver call of
//!   the frame. The frame's timeout bounds the wait of a request with an
//!   infinite timeout.
//! - A request behind the free of a retired renderer, an image's and a
//!   resized window's, held in the driver. The retire timeout bounds the
//!   wait of a request with an infinite timeout. The test layer stalls the
//!   GPU work the renderer waits for, so that sop retires it rather than
//!   freeing it at once.
//! - sop's start, attachWindow and detachWindow on X11, each waiting for a
//!   reply the X server never sends.
//! The test is the display server itself, over a socketpair, so it needs
//! none running.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { main },
    .ImageId = enum { main },
    .ModuleId = enum { app },
}, .{
    .application_name = "hang",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .window_buffering = .double_buffered,
    .images = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .modules = .{ .app = .{} },
});

pub const std_options: std.Options = .{ .logFn = vow_log.logFn };

const width = 64;
const height = 48;
const surface = 3;
const buffers = [_]u32{ 4, 5 };
const timeout_ms = 500;
const timeout_text = std.fmt.comptimePrint("{d}", .{timeout_ms});
const timeout: vow.Timeout = .{ .millis = timeout_ms };
/// Beside the other tests, which create devices too, NVIDIA's vkCreateDevice
/// can take longer than vow's default.
const device_timeout_ms = 60_000;

var control: layer_control.Control = undefined;
var environ: std.process.Environ = undefined;
/// For a case that counts sop's driver calls, which an implicit layer, as
/// Mesa's device select, adds its own to.
var environ_without_implicit_layers: std.process.Environ = undefined;
var environ_buffer: [1024:null]?[*:0]const u8 = undefined;
var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const layer_dir = args.next() orelse errExit("missing the test layer's directory", .{});
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    deadline.start(.{ .seconds = 120, .on_expire = printLogs });
    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    control = .listen(printLogs);
    environ = control.environ(init.environ, layer_dir);
    environ_without_implicit_layers = withVariable(environ, "VK_LOADER_LAYERS_DISABLE=~implicit~");
    checkReadDevice();
    restartOnFault(checkAttachWindow);
    restartOnFault(checkResizeWindow);
    restartOnFault(checkDetachWindow);
    for (&frame_cases) |*case| while (true) {
        checkFrame(case) catch continue;
        break;
    };
    if (options.skip_gpu_stalls) {
        std.log.info("the GPU can't stall, so retired renderers aren't checked", .{});
    } else {
        restartOnFault(checkRetiredImage);
        restartOnFault(checkRetiredWindow);
    }
    checkX11Start();
    restartOnFault(checkX11Attach);
    restartOnFault(checkX11Detach);
}

/// Runs check again, with a new sop, after each known driver fault, which
/// devices.create counts toward the test's limit.
fn restartOnFault(check: *const fn () error{KnownDriverFault}!void) void {
    while (true) {
        check() catch continue;
        return;
    }
}

/// sop's write buffer holds one device, so it sends each device as it writes
/// the next, and readDevice waits on sop for the ones after the first. The
/// test layer holds sop in the driver call for the last device.
fn checkReadDevice() void {
    var session = Session.startIn(environ_without_implicit_layers);
    defer session.end();
    const gpu = &session.gpu;
    loadVulkan(gpu);
    const listed = listedCount(gpu);
    if (listed < 2) {
        std.log.info("sop lists one device, which comes with allocDeviceList's reply, so " ++
            "readDevice's wait isn't checked", .{});
        session.gpu.deinit(.default);
        return;
    }
    // sop gets each device's properties once to check it, then once more as
    // it sends it
    control.hangNext("vkGetPhysicalDeviceProperties", .{ .skip = @intCast(2 * listed - 1) });
    deadline.waitFor("readDevice of the last device");
    {
        var err: vow.AllocDeviceListError = undefined;
        const count = gpu.allocDeviceList(&err, .default) catch errExit("vow error: {f}", .{&err});
        if (count != listed) errExit("sop listed {d} devices, then {d}", .{ listed, count });
    }
    const sop_log_start = sop_stack.logSize();
    for (0..listed) |index| {
        var err: vow.ReadDeviceError = undefined;
        if (gpu.readDevice(&err, timeout)) |_| continue else |_| {}
        expectTimedOut(vow.ReadDeviceError, &err, .rest_of_message);
        // with none read, allocDeviceList's reply could have waited too
        if (index == 0) errExit("readDevice of the first device timed out", .{});
        break;
    } else errExit("readDevice of each device succeeded with sop held", .{});
    control.awaitAnswer(.hung, "vkGetPhysicalDeviceProperties");
    // readDevice leaves no request out, so Gpu.deinit hangs up and waits for
    // sop to exit
    session.killInDeinit(
        sop_log_start,
        "handling the request alloc_device_list",
        "vkGetPhysicalDeviceProperties",
    );
}

/// The count of devices sop lists.
fn listedCount(gpu: *vow.Gpu) u32 {
    const count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .default) catch errExit("vow error: {f}", .{&err});
    };
    for (0..count) |_| {
        var err: vow.ReadDeviceError = undefined;
        _ = gpu.readDevice(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    deallocDeviceList(gpu);
    return count;
}

/// attachWindow, with sop held in the driver as it makes the window's renderer.
fn checkAttachWindow() error{KnownDriverFault}!void {
    var session = Session.start();
    defer session.end();
    const gpu = &session.gpu;
    _ = try createDevice(gpu);
    control.hangNext("vkCreateCommandPool", .{});
    deadline.waitFor("attachWindow held in vkCreateCommandPool");
    const sop_log_start = sop_stack.logSize();
    {
        var err: vow.AttachWindowError = undefined;
        if (attachWindow(gpu, &err, timeout)) {
            errExit("attachWindow succeeded with sop held", .{});
        } else |_| expectTimedOut(vow.AttachWindowError, &err, .reply);
    }
    control.awaitAnswer(.hung, "vkCreateCommandPool");
    session.killTimedOut(
        sop_log_start,
        "didn't reply within " ++ timeout_text ++ " ms, handling the request attach_window",
        "vkCreateCommandPool",
        null,
    );
}

/// resizeWindow, with sop held in the driver as it makes the new renderer.
fn checkResizeWindow() error{KnownDriverFault}!void {
    var session = Session.start();
    defer session.end();
    const gpu = &session.gpu;
    _ = try createDevice(gpu);
    readyWindow(gpu);
    control.hangNext("vkCreateCommandPool", .{});
    deadline.waitFor("resizeWindow held in vkCreateCommandPool");
    const sop_log_start = sop_stack.logSize();
    {
        var err: vow.ResizeWindowError = undefined;
        if (gpu.resizeWindow(&err, .main, width * 2, height * 2, .{}, timeout)) {
            errExit("resizeWindow succeeded with sop held", .{});
        } else |_| expectTimedOut(vow.ResizeWindowError, &err, .reply);
    }
    control.awaitAnswer(.hung, "vkCreateCommandPool");
    session.killTimedOut(
        sop_log_start,
        "didn't reply within " ++ timeout_text ++ " ms, handling the request resize_window",
        "vkCreateCommandPool",
        null,
    );
}

/// detachWindow, with sop held in the driver as it frees the renderer.
fn checkDetachWindow() error{KnownDriverFault}!void {
    var session = Session.start();
    defer session.end();
    const gpu = &session.gpu;
    _ = try createDevice(gpu);
    readyWindow(gpu);
    control.hangNext("vkDestroyCommandPool", .{});
    deadline.waitFor("detachWindow held in vkDestroyCommandPool");
    const sop_log_start = sop_stack.logSize();
    {
        var err: vow.DetachWindowError = undefined;
        if (gpu.detachWindow(&err, .main, .{}, timeout)) {
            errExit("detachWindow succeeded with sop held", .{});
        } else |_| expectTimedOut(vow.DetachWindowError, &err, .reply);
    }
    control.awaitAnswer(.hung, "vkDestroyCommandPool");
    session.killTimedOut(
        sop_log_start,
        "didn't reply within " ++ timeout_text ++ " ms, handling the request detach_window",
        "vkDestroyCommandPool",
        null,
    );
}

const FrameCase = struct {
    function: [:0]const u8,
    /// Called once the GPU finished the frame. sop finishes it in its main
    /// loop once the frame's sync file fires, or while it takes the frame
    /// when the submit gives no sync file: on a device without sync files,
    /// or when the export did the work, as it can on a CPU renderer.
    after_gpu: bool = false,
    /// Called only on a device with sync files.
    sync_files_only: bool = false,
    /// A function of sop's on the stack that names it, when sop calls it
    /// through a name the stack's source doesn't show.
    caller: ?[]const u8 = null,
};

const frame_cases = [_]FrameCase{
    .{ .function = "vkBeginCommandBuffer" },
    .{ .function = "vkEndCommandBuffer" },
    .{ .function = "vkQueueSubmit" },
    .{ .function = "vkGetSemaphoreFdKHR", .sync_files_only = true },
    .{ .function = "vkWaitForFences", .after_gpu = true, .caller = "waitFenceAfter" },
    .{ .function = "vkResetFences", .after_gpu = true },
};

/// allocDeviceList, with no timeout of its own, behind the window's frame,
/// with sop held in case's function.
fn checkFrame(case: *const FrameCase) error{KnownDriverFault}!void {
    var session = Session.start();
    defer session.end();
    const gpu = &session.gpu;
    const picked = try createDevice(gpu);
    if (case.sync_files_only and !picked.sync_files) {
        std.log.info("this device has no sync files, so a frame doesn't call {s}", .{
            case.function,
        });
        session.gpu.deinit(.default);
        return;
    }
    readyWindow(gpu);
    control.hangNext(case.function, .{});
    gpu.beginFrame(.main).pass(.{ .clear = .{ 0, 0, 1, 1 } });
    gpu.submit(.main, .{ .frame_timeout = timeout });
    deadline.waitFor(case.function.ptr);
    control.awaitAnswer(.hung, case.function);
    const operation = gpu.impl.shared.status.operation.load(.acquire);
    const doing = switch (operation.kind) {
        .take_frame => "taking window main's frame",
        .finish_frame => if (case.after_gpu)
            "finishing window main's frame"
        else
            errExit("sop is finishing a frame, hung in {s}", .{case.function}),
        else => errExit("sop is {f}, hung in a frame's {s}", .{ operation, case.function }),
    };
    if (case.after_gpu and picked.sync_files and operation.kind == .take_frame) {
        std.log.info("sop finished the frame while taking it, so {s} in the main loop " ++
            "isn't checked", .{case.function});
    }
    const sop_log_start = sop_stack.logSize();
    {
        var err: vow.AllocDeviceListError = undefined;
        if (gpu.allocDeviceList(&err, .infinite)) |_| {
            errExit("allocDeviceList succeeded with sop held in a frame's {s}", .{case.function});
        } else |_| expectTimedOut(vow.AllocDeviceListError, &err, .return_for_request);
    }
    var buffer: [128]u8 = undefined;
    session.killTimedOut(
        sop_log_start,
        std.fmt.bufPrint(&buffer, "has been {s} for over " ++ timeout_text ++ " ms, " ++
            "holding up alloc_device_list", .{doing}) catch unreachable,
        case.function,
        case.caller,
    );
}

/// allocDeviceList behind the free of an image's retired renderer.
fn checkRetiredImage() error{KnownDriverFault}!void {
    var session = Session.start();
    defer session.end();
    const gpu = &session.gpu;
    if (!(try createDevice(gpu)).sync_files) {
        std.log.info("this device has no sync files, so sop frees an image's renderer at " ++
            "once", .{});
        session.gpu.deinit(.default);
        return;
    }
    failImageDrawAfterSubmit(gpu);
    control.stallNextSubmit();
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{ .retire_timeout = timeout }, .default) catch
            errExit("vow error: {f}", .{err});
    }
    control.awaitAnswer(.stalled, "vkQueueSubmit");
    control.hangNext("vkDestroyCommandPool", .{});
    control.unstall();
    deadline.waitFor("the retired renderer's vkDestroyCommandPool");
    control.awaitAnswer(.hung, "vkDestroyCommandPool");
    expectRequestHeldUp(&session, "freeing image main's retired renderer");
}

/// allocDeviceList behind the free of a window's renderer, retired by a
/// resize with a frame on the GPU.
fn checkRetiredWindow() error{KnownDriverFault}!void {
    var session = Session.start();
    defer session.end();
    const gpu = &session.gpu;
    if (!(try createDevice(gpu)).sync_files) {
        std.log.info("this device has no sync files, so sop frees a window's renderer at " ++
            "once", .{});
        session.gpu.deinit(.default);
        return;
    }
    readyWindow(gpu);
    control.stallNextSubmit();
    gpu.beginFrame(.main).pass(.{ .clear = .{ 0, 0, 1, 1 } });
    gpu.submit(.main, .{});
    control.awaitAnswer(.stalled, "vkQueueSubmit");
    {
        var err: vow.ResizeWindowError = undefined;
        gpu.resizeWindow(&err, .main, width * 2, height * 2, .{ .retire_timeout = timeout }, .default) catch
            errExit("vow error: {f}", .{err});
    }
    control.hangNext("vkDestroyCommandPool", .{});
    control.unstall();
    deadline.waitFor("the retired renderer's vkDestroyCommandPool");
    control.awaitAnswer(.hung, "vkDestroyCommandPool");
    expectRequestHeldUp(&session, "freeing window main's retired renderer");
}

/// Creates the image and draws it, failing the draw after its submit, where
/// sop exports the frame's sync file, so that destroying it retires its
/// renderer behind a marker. For a device with sync files.
fn failImageDrawAfterSubmit(gpu: *vow.Gpu) void {
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    gpu.beginImageFrame(.main).pass(.{ .clear = .{ 0, 0, 1, 1 } });
    control.failNext("vkGetSemaphoreFdKHR", vk_error_out_of_device_memory);
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("the image's draw");
    while (gpu.imageFailure(.main) == null) {
        if (gpu.imageDrawn(.main)) errExit(
            "the image's draw succeeded, with its sync file's export failed",
            .{},
        );
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        var err: vow.DispatchError = undefined;
        gpu.dispatch(&err) catch errExit("vow error: {f}", .{err});
    }
}

const vk_error_out_of_device_memory = -2;

/// allocDeviceList, with no timeout of its own, and sop held in
/// vkDestroyCommandPool out of its main loop, doing, has to fail with
/// timed_out, and Gpu.deinit has to name what held it up.
fn expectRequestHeldUp(session: *Session, doing: []const u8) void {
    const sop_log_start = sop_stack.logSize();
    {
        var err: vow.AllocDeviceListError = undefined;
        if (session.gpu.allocDeviceList(&err, .infinite)) |_| {
            errExit("allocDeviceList succeeded with sop {s}", .{doing});
        } else |_| expectTimedOut(vow.AllocDeviceListError, &err, .return_for_request);
    }
    var buffer: [128]u8 = undefined;
    session.killTimedOut(
        sop_log_start,
        std.fmt.bufPrint(&buffer, "has been {s} for over " ++ timeout_text ++ " ms, " ++
            "holding up alloc_device_list", .{doing}) catch unreachable,
        "vkDestroyCommandPool",
        null,
    );
}

/// loadVulkan behind sop's start, which waits for DRI3 Open's reply.
fn checkX11Start() void {
    var session = Session.startX11(.{ .dri3 = true });
    defer session.end();
    const sop_log_start = sop_stack.logSize();
    deadline.waitFor("loadVulkan behind DRI3 Open");
    {
        var err: vow.LoadVulkanError = undefined;
        if (session.gpu.loadVulkan(&err, timeout)) {
            errExit("loadVulkan succeeded with DRI3 Open unanswered", .{});
        } else |_| expectTimedOut(vow.LoadVulkanError, &err, .return_for_request);
    }
    session.killTimedOut(
        sop_log_start,
        "has been starting for over " ++ timeout_text ++ " ms, holding up load_vulkan",
        null,
        null,
    );
    expectX11Wait("DRI3 Open");
}

/// detachWindow, which waits for the reply to the request sop sends after
/// the window's last.
fn checkX11Detach() error{KnownDriverFault}!void {
    var session = Session.startX11(.{ .dri3 = false });
    defer session.end();
    const gpu = &session.gpu;
    _ = try createDevice(gpu);
    {
        var err: vow.AttachWindowError = undefined;
        gpu.attachWindow(&err, .main, .{
            .width = width,
            .height = height,
            .handle = .{ .x11 = x11_window },
        }, .default) catch errExit("vow error: {f}", .{err});
    }
    const sop_log_start = sop_stack.logSize();
    deadline.waitFor("detachWindow's X11 round trip");
    {
        var err: vow.DetachWindowError = undefined;
        if (gpu.detachWindow(&err, .main, .{}, timeout)) {
            errExit("detachWindow succeeded with the X server's reply unsent", .{});
        } else |_| expectTimedOut(vow.DetachWindowError, &err, .reply);
    }
    session.killTimedOut(
        sop_log_start,
        "didn't reply within " ++ timeout_text ++ " ms, handling the request detach_window",
        null,
        null,
    );
    expectX11Wait("Present QueryVersion");
}

/// sop waits for the X server in its main loop, so vow's log has to say
/// which reply it waits for.
fn expectX11Wait(request: []const u8) void {
    var buffer: [128]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buffer,
        "sop is waiting for the X server's reply to {s}\n",
        .{request},
    ) catch unreachable;
    if (std.mem.indexOf(u8, vow_log.text(), line) == null) errExit(
        "vow didn't log '{s}', but this:\n{s}",
        .{ line[0 .. line.len - 1], vow_log.text() },
    );
}

/// attachWindow, which waits for the X server to say which dma-buf modifiers
/// it takes for the window. The test answers DRI3 Open with the render node,
/// so that a device on it renders for the display.
fn checkX11Attach() error{KnownDriverFault}!void {
    const render_node = switch (linux.open(.cwd, "/dev/dri/renderD128", .{ .ACCMODE = .RDWR }, 0)) {
        .fd => |fd| fd,
        .errno => |e| {
            std.log.info("opening /dev/dri/renderD128 failed, errno {d}, so the X server's " ++
                "dma-buf modifiers aren't checked", .{@backingInt(e)});
            return;
        },
    };
    defer linux.close(.flush_unreachable, render_node);
    var session = Session.startX11(.{ .dri3 = true });
    defer session.end();
    const gpu = &session.gpu;
    answerDri3Open(session.compositor, render_node);
    loadVulkan(gpu);
    const index = displayDevice(gpu) orelse {
        std.log.info("no device renders for the display with dma-bufs, so the X server's " ++
            "dma-buf modifiers aren't checked", .{});
        session.gpu.deinit(.default);
        return;
    };
    try devices.create(gpu, index, device_timeout_ms);
    deallocDeviceList(gpu);
    const sop_log_start = sop_stack.logSize();
    deadline.waitFor("attachWindow's X11 round trip");
    {
        var err: vow.AttachWindowError = undefined;
        if (gpu.attachWindow(&err, .main, .{
            .width = width,
            .height = height,
            .handle = .{ .x11 = x11_window },
        }, timeout)) {
            errExit("attachWindow succeeded with the X server's reply unsent", .{});
        } else |_| expectTimedOut(vow.AttachWindowError, &err, .reply);
    }
    session.killTimedOut(
        sop_log_start,
        "didn't reply within " ++ timeout_text ++ " ms, handling the request attach_window",
        null,
        null,
    );
    expectX11Wait("DRI3 GetSupportedModifiers");
}

/// The reply to DRI3 Open, sop's first request, with fd.
fn answerDri3Open(x_server: std.os.linux.fd_t, fd: std.os.linux.fd_t) void {
    var reply: [32]u8 = @splat(0);
    reply[0] = 1;
    // its count of fds
    reply[1] = 1;
    std.mem.writeInt(u16, reply[2..4], 1, .little);
    switch (linux.sendWithFds(x_server, &reply, &.{fd}, 0)) {
        .size => |size| if (size != reply.len) errExit("sent {d} bytes of 32", .{size}),
        .errno => |e| errExit("sendmsg failed, errno {d}", .{@backingInt(e)}),
    }
}

/// The index of a device that renders for the display with dma-bufs, null if
/// none does. The list stays allocated.
fn displayDevice(gpu: *vow.Gpu) ?u32 {
    const count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .default) catch errExit("vow error: {f}", .{&err});
    };
    var found: ?u32 = null;
    for (0..count) |index| {
        var err: vow.ReadDeviceError = undefined;
        const device = gpu.readDevice(&err, .default) catch errExit("vow error: {f}", .{err});
        if (device.missing == .nothing and device.flags.display and device.flags.dma_buf) {
            found = @intCast(index);
        }
    }
    return found;
}

const x11_window = 0x0040_0001;

/// A Gpu whose Wayland compositor is the test, over a socketpair.
const Session = struct {
    gpu: vow.Gpu,
    compositor: std.os.linux.fd_t,

    fn start() Session {
        return startIn(environ);
    }

    fn startIn(sop_environ: std.process.Environ) Session {
        const sockets = switch (linux.socketpair(.stream, .{})) {
            .fds => |fds| fds,
            .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
        };
        var err: vow.InitError = undefined;
        const gpu = vow.Gpu.init(&err, .{
            .environ = sop_environ,
            .display = .{ .wayland = .{ .socket = sockets[1], .main_device = null } },
            .sop_stderr = .{ .fd = sop_log.fd() },
            .sop_log_level = .info,
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
        linux.close(.socket, sockets[1]);
        return .{ .gpu = gpu, .compositor = sockets[0] };
    }

    /// A Gpu whose X server is the test, over a socketpair. The test reads
    /// none of sop's requests, and answers none.
    fn startX11(x11_options: struct { dri3: bool }) Session {
        const sockets = switch (linux.socketpair(.stream, .{})) {
            .fds => |fds| fds,
            .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
        };
        var err: vow.InitError = undefined;
        const gpu = vow.Gpu.init(&err, .{
            .environ = environ,
            .display = .{ .x11 = .{
                .socket = sockets[1],
                .resource_id_base = 0x0200_0000,
                .resource_id_mask = 0x001f_ffff,
                .depth = 24,
                .shm_opcode = 130,
                .present_opcode = 131,
                .dri3 = if (x11_options.dri3) .{ .opcode = 132, .modifiers = true } else null,
                .root = 0x0000_0100,
                .present_serial_base = 0,
            } },
            .sop_stderr = .{ .fd = sop_log.fd() },
            .sop_log_level = .info,
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
        return .{ .gpu = gpu, .compositor = sockets[0] };
    }

    fn end(session: *Session) void {
        linux.close(.socket, session.compositor);
    }

    /// Calls Gpu.deinit after a call timed out, and checks that vow logs
    /// "killing sop, which " then timed_out, and that sop's log past
    /// sop_log_start has the stack it's held on, in function.
    fn killTimedOut(
        session: *Session,
        sop_log_start: u63,
        timed_out: []const u8,
        /// Null when sop is in its main loop.
        function: ?[]const u8,
        inlined_caller: ?[]const u8,
    ) void {
        const vow_log_start = vow_log.text().len;
        deadline.waitFor("Gpu.deinit after a call timed out");
        session.gpu.deinit(.default);
        var buffer: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "killing sop, which {s}\n", .{timed_out}) catch
            unreachable;
        if (std.mem.indexOfPos(u8, vow_log.text(), vow_log_start, line) == null) errExit(
            "vow didn't log '{s}', but this:\n{s}",
            .{ line[0 .. line.len - 1], vow_log.text()[vow_log_start..] },
        );
        if (function) |name| sop_stack.check(sop_log_start, name, inlined_caller, variant.strip_sop);
    }

    /// Calls Gpu.deinit with sop held in function, and checks that vow kills
    /// sop after deinit's timeout, logging that sop was doing, and that sop's
    /// log past sop_log_start has the stack it's held on.
    fn killInDeinit(
        session: *Session,
        sop_log_start: u63,
        doing: []const u8,
        function: []const u8,
    ) void {
        const vow_log_start = vow_log.text().len;
        deadline.waitFor("Gpu.deinit with sop held");
        session.gpu.deinit(timeout);
        var buffer: [256]u8 = undefined;
        const line = std.fmt.bufPrint(
            &buffer,
            "killing sop, stuck in deinit before a driver step, {s}\n",
            .{doing},
        ) catch unreachable;
        if (std.mem.indexOfPos(u8, vow_log.text(), vow_log_start, line) == null) errExit(
            "vow didn't log '{s}', but this:\n{s}",
            .{ line[0 .. line.len - 1], vow_log.text()[vow_log_start..] },
        );
        sop_stack.check(sop_log_start, function, null, variant.strip_sop);
    }
};

fn withVariable(parent: std.process.Environ, variable: [:0]const u8) std.process.Environ {
    var count: usize = 0;
    for (parent.block.slice) |entry| {
        if (count == environ_buffer.len - 1) errExit("over {d} environment variables", .{count});
        environ_buffer[count] = entry;
        count += 1;
    }
    environ_buffer[count] = variable.ptr;
    environ_buffer[count + 1] = null;
    return .{ .block = .{ .slice = environ_buffer[0 .. count + 1 :null] } };
}

fn loadVulkan(gpu: *vow.Gpu) void {
    var err: vow.LoadVulkanError = undefined;
    gpu.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch errExit("vow error: {f}", .{err});
    // sop loaded Vulkan, so its layer connected
    control.accept();
}

fn createDevice(gpu: *vow.Gpu) error{KnownDriverFault}!devices_module.Picked {
    loadVulkan(gpu);
    const picked = devices.pickAny(gpu);
    try devices.create(gpu, picked.index, device_timeout_ms);
    deallocDeviceList(gpu);
    return picked;
}

fn deallocDeviceList(gpu: *vow.Gpu) void {
    var err: vow.DeallocDeviceListError = undefined;
    gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
}

fn attachWindow(
    gpu: *vow.Gpu,
    err: *vow.AttachWindowError,
    attach_timeout: vow.Timeout,
) error{AttachWindowError}!void {
    return gpu.attachWindow(err, .main, .{
        .width = width,
        .height = height,
        .handle = .{ .wayland = surface },
    }, attach_timeout);
}

/// Attaches the window and gives it its buffers.
fn readyWindow(gpu: *vow.Gpu) void {
    {
        var err: vow.AttachWindowError = undefined;
        attachWindow(gpu, &err, .default) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.NewWindowImagesError = undefined;
        _ = (gpu.newWindowImages(&err, .main, .default) catch errExit("vow error: {f}", .{err})) orelse
            errExit("no images for the window", .{});
    }
    {
        var err: vow.SetWindowBuffersError = undefined;
        gpu.setWindowBuffers(&err, .main, .{ .ids = &buffers, .explicit_sync = null }, .default) catch
            errExit("vow error: {f}", .{err});
    }
    if (!gpu.windowReady(.main)) errExit("the window isn't ready for a frame", .{});
}

fn expectTimedOut(
    comptime Error: type,
    err: *const Error,
    wait: enum { reply, return_for_request, rest_of_message },
) void {
    if (err.kind != .timed_out or err.message != .sop_timed_out or
        !std.mem.eql(u8, @tagName(err.message.sop_timed_out.wait), @tagName(wait)))
    {
        errExit("vow error, not a timeout of the {t}: {f}", .{ wait, err });
    }
    const ms = err.message.sop_timed_out.ms;
    if (ms != timeout_ms) errExit("vow's timeout error says {d} ms, not {d}", .{ ms, timeout_ms });
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &printLogs);
}

/// sop's log, then vow's.
fn printLogs() void {
    sop_log.print();
    std.debug.print("vow's log:\n{s}", .{vow_log.text()});
    sop_log.printLayerExits();
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
const layer_control = @import("layer_control");
const options = @import("options");
const sop_log = @import("sop_log");
const variant = @import("variant");
const vow_log = @import("vow_log");
const devices_module = @import("devices");
const devices = devices_module.Devices(vow, &printLogs);
const sop_stack = @import("sop_stack").SopStack(&printLogs);
