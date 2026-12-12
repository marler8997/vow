//! createDevice waits for the driver at most its timeout, and
//! startCreateDevice returns once sop has the request, its result coming
//! through dispatch. The test layer holds sop in vkCreateDevice, as a driver
//! that takes long does, and the test checks that:
//! - createDevice fails with timed_out once its timeout has passed, leaving
//!   the device to finish as after startCreateDevice;
//! - each call is API misuse in each of vow's states it isn't valid in, in
//!   particular every call that sends a request while the driver creates the
//!   device, since it would wait forever for a reply sop sends only after
//!   the driver (each call in a child process, which has to panic for API
//!   misuse saying so);
//! - extendTimeout waits longer, and once the layer lets sop go, dispatch
//!   takes the result;
//! - after startCreateDevice, timedOut says create_device once its timeout
//!   has passed;
//! - destroyDevice, with sop held the same way, fails with timed_out once
//!   its timeout has passed, leaving the device to go as after
//!   startDestroyDevice, and once the layer lets sop go, dispatch takes the
//!   result;
//! - Gpu.deinit returns with sop held there, as in a driver that never
//!   returns, and logs the driver step sop is at. sop's log then has the
//!   stack that sop is held on, scanned for return addresses, and unless sop
//!   is stripped, unwound to sop's call that hangs;
//! - with sop held there and every signal blocked, as in an uninterruptible
//!   wait in the kernel, Gpu.deinit logs the step and what the kernel shows
//!   of sop: the main thread asleep, and return addresses in sop's code;
//! - the same for sop held in destroyDevice;
//! - for each step of createDevice and destroyDevice, with the test layer
//!   hanging a driver call in it, Gpu.deinit logs that step;
//! - for each step of sop destroying its device at Gpu.deinit, with the test
//!   layer hanging a driver call in it, Gpu.deinit waits its timeout, logs
//!   that step, and kills sop, whose log has the stack it's held on;
//! - with the test layer failing a driver call there, vow logs how sop
//!   exited, and sop's log says which call failed;
//! - with the device lost there, sop exits without destroying it;
//! - a request whose driver call the test layer hangs fails with timed_out
//!   once its timeout passes, and a request, or a send without a reply,
//!   behind a hung image draw fails with timed_out once the draw's timeout
//!   passes, without vow sending it. Gpu.deinit then logs which wait ran out
//!   and what sop was doing, and sop's log has the stack it's held on;
//! - sop doesn't get fds the app opened without close-on-exec, at the
//!   number of a headless sop's display connection, or the first past the
//!   memfds;
//! - Gpu.deinit right after startCreateDevice or startDestroyDevice lets sop
//!   finish the request and exit, logging nothing;
//! - with dma-buf host memory, forced by failing the import probe, and a
//!   buffers dma-buf that mmap refuses, createDevice fails with mmap_dma_buf
//!   and so does startCreateDevice's result, without sop exiting, so the
//!   next createDevice succeeds;
//! - sop exits for API misuse on a frame with more passes than its
//!   configuration allows;
//! - sop exits on an image memfd shorter than the image's pixels, which a
//!   broken vow would send, rather than the GPU's copy into it being a SIGBUS
//!   in a driver thread;
//! - a Frame written while sop reads its frame is API misuse;
//! - sop exits for API misuse on a request that comes without vow claiming
//!   sop for it.
//! Built with safety off, it skips the API misuse checks, since misuse is
//! then undefined behavior. The test step builds it in every optimize mode,
//! with sop stripped and not. It needs no display server. With the argument
//! print-logs, it prints sop's log and vow's at the end, which it otherwise
//! prints only if it fails. With the argument validation, sop runs under the
//! validation layer, which has to report no error, and the test skips the
//! vkGetDeviceQueue case.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { main },
    .ImageId = enum { main },
    // one of each resource, so createDevice and destroyDevice take every step
    .ModuleId = enum { app },
}, .{
    .application_name = "create",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .images = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .modules = .{ .app = .{
        .buffers = &.{.{ .name = "data", .size = 16 }},
        .textures = &.{.{ .name = "texture", .width = 4, .height = 4, .format = .bgra8_unorm }},
        .samplers = &.{.{ .name = "sampler", .filter = .nearest }},
        .pipelines = &.{.{
            .name = "solid",
            .Push = SolidPush,
            .vertex_spirv = @embedFile("solid.vert.spv"),
            .fragment_spirv = @embedFile("solid.frag.spv"),
        }},
    } },
});

const SolidPush = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

pub const std_options: std.Options = .{ .logFn = logFn };
pub const panic = std.debug.FullPanic(panicFn);

/// Set in a child process that misuses vow on purpose.
var misuse_child = false;

/// In a misuse child, without the stack trace, whose debug info takes
/// seconds to load in each child.
fn panicFn(message: []const u8, first_trace_address: ?usize) noreturn {
    if (!misuse_child) std.debug.defaultPanic(message, first_trace_address);
    std.debug.print("panic: {s}\n", .{message});
    std.process.abort();
}

const Call = enum {
    loadVulkan,
    allocDeviceList,
    deallocDeviceList,
    readDevice,
    createDevice,
    startCreateDevice,
    destroyDevice,
    startDestroyDevice,
    attachWindow,
    detachWindow,
    resizeWindow,
    newWindowImages,
    setWindowBuffers,
    releaseWindowBuffer,
    presenting,
    windowReady,
    beginFrame,
    buffer,
    bufferAddress,
    submit,
    frameRendered,
    frameShown,
    frameFailure,
    createImage,
    destroyImage,
    beginImageFrame,
    drawImage,
    imageDrawn,
    imageFailure,
    imagePixels,

    fn validIn(call: Call, state: State) bool {
        return switch (call) {
            // they only read or write shared memory
            .windowReady, .beginFrame, .frameFailure, .beginImageFrame => true,
            .loadVulkan => state == .unloaded,
            .allocDeviceList,
            .deallocDeviceList,
            .readDevice,
            => state == .no_device or state == .created,
            .createDevice, .startCreateDevice => state == .no_device,
            else => state == .created,
        };
    }
};

/// vow's.
const State = enum { unloaded, no_device, creating, created, destroying };

