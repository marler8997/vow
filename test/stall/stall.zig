//! A window's frames render and reach the compositor until the test layer
//! stalls one: that one never finishes on the GPU, as if the GPU hung, until
//! the test unstalls it. Meanwhile sop has to go on
//! answering requests, and resizeWindow too, after which sop draws the frame
//! again at the new size once the GPU is done with it. The same for an
//! image's draw, whose pixels come once it's done. destroyDevice waits for
//! the textures' layout change that createDevice submits, and times out while
//! it doesn't finish. A resize that fails drops a frame sop hasn't taken yet.
//! With a frame that never finishes, Gpu.deinit has to give up on sop
//! destroying its device after its timeout, log that sop waits for the GPU,
//! and kill sop, which prints its stack. A frame that loses the device
//! fails with device_lost, and the app recovers in the same sop: it detaches
//! the window, destroys the image and the device, and creates them again.
//! The test is the window's Wayland compositor itself, over a socketpair, so
//! it needs no display server. sop runs under the validation layer, which
//! has to report no error.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { main },
    .ImageId = enum { main },
    // a texture, for createDevice to submit its layout change
    .ModuleId = enum { stall },
}, .{
    .application_name = "stall",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .images = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .modules = .{ .stall = .{
        .textures = &.{.{ .name = "texture", .width = 1, .height = 1, .format = .bgra8_unorm }},
    } },
});

pub const std_options: std.Options = .{ .logFn = logFn };

const width = 64;
const height = 48;
const surface = 3;
const buffers = [_]u32{ 4, 5 };
const resized_buffers = [_]u32{ 6, 7 };
const failed_resize_buffers = [_]u32{ 8, 9 };
const recreated_buffers = [_]u32{ 10, 11 };
/// Before the one that stalls.
const rendered_frames = 3;