/// Each call that's API misuse in state has to say so, in a child process,
/// and each that's valid in every state, which sends sop nothing, has to
/// work.
fn checkState(gpu: *vow.Gpu, state: State) void {
    for (std.enums.values(Call)) |call| {
        deadline.waitFor(@tagName(call));
        if (call.validIn(state)) {
            const always = for (std.enums.values(State)) |other| {
                if (!call.validIn(other)) break false;
            } else true;
            if (always) makeCall(gpu, call);
            continue;
        }
        if (!std.debug.runtime_safety) continue;
        expectMisuse(gpu, call, if (call == .loadVulkan) "with Vulkan loaded" else switch (state) {
            .unloaded => "before loadVulkan",
            .no_device => "with no device",
            .creating => "while the driver creates the device",
            .created => "with a device created",
            .destroying => "while the device is destroyed",
        });
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const layer_dir = args.next() orelse errExit("missing the test layer's directory", .{});
    const lib_dir = args.next() orelse errExit("missing a directory for a broken libvulkan", .{});
    var opt: struct { print_logs: bool = false, validation: bool = false } = .{};
    while (args.next()) |arg| {
        const flag = if (std.mem.eql(u8, arg, "print-logs"))
            &opt.print_logs
        else if (std.mem.eql(u8, arg, "validation"))
            &opt.validation
        else
            errExit("invalid argument '{s}'", .{arg});
        if (flag.*) errExit("argument '{s}' given twice", .{arg});
        flag.* = true;
    }
    // Alone it takes about 25 s on NVIDIA, as each sop it starts loads Vulkan
    // and creates a device. Beside the other tests it passed 60 s: NVIDIA's
    // kernel driver holds other processes' calls while it tears down a killed
    // sop, and this test kills dozens.
    deadline.start(.{ .seconds = 180, .on_expire = printLogs });
    createSopLog();
    control = .listen(printLogs);
    var validation: test_validation.Validation = undefined;
    if (opt.validation) validation.start(init.environ);
    const environ = control.environ(
        if (opt.validation) validation.environ(init.environ) else init.environ,
        layer_dir,
    );
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = initGpu(environ, &sop_read_buffer, &sop_write_buffer);
    checkState(&gpu, .unloaded);
    loadVulkan(&gpu);

    const index = pickDevice(&gpu);
    control.hangNext("vkCreateDevice", .{});
    deadline.waitFor("createDevice's timeout");
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{ .timeout = .{ .millis = 50 } })) {
            errExit("createDevice succeeded while sop is held", .{});
        } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{&err});
    }
    control.awaitAnswer(.hung, "vkCreateDevice");
    if (gpu.nextTimeoutMs() != 0) {
        errExit("nextTimeoutMs is {?d} past createDevice's timeout", .{gpu.nextTimeoutMs()});
    }
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createdDevice(&err) catch errExit("vow error: {f}", .{&err})) {
            errExit("createdDevice says created while sop is held", .{});
        }
    }
    checkState(&gpu, .creating);
    gpu.extendTimeout(.{ .millis = device_timeout_ms });
    if (gpu.timedOut()) |pending| errExit("timedOut says {t} after extendTimeout", .{pending});

    control.unstall();
    deadline.waitFor("the device's result once sop is let go");
    while (!awaitGpu(&gpu)) {}
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createdDevice(&err)) |created| {
            if (!created) {
                errExit("createdDevice says not created after dispatch took its result", .{});
            }
        } else |_| {
            // NVIDIA's vkCreateDevice sometimes fails with device_lost
            if (err.kind != .device_lost) errExit("vow error: {f}", .{&err});
            createDeviceRetrying(&gpu, index);
        }
    }
    if (gpu.nextTimeoutMs()) |ms| errExit("nextTimeoutMs is {d} with nothing pending", .{ms});
    checkState(&gpu, .created);
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    control.hangNext("vkDeviceWaitIdle", .{});
    deadline.waitFor("destroyDevice's timeout");
    {
        var err: vow.DestroyDeviceError = undefined;
        if (gpu.destroyDevice(&err, .{ .timeout = .{ .millis = 50 } })) {
            errExit("destroyDevice succeeded while sop is held", .{});
        } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{err});
    }
    control.awaitAnswer(.hung, "vkDeviceWaitIdle");
    if (gpu.timedOut() != .destroy_device) {
        errExit("timedOut says {?t} past destroyDevice's timeout", .{gpu.timedOut()});
    }
    if (gpu.destroyedDevice()) errExit("destroyedDevice says destroyed while sop is held", .{});
    checkState(&gpu, .destroying);
    gpu.extendTimeout(.{ .millis = device_timeout_ms });
    control.unstall();
    deadline.waitFor("the device destroyed once sop is let go");
    while (!awaitGpu(&gpu)) {}
    if (!gpu.destroyedDevice()) errExit("destroyedDevice says not destroyed after dispatch", .{});
    checkState(&gpu, .no_device);

    _ = pickDevice(&gpu);
    control.hangNext("vkCreateDevice", .{});
    {
        var err: vow.CreateDeviceError = undefined;
        gpu.startCreateDevice(&err, index, &.{}, .{ .timeout = .{ .millis = 50 } }) catch
            errExit("vow error: {f}", .{&err});
    }
    deadline.waitFor("sop to hold startCreateDevice");
    control.awaitAnswer(.hung, "vkCreateDevice");
    deadline.waitFor("startCreateDevice's timeout");
    if (awaitGpu(&gpu)) errExit("sop sent the device's result while held", .{});
    if (gpu.timedOut() != .create_device) {
        errExit("timedOut says {?t} past startCreateDevice's timeout", .{gpu.timedOut()});
    }
    deadline.waitFor("Gpu.deinit with sop held in vkCreateDevice");
    const sop_log_start = sopLogSize();
    gpu.deinit(.{});
    expectStep("createDevice", "vkCreateDevice");
    checkSopStack(sop_log_start, "vkCreateDevice");

    checkStuckSop(environ, &sop_read_buffer, &sop_write_buffer);
    checkStuckDestroyDevice(environ, &sop_read_buffer, &sop_write_buffer);
    for (&step_cases) |*case| {
        if (opt.validation and !case.under_validation) {
            std.log.info("{s}: skipped under the validation layer", .{case.step});
            continue;
        }
        if (options.skip_gpu_stalls and case.retired_renderer) {
            std.log.info("{s}: skipped, built with -Dskip-gpu-stalls", .{case.step});
            continue;
        }
        checkStep(environ, &sop_read_buffer, &sop_write_buffer, case);
    }
    checkFailedDeinit(environ, &sop_read_buffer, &sop_write_buffer);
    checkLostDeinit(environ, &sop_read_buffer, &sop_write_buffer);
    checkLostMarkers(environ, &sop_read_buffer, &sop_write_buffer);
    checkLostOnCreate(environ, &sop_read_buffer, &sop_write_buffer);
    checkTerminalSignals(environ, &sop_read_buffer, &sop_write_buffer);
    checkDeinitPending(environ, &sop_read_buffer, &sop_write_buffer);
    checkInheritedFds(environ, &sop_read_buffer, &sop_write_buffer);
    checkUnmappableBuffers(environ, &sop_read_buffer, &sop_write_buffer);
    checkCrash(environ, &sop_read_buffer, &sop_write_buffer);
    checkStackOverflow(environ, &sop_read_buffer, &sop_write_buffer);
    checkVulkanLoadError(environ, lib_dir, &sop_read_buffer, &sop_write_buffer);
    checkRequestTimeouts(environ, &sop_read_buffer, &sop_write_buffer);
    checkUnclaimedRequest(environ, &sop_read_buffer, &sop_write_buffer);
    checkBadFrame(environ, &sop_read_buffer, &sop_write_buffer);
    checkShortMemfd(environ, &sop_read_buffer, &sop_write_buffer);
    if (std.debug.runtime_safety) checkFrameInFlight(environ, &sop_read_buffer, &sop_write_buffer);
    if (opt.print_logs) printLogs();
    if (opt.validation) {
        validation.check(&failValidation);
        validation.stop();
    }
}

fn failValidation() noreturn {
    errExit("sop broke Vulkan's rules", .{});
}

const request_timeout_ms = 500;
const request_timeout_text = std.fmt.comptimePrint("{d}", .{request_timeout_ms});

/// For each case, with the test layer holding sop, a call that waits for sop
/// fails with timed_out once its timeout_ms passes, and Gpu.deinit logs
/// the request and what sop is doing, then kills sop, whose log has the stack
/// it's held on.
fn checkRequestTimeouts(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    {
        var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
        loadVulkan(&gpu);
        control.hangNext("vkEnumeratePhysicalDevices", .{});
        deadline.waitFor("allocDeviceList's request timeout");
        const sop_log_start = sopLogSize();
        {
            var err: vow.AllocDeviceListError = undefined;
            _ = gpu.allocDeviceList(&err, .{ .timeout = .{ .millis = request_timeout_ms } }) catch
                expectTimedOut(vow.AllocDeviceListError, &err, .reply);
        }
        killTimedOut(
            &gpu,
            sop_log_start,
            "didn't reply within " ++ request_timeout_text ++
                " ms, handling the request alloc_device_list",
            "vkEnumeratePhysicalDevices",
        );
    }
    {
        var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
        control.hangNext("vkCreateCommandPool", .{});
        deadline.waitFor("createImage's request timeout");
        const sop_log_start = sopLogSize();
        {
            var err: vow.CreateImageError = undefined;
            gpu.createImage(
                &err,
                .main,
                4,
                4,
                .{ .timeout = .{ .millis = request_timeout_ms } },
            ) catch expectTimedOut(vow.CreateImageError, &err, .reply);
        }
        killTimedOut(
            &gpu,
            sop_log_start,
            "didn't reply within " ++ request_timeout_text ++
                " ms, handling the request create_image",
            "vkCreateCommandPool",
        );
    }
    {
        var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
        {
            var err: vow.CreateImageError = undefined;
            gpu.createImage(&err, .main, 4, 4, .{}) catch errExit("vow error: {f}", .{err});
        }
        control.hangNext("vkDestroyCommandPool", .{});
        deadline.waitFor("destroyImage's request timeout");
        const sop_log_start = sopLogSize();
        {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImage(&err, .main, .{ .timeout = .{ .millis = request_timeout_ms } }) catch
                expectTimedOut(vow.DestroyImageError, &err, .reply);
        }
        killTimedOut(
            &gpu,
            sop_log_start,
            "didn't reply within " ++ request_timeout_text ++
                " ms, handling the request destroy_image",
            "vkDestroyCommandPool",
        );
    }
    {
        const sop_log_start = sopLogSize();
        var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
        const held = holdImageDraw(&gpu);
        deadline.waitFor("allocDeviceList behind an image draw");
        {
            var err: vow.AllocDeviceListError = undefined;
            _ = gpu.allocDeviceList(&err, .{}) catch
                expectTimedOut(vow.AllocDeviceListError, &err, .return_for_request);
        }
        killTimedOut(&gpu, sop_log_start, held.alloc_device_list, "vkResetFences");
    }
    {
        const sop_log_start = sopLogSize();
        var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
        const held = holdImageDraw(&gpu);
        deadline.waitFor("deallocDeviceList behind an image draw");
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .{}) catch
                expectTimedOut(vow.DeallocDeviceListError, &err, .return_for_request);
        }
        killTimedOut(&gpu, sop_log_start, held.dealloc_device_list, "vkResetFences");
    }
}