/// Beside the other tests, which create devices too, NVIDIA's vkCreateDevice
/// can take longer than vow's default. So can vkCreateInstance, in
/// loadVulkan, while NVIDIA's kernel driver tears down a sop another test
/// killed: a sop held there waited in os_acquire_rwlock_write (12-09).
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
    var validation: test_validation.Validation = undefined;
    validation.start(init.environ);
    var control: layer_control.Control = .listen(printSopLog);
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = control.environ(validation.environ(init.environ), layer_dir),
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
    if (!options.skip_gpu_stalls) {
        // destroyDevice waits for the GPU to finish the device's work, here its
        // textures' layout change, the one submit of createDevice, timing out
        // while it doesn't
        control.stallNextSubmit();
        createDevice(&gpu);
        deadline.waitFor("sop to stall the layout change");
        control.awaitAnswer(.stalled, "vkQueueSubmit");
        deadline.waitFor("destroyDevice's timeout with a layout change stalled");
        {
            var err: vow.DestroyDeviceError = undefined;
            if (gpu.destroyDevice(&err, .{ .timeout = .{ .millis = 50 } })) {
                errExit("destroyDevice succeeded with the layout change stalled", .{});
            } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{err});
        }
        gpu.extendTimeout(.{ .millis = 60_000 });
        control.unstall();
        deadline.waitFor("the device destroyed once its layout change finished");
        while (!gpu.destroyedDevice()) {
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            switch (linux.poll(&fds, -1)) {
                .ready => {},
                .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
            }
            {
                var err: vow.DispatchError = undefined;
                gpu.dispatch(&err, .{}) catch errExit("vow error: {f}", .{err});
            }
        }
    }
    createDevice(&gpu);

    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, width, height, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.AttachWindowError = undefined;
        gpu.attachWindow(&err, .main, .{
            .width = width,
            .height = height,
            .handle = .{ .wayland = surface },
        }, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.NewWindowImagesError = undefined;
        _ = (gpu.newWindowImages(&err, .main, .{}) catch errExit("vow error: {f}", .{err})) orelse
            errExit("no images for the window", .{});
    }
    {
        var err: vow.SetWindowBuffersError = undefined;
        gpu.setWindowBuffers(&err, .main, .{ .ids = &buffers, .explicit_sync = null }, .{}) catch errExit("vow error: {f}", .{err});
    }
    if (!gpu.windowReady(.main)) errExit("the window isn't ready for a frame", .{});

    const frame = gpu.beginFrame(.main);
    frame.pass(.{ 0, 0, 1, 1 });
    for (0..rendered_frames) |index| {
        gpu.submit(.main, .{});
        expectCommit(compositor, buffers[index % buffers.len], .{ width, height });
        if (!gpu.frameRendered(.main)) {
            errExit("frame {d} was committed but not rendered", .{index});
        }
        gpu.frameShown(.main);
        // done with the frame before, now that this one's committed
        if (index != 0) gpu.releaseWindowBuffer(.main, @intCast((index - 1) % buffers.len));
    }

    if (!options.skip_gpu_stalls) {
        // an image's draw the GPU hasn't finished keeps sop from nothing, and
        // its pixels come once it does
        {
            const image_frame = gpu.beginImageFrame(.main);
            image_frame.pass(.{ 0, 0, 1, 1 });
            control.stallNextSubmit();
            {
                var err: vow.DrawImageError = undefined;
                gpu.drawImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
            }
        }
        deadline.waitFor("sop to stall the image's draw");
        control.awaitAnswer(.stalled, "vkQueueSubmit");
        listDevices(&gpu, "allocDeviceList with an image's draw stalled");
        if (gpu.imageDrawn(.main)) errExit("the stalled image was drawn", .{});
        if (gpu.imageFailure(.main)) |failure| errExit("vow error: {f}", .{failure});
        control.unstall();
        deadline.waitFor("the image's draw once it was unstalled");
        while (!gpu.imageDrawn(.main)) {
            if (gpu.imageFailure(.main)) |failure| errExit("vow error: {f}", .{failure});
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            switch (linux.poll(&fds, -1)) {
                .ready => {},
                .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
            }
            {
                var err: vow.DispatchError = undefined;
                gpu.dispatch(&err, .{}) catch errExit("vow error: {f}", .{err});
            }
        }
        {
            const pixels = gpu.imagePixels(.main);
            // blue, as BGRA
            if (!std.mem.eql(u8, pixels[0..4], &.{ 255, 0, 0, 255 })) {
                errExit("the image's first pixel is BGRA {any}, not blue", .{pixels[0..4].*});
            }
        }
    }
    if (!options.skip_gpu_stalls) {
        // a frame the GPU hasn't finished keeps sop from nothing either, and
        // after a resize, sop draws it again at the new size once the GPU is
        // done with the old renderer
        control.stallNextSubmit();
        gpu.submit(.main, .{});
        deadline.waitFor("sop to stall the frame");
        control.awaitAnswer(.stalled, "vkQueueSubmit");
        if (gpu.frameRendered(.main)) errExit("the stalled frame was rendered", .{});
        listDevices(&gpu, "allocDeviceList with a frame stalled");
        deadline.waitFor("resizeWindow with a frame stalled");
        {
            var err: vow.ResizeWindowError = undefined;
            gpu.resizeWindow(&err, .main, width * 2, height * 2, .{}) catch
                errExit("vow error: {f}", .{err});
        }
        {
            var err: vow.NewWindowImagesError = undefined;
            const images = gpu.newWindowImages(&err, .main, .{}) catch
                errExit("vow error: {f}", .{err});
            _ = images orelse errExit("no images for the resized window", .{});
        }
        {
            var err: vow.SetWindowBuffersError = undefined;
            gpu.setWindowBuffers(&err, .main, .{ .ids = &resized_buffers, .explicit_sync = null }, .{}) catch
                errExit("vow error: {f}", .{err});
        }
        if (!gpu.windowReady(.main)) errExit("the resized window isn't ready for a frame", .{});
        if (gpu.frameRendered(.main)) errExit("the stalled frame was rendered", .{});
        // only a renderer's free destroys a command pool, once the device is
        // created
        control.reportNext("vkDestroyCommandPool");
        control.unstall();
        deadline.waitFor("sop to free the window's renderer from before its resize");
        control.awaitAnswer(.called, "vkDestroyCommandPool");
        deadline.waitFor("the stalled frame, drawn again at the new size");
        expectCommit(compositor, resized_buffers[0], .{ width * 2, height * 2 });
        if (!gpu.frameRendered(.main)) errExit("the frame was committed but not rendered", .{});
        gpu.frameShown(.main);
    }
    // a resize that fails, with a frame submitted that sop hasn't taken: the
    // frame's wake and the request reach sop's poll together, sop stopped
    // until both are there, and the request goes first, so sop drops the
    // frame, which has no renderer. The next fence sop creates is the
    // renderer's.
    control.failNext("vkCreateFence", vk_error_out_of_device_memory);
    stopSop(&gpu);
    const request_size = unreadRequestSize(&gpu);
    gpu.submit(.main, .{});
    {
        const resumer = std.Thread.spawn(
            .{},
            continueSopOnRequest,
            .{ &gpu, request_size },
        ) catch |e| errExit("spawn of the thread that continues sop failed with {t}", .{e});
        deadline.waitFor("resizeWindow that fails, with a frame submitted");
        {
            var err: vow.ResizeWindowError = undefined;
            if (gpu.resizeWindow(&err, .main, width, height, .{})) {
                errExit("the resize the test layer failed succeeded", .{});
            } else |_| if (err.kind != .out_of_device_memory) errExit("vow error: {f}", .{err});
        }
        resumer.join();
    }
    deadline.waitFor("resizeWindow after the failed one");
    {
        var err: vow.ResizeWindowError = undefined;
        gpu.resizeWindow(&err, .main, width, height, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.NewWindowImagesError = undefined;
        _ = (gpu.newWindowImages(&err, .main, .{}) catch errExit("vow error: {f}", .{err})) orelse
            errExit("no images for the window after the failed resize", .{});
    }
    {
        var err: vow.SetWindowBuffersError = undefined;
        gpu.setWindowBuffers(&err, .main, .{ .ids = &failed_resize_buffers, .explicit_sync = null }, .{}) catch
            errExit("vow error: {f}", .{err});
    }
    if (!gpu.windowReady(.main)) errExit("the window isn't ready after the failed resize", .{});
    gpu.submit(.main, .{});
    deadline.waitFor("the frame after the failed resize");
    expectCommit(compositor, failed_resize_buffers[0], .{ width, height });
    if (!gpu.frameRendered(.main)) errExit("the frame was committed but not rendered", .{});
    gpu.frameShown(.main);

    // a frame that loses the device, which the test layer reports through
    // the frame's submit, and the recovery FrameError.device_lost describes
    control.failNext("vkQueueSubmit", vk_error_device_lost);
    gpu.submit(.main, .{});
    deadline.waitFor("the frame that loses the device");
    while (true) {
        if (gpu.frameFailure(.main)) |failure| {
            if (failure.kind != .device_lost) errExit("vow error: {f}", .{failure});
            expectDeviceLostLog(gpu.impl.sop_pid);
            break;
        }
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        {
            var err: vow.DispatchError = undefined;
            gpu.dispatch(&err, .{}) catch errExit("vow error: {f}", .{err});
        }
    }
    deadline.waitFor("the recovery from the lost device");
    {
        var err: vow.DetachWindowError = undefined;
        gpu.detachWindow(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DestroyDeviceError = undefined;
        gpu.destroyDevice(&err, .{}) catch {
            // deinit kills sop, which logs where it's stuck
            if (err.kind == .timed_out) gpu.deinit(.{});
            errExit("vow error: {f}", .{err});
        };
    }
    createDevice(&gpu);
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, width, height, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.AttachWindowError = undefined;
        gpu.attachWindow(&err, .main, .{
            .width = width,
            .height = height,
            .handle = .{ .wayland = surface },
        }, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.NewWindowImagesError = undefined;
        _ = (gpu.newWindowImages(&err, .main, .{}) catch errExit("vow error: {f}", .{err})) orelse
            errExit("no images for the window on the new device", .{});
    }
    {
        var err: vow.SetWindowBuffersError = undefined;
        gpu.setWindowBuffers(&err, .main, .{ .ids = &recreated_buffers, .explicit_sync = null }, .{}) catch
            errExit("vow error: {f}", .{err});
    }
    if (!gpu.windowReady(.main)) errExit("the window isn't ready on the new device", .{});
    gpu.submit(.main, .{});
    deadline.waitFor("the first frame on the new device");
    expectCommit(compositor, recreated_buffers[0], .{ width, height });
    if (!gpu.frameRendered(.main)) errExit("the frame was committed but not rendered", .{});
    gpu.frameShown(.main);

    if (options.skip_gpu_stalls) {
        gpu.deinit(.{});
        return;
    }
    // Gpu.deinit with a frame the GPU never finishes
    control.stallNextSubmit();
    gpu.submit(.main, .{});
    deadline.waitFor("sop to stall the last frame");
    control.awaitAnswer(.stalled, "vkQueueSubmit");
    deadline.waitFor("Gpu.deinit with a frame stalled");
    gpu.deinit(.{ .timeout = .{ .millis = 200 } });
    const expected = "killing sop, stuck in deinit at the driver step await_gpu\n";
    if (std.mem.indexOf(u8, vow_log[0..vow_log_size], expected) == null) {
        errExit("vow didn't log sop waiting for the GPU at Gpu.deinit", .{});
    }
    var buffer: [64 * 1024]u8 = undefined;
    if (std.mem.indexOf(u8, sopLog(&buffer), "exiting, since vow is killing sop stuck here:\n") ==
        null)
    {
        errExit("sop's log has no stack after Gpu.deinit", .{});
    }
    validation.check(&failValidation);
    validation.stop();
}

fn failValidation() noreturn {
    errExit("sop broke Vulkan's rules", .{});
}

fn sopLog(buffer: *[64 * 1024]u8) []const u8 {
    return switch (linux.preadAll(sop_log, buffer, 0)) {
        .full => errExit("sop's log is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
}

/// sop logs where it found the device lost, its pid, which NVIDIA's kernel
/// driver names in its log of the fault, and what the driver says of it.
fn expectDeviceLostLog(sop_pid: std.os.linux.pid_t) void {
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLog(&buffer);
    var expected_buffer: [80]u8 = undefined;
    const expected = std.fmt.bufPrint(
        &expected_buffer,
        "error(sop): a submit found the device lost; sop's pid is {d}\n",
        .{sop_pid},
    ) catch unreachable;
    const found = std.mem.indexOf(u8, log, expected) orelse
        errExit("sop didn't log finding the device lost in a submit, with its pid", .{});
    const next = log[found + expected.len ..];
    for ([_][]const u8{
        "error(sop): VK_EXT_device_fault: ",
        "error(sop): vkGetDeviceFaultInfoEXT for its counts failed with ",
        "error(sop): the driver has no VK_EXT_device_fault to say why\n",
    }) |fault| {
        if (std.mem.startsWith(u8, next, fault)) break;
    } else errExit("sop didn't log what the driver says of the lost device", .{});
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

const vk_error_out_of_device_memory = -2;
const vk_error_device_lost = -4;

/// Stops sop in its main loop, so it takes nothing the test sends until
/// continueSopOnRequest. sop leaves the loop on its own to finish a frame, and
/// stays out after the commit the test reads, so a stop that lands outside it
/// is undone and tried again.
fn stopSop(gpu: *const vow.Gpu) void {
    deadline.waitFor("sop to stop in its main loop");
    while (true) {
        signalSop(gpu, .STOP);
        var info: std.os.linux.siginfo_t = undefined;
        const flags = std.os.linux.W.STOPPED | std.os.linux.W.NOWAIT;
        switch (std.os.linux.errno(std.os.linux.waitid(.PIDFD, gpu.impl.sop, &info, flags, null))) {
            .SUCCESS => {},
            else => |e| errExit("waitid failed, errno {d}", .{@backingInt(e)}),
        }
        switch (gpu.impl.shared.status.owner.load(.acquire)) {
            .idle => return,
            .operating, .operating_return_wanted => {},
            .request, .request_return_wanted => {
                errExit("sop is serving a request, with the test sending none", .{});
            },
            _ => |owner| errExit("sop's owner is {f}", .{owner}),
        }
        signalSop(gpu, .CONT);
        const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
            .SUCCESS, .INTR => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
}

fn signalSop(gpu: *const vow.Gpu, sig: std.os.linux.SIG) void {
    switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(gpu.impl.sop, sig, null, 0))) {
        .SUCCESS => {},
        else => |e| errExit("pidfd_send_signal failed, errno {d}", .{@backingInt(e)}),
    }
}

/// The bytes vow sent sop that sop hasn't read.
fn unreadRequestSize(gpu: *const vow.Gpu) c_int {
    var size: c_int = undefined;
    switch (std.os.linux.errno(std.os.linux.ioctl(
        gpu.fd(),
        std.os.linux.SIOCOUTQ,
        @intFromPtr(&size),
    ))) {
        .SUCCESS => {},
        else => |e| errExit("ioctl SIOCOUTQ failed, errno {d}", .{@backingInt(e)}),
    }
    return size;
}

/// Continues sop once vow sent it a request after stopSop.
fn continueSopOnRequest(gpu: *const vow.Gpu, size_before: c_int) void {
    while (unreadRequestSize(gpu) == size_before) {
        const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
            .SUCCESS, .INTR => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
    signalSop(gpu, .CONT);
}

/// sop goes on answering requests: a list of the devices.
fn listDevices(gpu: *vow.Gpu, what: [*:0]const u8) void {
    deadline.waitFor(what);
    const count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{&err});
    };
    for (0..count) |_| {
        const device = blk: {
            var read_err: vow.ReadDeviceError = undefined;
            break :blk gpu.readDevice(&read_err, .{}) catch
                errExit("vow error: {f}", .{read_err});
        };
        // the test's compositor names no GPU
        if (device.flags.display or device.flags.dma_buf) errExit(
            "{s} is flagged as the display's GPU, which the compositor didn't name",
            .{std.mem.sliceTo(&device.name, 0)},
        );
    }
    {
        var dealloc_err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&dealloc_err, .{}) catch errExit("vow error: {f}", .{dealloc_err});
    }
}

/// sop's frame on the compositor's end: attach of buffer, damage and commit.
fn expectCommit(compositor: std.os.linux.fd_t, buffer: u32, size: [2]u32) void {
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
    const expected = [13]u32{
        surface, 20 << 16 | 1, buffer, 0, 0, // attach at 0,0
        surface, 24 << 16 | 2, 0, 0, size[0], size[1], // damage of all of it
        surface, 8 << 16 | 6, // commit
    };
    if (!std.mem.eql(u32, &actual, &expected)) errExit(
        "sop sent {any}, not attach, damage and commit {any}",
        .{ actual, expected },
    );
}

/// On the best GPU sop lists: a discrete one, then an integrated one.
fn createDevice(gpu: *vow.Gpu) void {
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{&err});
    };
    var best: ?struct { index: u32, rank: u2 } = null;
    var without_sync_files = false;
    for (0..device_count) |index| {
        const device = blk: {
            var err: vow.ReadDeviceError = undefined;
            break :blk gpu.readDevice(&err, .{}) catch errExit("vow error: {f}", .{err});
        };
        if (device.missing != .nothing) continue;
        // without, sop waits in the driver for each frame, so a stalled one
        // holds sop
        if (!device.flags.sync_files) {
            without_sync_files = true;
            continue;
        }
        const rank: u2 = switch (device.type) {
            .discrete_gpu => 3,
            .integrated_gpu => 2,
            else => 1,
        };
        if (best == null or rank > best.?.rank) best = .{ .index = @intCast(index), .rank = rank };
    }
    const picked = best orelse {
        if (!without_sync_files) errExit("vow found no GPU it can use", .{});
        std.log.info("no device exports sync files, which stalling a frame needs", .{});
        gpu.deinit(.{});
        std.process.exit(0);
    };
    var attempt: u8 = 1;
    while (true) : (attempt += 1) {
        {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(
                &err,
                picked.index,
                &.{},
                .{ .timeout = .{ .millis = device_timeout_ms } },
            ) catch {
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
const test_validation = @import("validation");
const deadline = @import("deadline");
const layer_control = @import("layer_control");
const linux = @import("linux");
const options = @import("options");