/// A request that comes without vow claiming sop for it, which only a bug in
/// vow or something else writing to sop's socket sends, has to make sop exit
/// for API misuse.
fn checkUnclaimedRequest(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const sop_log_start = sopLogSize();
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    // proto's load_vulkan request, with no payload
    const request = [_]u8{0};
    if (linux.writeAll(gpu.fd(), &request)) |incomplete| {
        errExit("write to sop's socket failed, errno {d}", .{@backingInt(incomplete.errno)});
    }
    deadline.waitFor("sop to exit for the unclaimed request");
    var byte: [1]u8 = undefined;
    switch (linux.read(gpu.fd(), &byte)) {
        .size => |size| if (size != 0) errExit("sop answered an unclaimed request", .{}),
        .errno => |e| errExit("read from sop's socket failed, errno {d}", .{@backingInt(e)}),
    }
    gpu.deinit(.{});
    var buffer: [64 * 1024]u8 = undefined;
    const expected = "the app misused vow's API: the request load_vulkan while vow has sop " ++
        "idle, not claimed for a request";
    const log = sopLogSince(sop_log_start, &buffer);
    if (std.mem.indexOf(u8, log, expected) == null) {
        errExit("sop's log doesn't have '{s}', but this:\n{s}", .{ expected, log });
    }
}

/// A frame with more passes than its configuration allows, which only a bug
/// in vow or something else writing to the shared memory makes, has to make
/// sop exit for API misuse.
fn checkBadFrame(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const sop_log_start = sopLogSize();
    var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .{}) catch errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginImageFrame(.main);
    frame.impl.shared.counts.pass_count = @intCast(frame.impl.shared.passes.len + 1);
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("sop to exit for the bad frame");
    var byte: [1]u8 = undefined;
    switch (linux.read(gpu.fd(), &byte)) {
        .size => |size| if (size != 0) errExit("sop sent something for a bad frame", .{}),
        .errno => |e| errExit("read from sop's socket failed, errno {d}", .{@backingInt(e)}),
    }
    gpu.deinit(.{});
    var buffer: [64 * 1024]u8 = undefined;
    const expected = "the app misused vow's API: a frame for image 0 with 2 passes, but its " ++
        "configuration allows 1";
    const log = sopLogSince(sop_log_start, &buffer);
    if (std.mem.indexOf(u8, log, expected) == null) {
        errExit("sop's log doesn't have '{s}', but this:\n{s}", .{ expected, log });
    }
}

fn checkShortMemfd(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const sop_log_start = sopLogSize();
    var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
    if (gpu.impl.state.created.host_memory == .dma_buf) {
        std.log.info("short memfd: skipped, sop's renderer exports the image's memory", .{});
        return gpu.deinit(.{});
    }
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    // vow keeps the memfd at its largest image, so it doesn't grow it again
    switch (linux.ftruncate(gpu.image_memfds[0].fd, 0)) {
        .SUCCESS => {},
        else => |e| errExit("ftruncate of the image's memfd failed, errno {d}", .{@backingInt(e)}),
    }
    {
        var err: vow.CreateImageError = undefined;
        if (gpu.createImage(&err, .main, 4, 4, .{})) {
            errExit("createImage succeeded with its memfd short", .{});
        } else |_| if (err.kind != .sop_exited) errExit("vow error: {f}", .{err});
    }
    gpu.deinit(.{});
    var buffer: [64 * 1024]u8 = undefined;
    const expected = "the app's memfd for image 0 is 0 bytes, not ";
    const log = sopLogSince(sop_log_start, &buffer);
    if (std.mem.indexOf(u8, log, expected) == null) {
        errExit("sop's log doesn't have '{s}', but this:\n{s}", .{ expected, log });
    }
}

/// A Frame written after drawImage, until the draw finishes, is API misuse:
/// sop reads the frame then.
fn checkFrameInFlight(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .{}) catch errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginImageFrame(.main);
    frame.pass(.{ 0, 0, 1, 1 });
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    // without dispatch, vow has the image drawing
    expectPanic(&gpu, .{ .pass = &frame }, "panic: API misuse: a Frame written while sop " ++
        "reads its frame");
    gpu.deinit(.{});
}

fn initDevice(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) vow.Gpu {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    createDeviceRetrying(&gpu, pickDevice(&gpu));
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    return gpu;
}

/// What vow logs at Gpu.deinit, for a call that timed out behind an image
/// draw.
const HeldDraw = struct {
    alloc_device_list: []const u8,
    dealloc_device_list: []const u8,
};

/// Has the test layer hold sop where it finishes an image's draw, whose
/// timeout is request_timeout_ms. sop finishes the draw in the request when
/// the submit gives it no sync file: on a device without sync files, or when
/// the work is done by the export, as it can be on a CPU renderer.
fn holdImageDraw(gpu: *vow.Gpu) HeldDraw {
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .{}) catch errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginImageFrame(.main);
    frame.pass(.{ 0, 0, 1, 1 });
    control.hangNext("vkResetFences", .{});
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{ .timeout = .{ .millis = request_timeout_ms } }) catch
            errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("sop held finishing the image's draw");
    control.awaitAnswer(.hung, "vkResetFences");
    const in_request = switch (gpu.impl.shared.status.owner.load(.acquire)) {
        .request, .request_return_wanted => true,
        .operating, .operating_return_wanted => false,
        .idle => errExit("sop is idle, hung in vkResetFences", .{}),
        _ => |owner| errExit("sop's owner is {f}", .{owner}),
    };
    if (in_request) {
        std.log.info("sop finished the image's draw in its request, so a request behind " ++
            "the draw's finish in the main loop isn't checked", .{});
        return .{
            .alloc_device_list = "has been handling the request draw_image for over " ++ request_timeout_text ++ " ms, " ++
                "holding up alloc_device_list",
            .dealloc_device_list = "has been handling the request draw_image for over " ++ request_timeout_text ++ " ms, " ++
                "holding up dealloc_device_list",
        };
    }
    return .{
        .alloc_device_list = "has been finishing image 0's draw for over " ++ request_timeout_text ++ " ms, holding up " ++
            "alloc_device_list",
        .dealloc_device_list = "has been finishing image 0's draw for over " ++ request_timeout_text ++ " ms, holding up " ++
            "dealloc_device_list",
    };
}

fn expectTimedOut(
    comptime Error: type,
    err: *const Error,
    wait: enum { reply, return_for_request },
) void {
    if (err.kind != .timed_out or err.message != .sop_timed_out or
        !std.mem.eql(u8, @tagName(err.message.sop_timed_out.wait), @tagName(wait)))
    {
        errExit("vow error, not a timeout of the {t}: {f}", .{ wait, err });
    }
    const ms = err.message.sop_timed_out.ms;
    if (ms != request_timeout_ms) {
        errExit("vow's timeout error says {d} ms, not {d}", .{ ms, request_timeout_ms });
    }
}

/// Calls Gpu.deinit on gpu, whose call timed out with the test layer holding
/// sop in function, and checks that vow logs "killing sop, which " then
/// timed_out.
/// sop_log_start is from before the call that timed out, which had sop log
/// its stack.
fn killTimedOut(
    gpu: *vow.Gpu,
    sop_log_start: u63,
    timed_out: []const u8,
    function: []const u8,
) void {
    const vow_log_start = vow_log_size;
    deadline.waitFor("Gpu.deinit after a request timed out");
    gpu.deinit(.{});
    var buffer: [256]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buffer,
        "killing sop, which {s}\n",
        .{timed_out},
    ) catch unreachable;
    if (std.mem.indexOfPos(u8, vow_log[0..vow_log_size], vow_log_start, line) == null) {
        errExit("vow didn't log '{s}', but this:\n{s}", .{
            line[0 .. line.len - 1],
            vow_log[vow_log_start..vow_log_size],
        });
    }
    checkSopStack(sop_log_start, function);
}

/// With the device lost, which the test layer reports through the marker sop
/// submits at Gpu.deinit, sop has to exit without destroying the device:
/// nothing of it is on the GPU, and freeing it waits on the driver. The test
/// layer hangs the call that destroying it starts with, so a sop that goes
/// on takes Gpu.deinit's timeout.
fn checkLostDeinit(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const sop_log_start = sopLogSize();
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    createDeviceRetrying(&gpu, pickDevice(&gpu));
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    if (std.mem.indexOf(u8, sopLogSince(sop_log_start, &buffer), "as sync files") != null) {
        std.log.info("this device has no sync files, so sop submits no marker at Gpu.deinit", .{});
        gpu.deinit(.{});
        return;
    }
    control.failNext("vkQueueSubmit", vk_error_device_lost);
    control.hangNext("vkDeviceWaitIdle", .{});
    deadline.waitFor("Gpu.deinit with the device lost");
    const vow_log_start = vow_log_size;
    gpu.deinit(.{ .timeout = .{ .millis = deinit_timeout_ms } });
    const timeout = "sop didn't destroy its device and exit within";
    if (std.mem.indexOfPos(u8, vow_log[0..vow_log_size], vow_log_start, timeout) != null) {
        errExit("sop went on destroying the lost device at Gpu.deinit", .{});
    }
    const lost = "the device is lost, so sop exits without destroying it";
    if (std.mem.indexOf(u8, sopLogSince(sop_log_start, &buffer), lost) == null) {
        errExit("sop's log doesn't say it found the device lost at Gpu.deinit", .{});
    }
}

/// With the device lost, which the test layer reports through the markers
/// that destroyImage's retired renderer and destroyDevice submit, both calls
/// have to succeed. Under the validation layer, sop has to free each
/// marker's fence and semaphore only once a wait says the device is idle.
fn checkLostMarkers(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
    if (!failImageDrawAfterSubmit(&gpu)) {
        std.log.info("this device has no sync files, so sop submits no markers", .{});
        gpu.deinit(.{});
        return;
    }
    control.failNext("vkQueueSubmit", vk_error_device_lost);
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    control.failNext("vkQueueSubmit", vk_error_device_lost);
    {
        var err: vow.DestroyDeviceError = undefined;
        gpu.destroyDevice(&err, .{}) catch {
            // deinit kills sop, which logs where it's stuck
            if (err.kind == .timed_out) gpu.deinit(.{});
            errExit("vow error: {f}", .{err});
        };
    }
    gpu.deinit(.{});
}

/// sop's log past start.
/// vkCreateDevice losing the device, as NVIDIA's does now and then (TODO's
/// first entry). sop's log has to name the call, with its pid, which the
/// kernel's Xid line names, and the same sop has to create the device after.
fn checkLostOnCreate(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = pickDevice(&gpu);
    const sop_log_start = sopLogSize();
    control.failNext("vkCreateDevice", vk_error_device_lost);
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{
            .timeout = .{ .millis = device_timeout_ms },
        })) {
            errExit("createDevice succeeded with vkCreateDevice losing the device", .{});
        } else |_| if (err.kind != .device_lost) errExit("vow error: {f}", .{&err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLogSince(sop_log_start, &buffer);
    const expected = "error(sop): vkCreateDevice found the device lost after ";
    const start = std.mem.indexOf(u8, log, expected) orelse
        errExit("sop didn't log vkCreateDevice losing the device", .{});
    const line = log[start .. std.mem.indexOfScalarPos(u8, log, start, '\n') orelse log.len];
    var pid_buffer: [32]u8 = undefined;
    const pid = std.fmt.bufPrint(&pid_buffer, "; sop's pid is {d}", .{gpu.impl.sop_pid}) catch
        unreachable;
    if (!std.mem.endsWith(u8, line, pid)) {
        errExit("sop logged '{s}' for vkCreateDevice losing the device, not its pid", .{line});
    }
    createDeviceRetrying(&gpu, index);
    gpu.deinit(.{});
}

/// The signals a terminal sends the app's whole process group, such as
/// Ctrl-C's, can't end or stop sop, or it would skip destroying its device.
/// sop crashing in code without unwind information, as in a driver: vow has to
/// say sop exited, and sop's log has to name the fault and the mapping it's in.
fn checkCrash(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = pickDevice(&gpu);
    const sop_log_start = sopLogSize();
    control.crashNext("vkCreateDevice");
    deadline.waitFor("createDevice to fail with sop crashed");
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{ .timeout = .{ .millis = device_timeout_ms } })) {
            errExit("createDevice succeeded with sop crashed in vkCreateDevice", .{});
        } else |_| if (err.kind != .sop_exited) errExit("vow error: {f}", .{&err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLogSince(sop_log_start, &buffer);
    for ([_][]const u8{
        "Segmentation fault at address 0x38\n",
        "/memfd:vow-test-crash (deleted)\n",
        "words on the stack that point just past a call, innermost first:\n",
    }) |expected| {
        if (std.mem.indexOf(u8, log, expected) == null) {
            errExit("sop's log after its crash has no '{s}'", .{expected[0 .. expected.len - 1]});
        }
    }
    gpu.deinit(.{});
}

/// A stack overflow on a thread the driver started: sop gives each such
/// thread a signal stack, so its log still has the trace.
fn checkStackOverflow(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = pickDevice(&gpu);
    const sop_log_start = sopLogSize();
    control.overflowNext("vkCreateDevice");
    deadline.waitFor("createDevice to fail with a driver thread's stack overflowed");
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{ .timeout = .{ .millis = device_timeout_ms } })) {
            errExit("createDevice succeeded with a driver thread's stack overflowed", .{});
        } else |_| if (err.kind != .sop_exited) errExit("vow error: {f}", .{&err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLogSince(sop_log_start, &buffer);
    for ([_][]const u8{
        "Segmentation fault at address 0x",
        "words on the stack that point just past a call, innermost first:\n",
    }) |expected| {
        if (std.mem.indexOf(u8, log, expected) == null) {
            errExit("sop's log after a stack overflow has no '{s}'", .{std.mem.trimEnd(u8, expected, "\n")});
        }
    }
    gpu.deinit(.{});
}

fn checkTerminalSignals(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    for ([_]std.os.linux.SIG{ .INT, .QUIT, .TSTP, .HUP, .TERM }) |sig| {
        switch (std.os.linux.errno(std.os.linux.kill(gpu.impl.sop_pid, sig))) {
            .SUCCESS => {},
            else => |e| errExit("kill of sop with {t} failed, errno {d}", .{
                sig,
                @backingInt(e),
            }),
        }
    }
    deadline.waitFor("createDevice after the terminal's signals");
    createDeviceRetrying(&gpu, pickDevice(&gpu));
    const vow_log_start = vow_log_size;
    gpu.deinit(.{ .timeout = .{ .millis = device_timeout_ms } });
    if (vow_log_size != vow_log_start) {
        errExit("vow logged '{s}' at Gpu.deinit after the terminal's signals", .{
            vow_log[vow_log_start..vow_log_size],
        });
    }
}

fn checkInheritedFds(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    // in a child, whose copies of the test's own fds at the numbers can go
    const pid = switch (linux.fork()) {
        .child => {
            inheritedFdsChild(environ, sop_read_buffer, sop_write_buffer);
            std.os.linux.exit_group(0);
        },
        .parent => |pid| pid,
        .parent_errno => |e| errExit("fork failed, errno {d}", .{@backingInt(e)}),
    };
    const status = switch (linux.waitpid(.block, pid)) {
        .status => |status| status,
        .errno => |e| errExit("waitpid failed, errno {d}", .{@backingInt(e)}),
    };
    if (!std.os.linux.W.IFEXITED(status) or std.os.linux.W.EXITSTATUS(status) != 0) {
        errExit("the inherited fds check failed, status 0x{x}", .{status});
    }
}

fn inheritedFdsChild(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const name = "vow-test-inherited";
    const inherited = switch (linux.memfdCreate(name, .{ .CLOEXEC = false })) {
        .fd => |fd| fd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
    // its one window's memfd and one image's
    const past_memfds = proto.fds.window_base + 2;
    for ([_]std.os.linux.fd_t{ proto.fds.display, past_memfds }) |fd| {
        switch (linux.dup2(inherited, fd)) {
            .SUCCESS => {},
            else => |e| errExit("dup2 to fd {d} failed, errno {d}", .{ fd, @backingInt(e) }),
        }
    }
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    var dir_path_buffer: [64]u8 = undefined;
    const dir_path = std.fmt.bufPrintSentinel(
        &dir_path_buffer,
        "/proc/{d}/fd",
        .{gpu.impl.sop_pid},
        0,
    ) catch unreachable;
    const dir = switch (linux.open(.cwd, dir_path, .{ .DIRECTORY = true }, 0)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open of {s} failed, errno {d}", .{ dir_path, @backingInt(e) }),
    };
    var buffer: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) =
        undefined;
    var entries: linux.DirIterator = .{ .fd = dir, .buf = &buffer };
    while (true) switch (entries.next()) {
        .entry => |entry| {
            var target: [128]u8 = undefined;
            const link = switch (linux.readlink(.fromFd(dir), entry.name, &target)) {
                .target => |link| link,
                // one of sop's own, closed since the listing
                .errno => |e| if (e == .NOENT) continue else errExit(
                    "readlink of sop's fd {s} failed, errno {d}",
                    .{ entry.name, @backingInt(e) },
                ),
            };
            if (std.mem.indexOf(u8, link, name) != null) {
                errExit("sop has the app's fd at its fd {s}", .{entry.name});
            }
        },
        .end => break,
        .errno => |e| errExit("getdents64 of {s} failed, errno {d}", .{ dir_path, @backingInt(e) }),
    };
    linux.close(.ignore_flush_error, dir);
    gpu.deinit(.{});
}

/// Gpu.deinit right after startCreateDevice, and right after
/// startDestroyDevice, lets sop finish the request, destroy its device and
/// exit, so vow logs nothing.
fn checkDeinitPending(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    for ([_]vow.Pending{ .create_device, .destroy_device }) |pending| {
        var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
        loadVulkan(&gpu);
        const index = pickDevice(&gpu);
        switch (pending) {
            .create_device => {
                var err: vow.CreateDeviceError = undefined;
                gpu.startCreateDevice(
                    &err,
                    index,
                    &.{},
                    .{ .timeout = .{ .millis = device_timeout_ms } },
                ) catch errExit("vow error: {f}", .{&err});
            },
            .destroy_device => {
                createDeviceRetrying(&gpu, index);
                {
                    var err: vow.DeallocDeviceListError = undefined;
                    gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
                }
                var err: vow.DestroyDeviceError = undefined;
                gpu.startDestroyDevice(&err, .{ .timeout = .{ .millis = device_timeout_ms } }) catch
                    errExit("vow error: {f}", .{err});
            },
        }
        deadline.waitFor(switch (pending) {
            .create_device => "Gpu.deinit right after startCreateDevice",
            .destroy_device => "Gpu.deinit right after startDestroyDevice",
        });
        const vow_log_start = vow_log_size;
        gpu.deinit(.{ .timeout = .{ .millis = device_timeout_ms } });
        if (vow_log_size != vow_log_start) {
            errExit("vow logged '{s}' at Gpu.deinit with {t} pending", .{
                vow_log[vow_log_start..vow_log_size],
                pending,
            });
        }
    }
}

fn checkUnmappableBuffers(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = pickDevice(&gpu);
    for ([_]enum { createDevice, startCreateDevice }{ .createDevice, .startCreateDevice }) |call| {
        // the probe's is createDevice's first vkAllocateMemory
        control.failNext("vkAllocateMemory", vk_error_invalid_external_handle);
        control.unmappableNextMemoryFd();
        var attempt: u8 = 1;
        while (true) : (attempt += 1) {
            var err: vow.CreateDeviceError = undefined;
            const created = switch (call) {
                .createDevice => if (gpu.createDevice(
                    &err,
                    index,
                    &.{},
                    .{ .timeout = .{ .millis = device_timeout_ms } },
                )) true else |_| false,
                .startCreateDevice => blk: {
                    gpu.startCreateDevice(
                        &err,
                        index,
                        &.{},
                        .{ .timeout = .{ .millis = device_timeout_ms } },
                    ) catch errExit("vow error: {f}", .{&err});
                    deadline.waitFor("startCreateDevice with the buffers unmappable");
                    // the dispatch that takes the create's reply leaves sop's
                    // destroy of the device to come
                    while (true) {
                        while (!awaitGpu(&gpu)) {}
                        if (gpu.createdDevice(&err)) |created| {
                            if (created) break :blk true;
                        } else |_| break :blk false;
                    }
                },
            };
            if (created) errExit("{t} succeeded with the buffers' dma-buf unmappable", .{call});
            switch (err.message) {
                .mmap_dma_buf => break,
                // NVIDIA's vkCreateDevice sometimes fails with device_lost
                // before sop takes the test's commands
                .vkCreateDevice => if (err.kind == .device_lost and attempt < 3) continue,
                .no_shared_memory => {
                    std.log.info("this device doesn't export dma-bufs, so vow can't map them", .{});
                    gpu.deinit(.{ .timeout = .{ .millis = device_timeout_ms } });
                    return;
                },
                else => {},
            }
            errExit("{t}: vow error: {f}", .{ call, &err });
        }
        checkState(&gpu, .no_device);
    }
    createDeviceRetrying(&gpu, index);
    const vow_log_start = vow_log_size;
    gpu.deinit(.{ .timeout = .{ .millis = device_timeout_ms } });
    if (vow_log_size != vow_log_start) {
        errExit("vow logged '{s}' at Gpu.deinit after the buffers were unmappable", .{
            vow_log[vow_log_start..vow_log_size],
        });
    }
}

/// sop failing to load libvulkan.so.1, here an empty file that sop's dynamic
/// linker finds first, has to give the app the loader's error.
fn checkVulkanLoadError(
    environ: std.process.Environ,
    lib_dir: []const u8,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var path_buffer: [layer_control.path_size]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/libvulkan.so.1", .{lib_dir}, 0) catch
        errExit("{s} is too long a path", .{lib_dir});
    const fd = switch (linux.open(.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
    }, 0o644)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    switch (linux.close(.any, fd)) {
        .SUCCESS => {},
        else => |e| errExit("close of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    }
    var gpu = initGpu(withLibraryPath(environ, lib_dir), sop_read_buffer, sop_write_buffer);
    var message_buffer: [512]u8 = undefined;
    const message = blk: {
        var err: vow.LoadVulkanError = undefined;
        if (gpu.loadVulkan(&err, .{})) {
            errExit("loadVulkan succeeded with an empty libvulkan.so.1", .{});
        } else |_| if (err.kind != .no_vulkan) errExit("vow error: {f}", .{err});
        break :blk std.fmt.bufPrint(&message_buffer, "{f}", .{err}) catch
            errExit("loadVulkan's error is over {d} bytes", .{message_buffer.len});
    };
    var expected_buffer: [layer_control.path_size + 64]u8 = undefined;
    const expected = std.fmt.bufPrint(
        &expected_buffer,
        "sop couldn't load libvulkan.so.1: {s}: file too short",
        .{path},
    ) catch unreachable;
    if (!std.mem.eql(u8, message, expected)) {
        errExit("loadVulkan's error is '{s}', not '{s}'", .{ message, expected });
    }
    gpu.deinit(.{});
}

/// environ, with LD_LIBRARY_PATH set to dir alone.
fn withLibraryPath(environ: std.process.Environ, dir: []const u8) std.process.Environ {
    var count: usize = 0;
    for (environ.block.slice) |maybe_entry| {
        const entry = std.mem.span(maybe_entry.?);
        if (std.mem.startsWith(u8, entry, "LD_LIBRARY_PATH=")) continue;
        if (count == library_environ.len - 1) errExit("over {d} environment variables", .{count});
        library_environ[count] = entry.ptr;
        count += 1;
    }
    library_environ[count] = (std.fmt.bufPrintSentinel(
        &library_path_variable,
        "LD_LIBRARY_PATH={s}",
        .{dir},
        0,
    ) catch errExit("{s} is too long a path", .{dir})).ptr;
    library_environ[count + 1] = null;
    return .{ .block = .{ .slice = library_environ[0 .. count + 1 :null] } };
}

var library_environ: [1024:null]?[*:0]const u8 = undefined;
var library_path_variable: [layer_control.path_size + 16]u8 = undefined;

fn sopLogSince(start: u63, buffer: []u8) []const u8 {
    return switch (linux.preadAll(sop_log, buffer, start)) {
        .full => errExit("sop's log is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
}

/// With the test layer failing a driver call while sop destroys its device
/// at Gpu.deinit, vow's log has to say how sop exited, and sop's log the call
/// that failed.
fn checkFailedDeinit(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    createDeviceRetrying(&gpu, pickDevice(&gpu));
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    control.failNext("vkDeviceWaitIdle", vk_error_out_of_device_memory);
    deadline.waitFor("Gpu.deinit with vkDeviceWaitIdle failing");
    const sop_log_start = sopLogSize();
    const vow_log_start = vow_log_size;
    gpu.deinit(.{ .timeout = .{ .millis = device_timeout_ms } });
    const expected = "sop exited with code 1 at Gpu.deinit; sop's log says why\n";
    if (std.mem.indexOfPos(u8, vow_log[0..vow_log_size], vow_log_start, expected) == null) {
        errExit("vow didn't log sop's failed exit at Gpu.deinit", .{});
    }
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLogSince(sop_log_start, &buffer);
    const failure = "vkDeviceWaitIdle of a destroyed device failed with " ++
        "error_out_of_device_memory";
    if (std.mem.indexOf(u8, log, failure) == null) {
        errExit("sop's log doesn't say vkDeviceWaitIdle failed at Gpu.deinit", .{});
    }
}

fn initGpu(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) vow.Gpu {
    var err: vow.InitError = undefined;
    return vow.Gpu.init(&err, .{
        .environ = environ,
        .display = .headless,
        .sop_stderr = .{ .fd = sop_log },
        .sop_log_level = .info,
        .sop_read_buffer = sop_read_buffer,
        .sop_write_buffer = sop_write_buffer,
    }) catch errExit("vow error: {f}", .{err});
}

fn loadVulkan(gpu: *vow.Gpu) void {
    {
        var err: vow.LoadVulkanError = undefined;
        // NVIDIA's kernel driver tearing down a sop the last case killed holds up
        // vkCreateInstance: a sop held there waited in os_acquire_rwlock_write
        gpu.loadVulkan(&err, .{ .timeout = .{ .millis = device_timeout_ms } }) catch
            errExit("vow error: {f}", .{err});
    }
    control.accept();
}

/// The test layer in the current sop, which stands in for a driver that hangs.
var control: layer_control.Control = undefined;

fn checkStuckSop(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = pickDevice(&gpu);
    control.hangNext("vkCreateDevice", .{ .block_signals = true });
    {
        var err: vow.CreateDeviceError = undefined;
        gpu.startCreateDevice(&err, index, &.{}, .{ .timeout = .{ .millis = 50 } }) catch
            errExit("vow error: {f}", .{&err});
    }
    deadline.waitFor("sop to hold startCreateDevice with every signal blocked");
    control.awaitAnswer(.hung, "vkCreateDevice");
    deadline.waitFor("Gpu.deinit with sop's signals blocked");
    const sop_pid = gpu.impl.sop_pid;
    gpu.deinit(.{});
    expectStep("createDevice", "vkCreateDevice");

    const log = vow_log[0..vow_log_size];
    if (std.mem.indexOf(u8, log, "sop didn't print its stack") == null) {
        errExit("vow logged nothing about the stuck sop", .{});
    }
    // the layer holds sop's main thread asleep in recv
    {
        var buffer: [64]u8 = undefined;
        const main_thread = std.fmt.bufPrint(&buffer, "sop thread {d} (", .{sop_pid}) catch
            unreachable;
        const start = std.mem.indexOf(u8, log, main_thread) orelse
            errExit("vow logged no line for sop's main thread", .{});
        const line = log[start..std.mem.indexOfScalarPos(u8, log, start, '\n').?];
        if (std.mem.indexOf(u8, line, ": state S, waiting in ") == null or
            std.mem.indexOf(u8, line, ", syscall ") == null)
        {
            errExit("vow logged '{s}' for sop's main thread, held asleep", .{line});
        }
    }
    if (!hasReturnAddressInSop(log)) errExit("vow logged no return address in sop's code", .{});
}

/// Gpu.deinit with sop held in destroyDevice, where it hangs on the GPU.
fn checkStuckDestroyDevice(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = pickDevice(&gpu);
    deadline.waitFor("createDevice before holding destroyDevice");
    createDeviceRetrying(&gpu, index);
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    control.hangNext("vkDeviceWaitIdle", .{});
    {
        var err: vow.DestroyDeviceError = undefined;
        gpu.startDestroyDevice(&err, .{ .timeout = .{ .millis = 50 } }) catch
            errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("sop to hold startDestroyDevice");
    control.awaitAnswer(.hung, "vkDeviceWaitIdle");
    deadline.waitFor("Gpu.deinit with sop held in destroyDevice");
    const sop_log_start = sopLogSize();
    gpu.deinit(.{});
    expectStep("destroyDevice", "vkDeviceWaitIdle");
    checkSopStack(sop_log_start, "vkDeviceWaitIdle");
}

/// A driver call to hang in one step of createDevice, destroyDevice, or sop
/// destroying its device at Gpu.deinit.
const StepCase = struct {
    request: enum { createDevice, destroyDevice, deinit },
    /// The first call of function in the request is in step.
    function: [:0]const u8,
    step: []const u8,
    /// Fails first, with VK_ERROR_OUT_OF_DEVICE_MEMORY, for createDevice's
    /// cleanup.
    fail: ?[]const u8 = null,
    /// Whether sop makes the call on every device. On one that doesn't take
    /// the step, the request's result comes, and the test says so.
    on_every_device: bool = true,
    /// destroyDevice has a renderer to free: a destroyed image's, whose draw
    /// failed after its submit, kept until the GPU finishes a marker the test
    /// layer stalls, and unstalls once destroyDevice starts.
    retired_renderer: bool = false,
    /// Gpu.deinit has a renderer to free: a created image's.
    live_image: bool = false,
    /// The validation layer, above the test layer, makes the call itself in
    /// an earlier step, which the hang would catch instead.
    under_validation: bool = true,
};

/// Long enough for sop's work before the hung call, beside the other tests.
const deinit_timeout_ms = 1000;

const vk_error_out_of_device_memory = -2;
const vk_error_device_lost = -4;
const vk_error_invalid_external_handle = -1000072003;
/// For a device the test doesn't hold in the driver. Beside the other tests,
/// which create devices too, NVIDIA's vkCreateDevice can take longer than
/// vow's default.
const device_timeout_ms = 60_000;

const step_cases = [_]StepCase{
    .{
        .request = .createDevice,
        .function = "vkGetPhysicalDeviceExternalSemaphoreProperties",
        .step = "query_formats",
    },
    .{ .request = .createDevice, .function = "vkCreateDevice", .step = "vkCreateDevice" },
    .{
        .request = .createDevice,
        .function = "vkGetMemoryHostPointerPropertiesEXT",
        .step = "probe_host_memory",
        .on_every_device = false,
    },
    .{
        .request = .createDevice,
        .function = "vkGetDeviceQueue",
        .step = "vkGetDeviceQueue",
        // inside vkCreateDevice
        .under_validation = false,
    },
    .{
        .request = .createDevice,
        .function = "vkCreateDescriptorSetLayout",
        .step = "create_descriptor_set_layout",
    },
    .{
        .request = .createDevice,
        .function = "vkCreatePipelineLayout",
        .step = "create_pipelines",
    },
    .{ .request = .createDevice, .function = "vkCreateImage", .step = "create_textures" },
    .{ .request = .createDevice, .function = "vkCreateSampler", .step = "create_samplers" },
    .{
        .request = .createDevice,
        .function = "vkCreateDescriptorPool",
        .step = "write_descriptor_set",
    },
    .{ .request = .createDevice, .function = "vkCreateBuffer", .step = "create_buffer" },
    .{
        .request = .createDevice,
        .function = "vkCreateCommandPool",
        .step = "transition_textures",
    },
    .{
        .request = .createDevice,
        .function = "vkGetMemoryFdKHR",
        .step = "export_memory",
        .on_every_device = false,
    },
    .{
        .request = .createDevice,
        .fail = "vkCreateBuffer",
        .function = "vkDestroyPipeline",
        .step = "destroy_resources",
    },
    .{
        .request = .createDevice,
        .fail = "vkCreateBuffer",
        .function = "vkDestroyDevice",
        .step = "vkDestroyDevice",
    },
    .{
        .request = .destroyDevice,
        .function = "vkQueueSubmit",
        .step = "await_gpu",
        .on_every_device = false,
    },
    .{ .request = .destroyDevice, .function = "vkDeviceWaitIdle", .step = "vkDeviceWaitIdle" },
    .{
        .request = .destroyDevice,
        // only a renderer's free destroys a command pool before the
        // resources'
        .function = "vkDestroyCommandPool",
        .step = "destroy_renderers",
        .retired_renderer = true,
    },
    .{ .request = .destroyDevice, .function = "vkDestroyPipeline", .step = "destroy_resources" },
    .{ .request = .destroyDevice, .function = "vkDestroyDevice", .step = "vkDestroyDevice" },
    .{
        .request = .deinit,
        .function = "vkQueueSubmit",
        .step = "await_gpu",
        .on_every_device = false,
    },
    .{ .request = .deinit, .function = "vkDeviceWaitIdle", .step = "vkDeviceWaitIdle" },
    .{
        .request = .deinit,
        // only a renderer's free destroys a command pool before the
        // resources'
        .function = "vkDestroyCommandPool",
        .step = "destroy_renderers",
        .live_image = true,
    },
    .{ .request = .deinit, .function = "vkDestroyPipeline", .step = "destroy_resources" },
    .{ .request = .deinit, .function = "vkDestroyDevice", .step = "vkDestroyDevice" },
};

/// Gpu.deinit with sop hung in case's function, which the step vow logs and
/// sop's stack have to show.
fn checkStep(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
    case: *const StepCase,
) void {
    var attempt: u8 = 1;
    while (true) : (attempt += 1) {
        switch (checkStepOnce(environ, sop_read_buffer, sop_write_buffer, case)) {
            .checked => return,
            // NVIDIA's vkCreateDevice sometimes fails with device_lost
            .device_lost => if (attempt == 3) {
                errExit("{s}: vkCreateDevice lost the device {d} times", .{
                    case.function,
                    attempt,
                });
            },
        }
    }
}

fn checkStepOnce(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
    case: *const StepCase,
) enum { checked, device_lost } {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = pickDevice(&gpu);
    if (case.request != .createDevice) {
        createDeviceRetrying(&gpu, index);
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
        }
    }
    if (case.retired_renderer and !retireImageRenderer(&gpu)) {
        std.log.info("this device has no sync files, so it doesn't take destroyDevice's " ++
            "step {s}", .{case.step});
        gpu.deinit(.{});
        return .checked;
    }
    if (case.live_image) {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .{}) catch errExit("vow error: {f}", .{err});
    }
    if (case.fail) |function| control.failNext(function, vk_error_out_of_device_memory);
    control.hangNext(case.function, .{});
    switch (case.request) {
        .deinit => {
            checkDeinitStep(&gpu, case);
            return .checked;
        },
        .createDevice => {
            var err: vow.CreateDeviceError = undefined;
            gpu.startCreateDevice(&err, index, &.{}, .{ .timeout = .{ .millis = device_timeout_ms } }) catch
                errExit("vow error: {f}", .{&err});
        },
        .destroyDevice => {
            {
                var err: vow.DestroyDeviceError = undefined;
                gpu.startDestroyDevice(&err, .{ .timeout = .{ .millis = device_timeout_ms } }) catch
                    errExit("vow error: {f}", .{err});
            }
            if (case.retired_renderer) control.unstall();
        },
    }
    deadline.waitFor(case.function);
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = control.layer.?, .events = std.os.linux.POLL.IN, .revents = 0 },
        .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    switch (linux.poll(&fds, -1)) {
        .ready => {},
        .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
    }
    if (fds[0].revents == 0) {
        {
            var err: vow.DispatchError = undefined;
            gpu.dispatch(&err, .{}) catch errExit("vow error: {f}", .{err});
        }
        if (case.request == .createDevice) {
            var err: vow.CreateDeviceError = undefined;
            _ = gpu.createdDevice(&err) catch if (err.kind == .device_lost) {
                gpu.deinit(.{});
                return .device_lost;
            };
        }
        if (case.on_every_device) {
            errExit("{t} finished without calling {s}, of step {s}", .{
                case.request,
                case.function,
                case.step,
            });
        }
        std.log.info("this device doesn't take {t}'s step {s}, which calls {s}", .{
            case.request,
            case.step,
            case.function,
        });
        gpu.deinit(.{});
        return .checked;
    }
    control.awaitAnswer(.hung, case.function);
    const sop_log_start = sopLogSize();
    gpu.deinit(.{});
    expectStep(@tagName(case.request), case.step);
    checkSopStack(sop_log_start, case.function);
    return .checked;
}

/// Gpu.deinit with the test layer hanging case's function in sop's
/// destroying of the device.
fn checkDeinitStep(gpu: *vow.Gpu, case: *const StepCase) void {
    deadline.waitFor(case.function);
    const sop_log_start = sopLogSize();
    const vow_log_start = vow_log_size;
    gpu.deinit(.{ .timeout = .{ .millis = deinit_timeout_ms } });
    const timed_out = std.mem.indexOfPos(
        u8,
        vow_log[0..vow_log_size],
        vow_log_start,
        "sop didn't destroy its device and exit within",
    ) != null;
    if (!timed_out) {
        if (case.on_every_device) {
            errExit("Gpu.deinit's sop exited without calling {s}, of step {s}", .{
                case.function,
                case.step,
            });
        }
        std.log.info("this device doesn't take Gpu.deinit's step {s}, which calls {s}", .{
            case.step,
            case.function,
        });
        return;
    }
    expectStep("deinit", case.step);
    control.awaitAnswer(.hung, case.function);
    checkSopStack(sop_log_start, case.function);
}

/// Draws the image, failing the draw after its submit, as only a device with
/// sync files exports one, then destroys it with the marker that sop's
/// retired renderer waits for stalled. Returns false on a device without
/// sync files, whose draw succeeds.
fn retireImageRenderer(gpu: *vow.Gpu) bool {
    if (!failImageDrawAfterSubmit(gpu)) return false;
    control.stallNextSubmit();
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    control.awaitAnswer(.stalled, "vkQueueSubmit");
    return true;
}

/// Creates the image and draws it, failing the draw after its submit, so
/// that destroying it retires its renderer behind a marker. Returns false on
/// a device without sync files, whose draw succeeds.
fn failImageDrawAfterSubmit(gpu: *vow.Gpu) bool {
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .{}) catch errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginImageFrame(.main);
    frame.pass(.{ 0, 0, 1, 1 });
    control.failNext("vkGetSemaphoreFdKHR", vk_error_out_of_device_memory);
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("the image's draw");
    while (gpu.imageFailure(.main) == null) {
        if (gpu.imageDrawn(.main)) return false;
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
    return true;
}

fn createDeviceRetrying(gpu: *vow.Gpu, index: u32) void {
    var attempt: u8 = 1;
    while (true) : (attempt += 1) {
        var err: vow.CreateDeviceError = undefined;
        gpu.createDevice(
            &err,
            index,
            &.{},
            .{ .timeout = .{ .millis = device_timeout_ms } },
        ) catch {
            // NVIDIA's vkCreateDevice sometimes fails with device_lost
            if (err.kind == .device_lost and attempt < 3) continue;
            errExit("vow error: {f}", .{&err});
        };
        return;
    }
}

/// That vow's last stuck sop was at step of request.
fn expectStep(request: []const u8, step: []const u8) void {
    const prefix = "killing sop, stuck in ";
    const log = vow_log[0..vow_log_size];
    const start = std.mem.lastIndexOf(u8, log, prefix) orelse
        errExit("vow didn't log the step of the sop it killed", .{});
    const line = log[start + prefix.len .. std.mem.indexOfScalarPos(u8, log, start, '\n').?];
    var buffer: [128]u8 = undefined;
    const expected = std.fmt.bufPrint(&buffer, "{s} at the driver step {s}", .{
        request,
        step,
    }) catch unreachable;
    if (!std.mem.eql(u8, line, expected)) {
        errExit("vow logged sop stuck in '{s}', not '{s}'", .{ line, expected });
    }
}

/// Whether log, as printed by stackscan's users, has a return address in sop's
/// code, which runs from a memfd named sop.
fn hasReturnAddressInSop(log: []const u8) bool {
    const sop_mapping: struct { start: u64, end: u64 } = blk: {
        var lines = std.mem.splitScalar(u8, log, '\n');
        while (lines.next()) |line| {
            if (!std.mem.endsWith(u8, line, "/memfd:sop (deleted)")) continue;
            const trimmed = std.mem.trimStart(u8, line, " ");
            const dash = std.mem.indexOfScalar(u8, trimmed, '-').?;
            const space = std.mem.indexOfScalar(u8, trimmed, ' ').?;
            break :blk .{
                .start = std.fmt.parseInt(u64, trimmed[0..dash], 16) catch unreachable,
                .end = std.fmt.parseInt(u64, trimmed[dash + 1 .. space], 16) catch unreachable,
            };
        }
        return false;
    };
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  sp+0x")) continue;
        const colon = std.mem.indexOf(u8, line, ": 0x").?;
        const address = std.fmt.parseInt(u64, line[colon + 4 ..], 16) catch unreachable;
        if (address >= sop_mapping.start and address < sop_mapping.end) return true;
    }
    return false;
}

/// What vow logged, for checkStuckSop, and printed only if the test fails.
var vow_log: [64 * 1024]u8 = undefined;
var vow_log_size: usize = 0;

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

/// Waits until gpu's fd is readable, then dispatches, or until its next
/// timeout: returns whether it dispatched.
fn awaitGpu(gpu: *vow.Gpu) bool {
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    const ready = switch (linux.poll(&fds, gpu.nextTimeoutMs() orelse -1)) {
        .ready => |ready| ready,
        .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
    };
    if (ready == 0) return false;
    {
        var err: vow.DispatchError = undefined;
        gpu.dispatch(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    return true;
}

/// In a child process, which has to panic for API misuse with the call's
/// name and message.
fn expectMisuse(gpu: *vow.Gpu, call: Call, message: []const u8) void {
    var expected_buffer: [256]u8 = undefined;
    const expected = std.fmt.bufPrint(
        &expected_buffer,
        "panic: API misuse: {t} {s}",
        .{ call, message },
    ) catch unreachable;
    expectPanic(gpu, .{ .call = call }, expected);
}

/// What a child process does that has to panic.
const Misuse = union(enum) {
    call: Call,
    /// A pass in the frame.
    pass: *const vow.Frame,

    pub fn format(misuse: Misuse, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (misuse) {
            .call => |call| try writer.print("{t}", .{call}),
            .pass => try writer.writeAll("Frame.pass"),
        }
    }
};

fn expectPanic(gpu: *vow.Gpu, misuse: Misuse, expected: []const u8) void {
    const pipe = switch (linux.pipe2(.{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("pipe2 failed, errno {d}", .{@backingInt(e)}),
    };
    const pid = switch (linux.fork()) {
        .child => {
            switch (linux.dup2(pipe[1], 2)) {
                .SUCCESS => {},
                else => |e| errExit("dup2 failed, errno {d}", .{@backingInt(e)}),
            }
            // so the panic's abort writes no core dump, which takes seconds
            switch (std.os.linux.errno(std.os.linux.prctl(
                @backingInt(std.os.linux.PR.SET_DUMPABLE),
                0,
                0,
                0,
                0,
            ))) {
                .SUCCESS => {},
                else => |e| errExit("prctl failed, errno {d}", .{@backingInt(e)}),
            }
            misuse_child = true;
            switch (misuse) {
                .call => |call| makeCall(gpu, call),
                .pass => |frame| frame.pass(null),
            }
            std.os.linux.exit_group(0);
        },
        .parent => |pid| pid,
        .parent_errno => |e| errExit("fork failed, errno {d}", .{@backingInt(e)}),
    };
    linux.close(.pipe, pipe[1]);
    // the panic's message comes first, then its stack trace, which can be
    // longer
    var output: [16384]u8 = undefined;
    var size: usize = 0;
    var discard: [4096]u8 = undefined;
    while (true) {
        const into = if (size < output.len) output[size..] else &discard;
        const received = switch (linux.read(pipe[0], into)) {
            .size => |received| received,
            .errno => |e| errExit("read of a child's stderr failed, errno {d}", .{@backingInt(e)}),
        };
        if (received == 0) break;
        if (size < output.len) size += received;
    }
    linux.close(.pipe, pipe[0]);
    const status = switch (linux.waitpid(.block, pid)) {
        .status => |status| status,
        .errno => |e| errExit("waitpid failed, errno {d}", .{@backingInt(e)}),
    };
    if (!std.os.linux.W.IFSIGNALED(status) or
        std.os.linux.W.TERMSIG(status) != .ABRT or
        std.mem.indexOf(u8, output[0..size], expected) == null)
    {
        errExit("{f} wasn't API misuse saying '{s}' (status 0x{x}), its stderr:\n{s}", .{
            misuse,
            expected,
            status,
            output[0..size],
        });
    }
}

fn makeCall(gpu: *vow.Gpu, call: Call) void {
    switch (call) {
        .loadVulkan => {
            var err: vow.LoadVulkanError = undefined;
            gpu.loadVulkan(&err, .{}) catch {};
        },
        .allocDeviceList => {
            var err: vow.AllocDeviceListError = undefined;
            _ = gpu.allocDeviceList(&err, .{}) catch {};
        },
        .deallocDeviceList => {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .{}) catch {};
        },
        .readDevice => {
            var err: vow.ReadDeviceError = undefined;
            _ = gpu.readDevice(&err, .{}) catch {};
        },
        .createDevice => {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(&err, 0, &.{}, .{}) catch {};
        },
        .startCreateDevice => {
            var err: vow.CreateDeviceError = undefined;
            gpu.startCreateDevice(&err, 0, &.{}, .{}) catch {};
        },
        .destroyDevice => {
            var err: vow.DestroyDeviceError = undefined;
            gpu.destroyDevice(&err, .{}) catch {};
        },
        .startDestroyDevice => {
            var err: vow.DestroyDeviceError = undefined;
            gpu.startDestroyDevice(&err, .{}) catch {};
        },
        .attachWindow => {
            var err: vow.AttachWindowError = undefined;
            gpu.attachWindow(&err, .main, .{
                .width = 1,
                .height = 1,
                .handle = .{ .wayland = 1 },
            }, .{}) catch {};
        },
        .detachWindow => {
            var err: vow.DetachWindowError = undefined;
            gpu.detachWindow(&err, .main, .{}) catch {};
        },
        .resizeWindow => {
            var err: vow.ResizeWindowError = undefined;
            gpu.resizeWindow(&err, .main, 1, 1, .{}) catch {};
        },
        .newWindowImages => {
            var err: vow.NewWindowImagesError = undefined;
            _ = gpu.newWindowImages(&err, .main, .{}) catch {};
        },
        .setWindowBuffers => {
            var err: vow.SetWindowBuffersError = undefined;
            gpu.setWindowBuffers(&err, .main, .{ .ids = &.{ 1, 2 }, .explicit_sync = null }, .{}) catch {};
        },
        .releaseWindowBuffer => gpu.releaseWindowBuffer(.main, 0),
        .presenting => _ = gpu.presenting(.main),
        .windowReady => _ = gpu.windowReady(.main),
        .beginFrame => _ = gpu.beginFrame(.main),
        .buffer => _ = gpu.buffer(.{ .app = .data }),
        .bufferAddress => _ = gpu.bufferAddress(.{ .app = .data }),
        .submit => gpu.submit(.main, .{}),
        .frameRendered => _ = gpu.frameRendered(.main),
        .frameShown => gpu.frameShown(.main),
        .frameFailure => _ = gpu.frameFailure(.main),
        .createImage => {
            var err: vow.CreateImageError = undefined;
            gpu.createImage(&err, .main, 1, 1, .{}) catch {};
        },
        .destroyImage => {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImage(&err, .main, .{}) catch {};
        },
        .beginImageFrame => _ = gpu.beginImageFrame(.main),
        .drawImage => {
            var err: vow.DrawImageError = undefined;
            gpu.drawImage(&err, .main, .{}) catch {};
        },
        .imageDrawn => _ = gpu.imageDrawn(.main),
        .imageFailure => _ = gpu.imageFailure(.main),
        .imagePixels => _ = gpu.imagePixels(.main),
    }
}

/// The index of the best GPU sop lists, a discrete one, then an integrated
/// one, with the list left allocated for createDevice.
fn pickDevice(gpu: *vow.Gpu) u32 {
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
    return (best orelse errExit("vow found no GPU it can use", .{})).index;
}

/// sop's stderr, which errExit prints, so a test that passes prints only what
/// it couldn't test on this device.
var sop_log: std.os.linux.fd_t = -1;

fn sopLogSize() u63 {
    return switch (linux.fileSize(sop_log)) {
        .size => |size| @intCast(size),
        .errno => |e| errExit("statx of sop's log failed, errno {d}", .{@backingInt(e)}),
    };
}

/// That the stack sop printed into its log past start is whole, and unless sop
/// is stripped, shows sop calling function, where the test layer holds it.
fn checkSopStack(start: u63, function: []const u8) void {
    const header = "exiting, since vow is killing sop stuck here:\n";
    var buffer: [64 * 1024]u8 = undefined;
    const log = switch (linux.preadAll(sop_log, &buffer, start)) {
        .full => errExit("sop's log is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
    const index = std.mem.indexOf(u8, log, header) orelse
        errExit("sop's log has no stack after Gpu.deinit", .{});
    const stack = log[index + header.len ..];
    if (std.mem.indexOf(u8, stack, header) != null) {
        errExit("sop printed its stack more than once", .{});
    }
    if (!hasReturnAddressInSop(stack)) {
        errExit("sop's scan of its stack found no return address in its code", .{});
    }
    const sources_header = "the words in sop's code, with their source:\n";
    if (variant.strip_sop) {
        if (std.mem.indexOf(u8, stack, "stack tracing is disabled") == null) {
            errExit("stripped sop didn't say it can't unwind", .{});
        }
        if (std.mem.indexOf(u8, stack, sources_header) != null) {
            errExit("stripped sop printed source for the words in its code", .{});
        }
        return;
    }
    const sources_start = std.mem.indexOf(u8, stack, sources_header) orelse
        errExit("sop printed no source for the words in its code", .{});
    if (!showsSopCalling(stack[0..sources_start], function)) {
        errExit("sop's unwound stack doesn't show sop calling {s}", .{function});
    }
    if (!showsSopCalling(stack[sources_start..], function)) {
        errExit("the source of the words in sop's code doesn't show sop calling {s}", .{
            function,
        });
    }
}

/// Whether trace, as std.debug prints a stack trace, has a frame in sop's code
/// that calls function: sop.zig's, or the Vulkan bindings' that sop calls
/// through.
fn showsSopCalling(trace: []const u8, function: []const u8) bool {
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "/sop/sop.zig:") == null and
            std.mem.indexOf(u8, line, "/vk.zig:") == null) continue;
        // path:line:column: address in name (file)
        var fields = std.mem.splitScalar(u8, line, ':');
        const path = fields.next().?;
        const number = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (sourceCalls(path, number, function)) return true;
    }
    return false;
}

/// Whether the line of path, or one of the two after it, names function. A
/// call's return address can map to an earlier line of its statement, or to
/// the declaration of one of its arguments just before it.
fn sourceCalls(path: []const u8, line_number: u32, function: []const u8) bool {
    var path_buffer: [4096]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{path}, 0) catch
        errExit("the trace has a path over {d} bytes", .{path_buffer.len});
    const fd = switch (linux.open(.cwd, path_z, .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    defer linux.close(.flush_unreachable, fd);
    const window_lines = 3;
    var window: [1024]u8 = undefined;
    var window_size: usize = 0;
    var line: u32 = 1;
    var buffer: [65536]u8 = undefined;
    var offset: u63 = 0;
    while (line < line_number + window_lines) {
        const size = switch (linux.preadAll(fd, &buffer, offset)) {
            .full => buffer.len,
            .eof => |size| size,
            .fail => |fail| errExit("read of {s} failed, errno {d}", .{
                path,
                @backingInt(fail.errno),
            }),
        };
        for (buffer[0..size]) |byte| {
            if (line >= line_number and line < line_number + window_lines) {
                if (window_size == window.len) errExit("{s}:{d} is too long", .{ path, line });
                window[window_size] = byte;
                window_size += 1;
            }
            if (byte == '\n') line += 1;
        }
        if (size < buffer.len) break;
        offset += buffer.len;
    }
    if (line < line_number) errExit("{s} has no line {d}", .{ path, line_number });
    return std.mem.indexOf(u8, window[0..window_size], function) != null;
}

fn createSopLog() void {
    sop_log = switch (linux.memfdCreate("sop log", .{})) {
        .fd => |memfd| memfd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    if (sop_log != -1) printLogs();
    std.log.err(format, args);
    std.process.exit(1);
}

/// sop's log, then vow's.
fn printLogs() void {
    defer std.debug.print("{s}", .{vow_log[0..vow_log_size]});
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
const linux = @import("linux");
const proto = @import("proto");
const layer_control = @import("layer_control");
const options = @import("options");
const variant = @import("variant");
