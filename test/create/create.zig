//! createDevice waits for the driver at most its timeout. The test layer
//! holds sop in vkCreateDevice, as a driver that takes long does, and the test
//! checks that:
//! - createDevice fails with timed_out once its timeout has passed, again
//!   from createDeviceResume, and once the layer lets sop go,
//!   createDeviceResume gets the device;
//! - with a timeout of 0, createDevice returns at once, sop's fd isn't
//!   readable while the layer holds sop, and once it lets sop go, the fd is
//!   readable, and createDeviceResume gets the device;
//! - each call is API misuse in each of vow's states it isn't valid in (each
//!   call in a child process, which has to panic for API misuse saying so),
//!   and setWindowBuffers is misuse off Wayland;
//! - destroyDevice, with sop held the same way, does the same;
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
//! - each non-window call that times out gets its result from its Resume;
//!   meanwhile other calls, and the call itself, are misuse, as is a Resume
//!   with nothing timed out;
//! - sop doesn't get fds the app opened without close-on-exec, at the
//!   number of a headless sop's display connection, or the first past the
//!   memfds;
//! - Gpu.deinit with sop held in an image draw, before any driver step of
//!   destroying its device, logs what sop is doing;
//! - with dma-buf host memory, forced by failing the import probe, and a
//!   buffers dma-buf that mmap refuses, createDevice fails with mmap_dma_buf,
//!   also with a timeout of 0 and createDeviceResume each time sop's fd is
//!   readable, without sop exiting, so the next createDevice succeeds;
//! - the same for createImage with the image's dma-buf unmappable, which sop
//!   destroys, so the next createImage succeeds;
//! - sop exits for API misuse on a frame with more passes than its
//!   configuration allows, and with the argument bad-frames, on each frame
//!   in bad_frames;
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
    // other draws behind main's held draw
    .ImageId = enum { main, other },
    // one of each resource, so createDevice and destroyDevice take every step
    .ModuleId = enum { app },
}, .{
    .application_name = "create",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .window_buffering = .double_buffered,
    .images = .{
        .main = .{ .max_passes = 1, .max_draws = 0 },
        // room for the bad frames
        .other = .{ .max_uploads = 1, .max_passes = 3, .max_draws = 2 },
    },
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

pub const std_options: std.Options = .{ .logFn = vow_log.logFn };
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
    destroyDevice,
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
    loadVulkanResume,
    allocDeviceListResume,
    deallocDeviceListResume,
    createDeviceResume,
    destroyDeviceResume,
    attachWindowResume,
    detachWindowResume,
    resizeWindowResume,
    newWindowImagesResume,
    setWindowBuffersResume,
    createImageResume,
    destroyImageResume,
    drawImageResume,

    fn isResume(call: Call) bool {
        return std.mem.endsWith(u8, @tagName(call), "Resume");
    }

    fn validIn(call: Call, state: State) bool {
        if (call.isResume()) return false;
        return switch (call) {
            // they only read or write shared memory
            .windowReady, .beginFrame, .frameFailure, .beginImageFrame => true,
            .loadVulkan => state == .unloaded,
            .allocDeviceList,
            .deallocDeviceList,
            .readDevice,
            => state == .no_device or state == .created,
            .createDevice => state == .no_device,
            else => state == .created,
        };
    }
};

/// vow's.
const State = enum { unloaded, no_device, created };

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
        expectMisuse(gpu, call, if (call.isResume())
            "with no call timed out"
        else if (call == .loadVulkan) "with Vulkan loaded" else switch (state) {
            .unloaded => "before loadVulkan",
            .no_device => "with no device",
            .created => "with a device created",
        });
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const layer_dir = args.next() orelse errExit("missing the test layer's directory", .{});
    const lib_dir = args.next() orelse errExit("missing a directory for a broken libvulkan", .{});
    var opt: struct {
        print_logs: bool = false,
        validation: bool = false,
        bad_frames: bool = false,
    } = .{};
    while (args.next()) |arg| {
        const flag = if (std.mem.eql(u8, arg, "print-logs"))
            &opt.print_logs
        else if (std.mem.eql(u8, arg, "validation"))
            &opt.validation
        else if (std.mem.eql(u8, arg, "bad-frames"))
            &opt.bad_frames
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
    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    control = .listen(printLogs);
    var validation: test_validation.Validation = undefined;
    if (opt.validation) validation.start(init.environ);
    const environ = control.environ(
        if (opt.validation) validation.environ(init.environ) else init.environ,
        layer_dir,
    );
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    restartOnFault(checkDeviceTimeouts, environ, &sop_read_buffer, &sop_write_buffer);
    checkDeinitAfterFinish(environ, &sop_read_buffer, &sop_write_buffer);
    checkStuckSop(environ, &sop_read_buffer, &sop_write_buffer);
    restartOnFault(checkStuckDestroyDevice, environ, &sop_read_buffer, &sop_write_buffer);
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
    restartOnFault(checkFailedDeinit, environ, &sop_read_buffer, &sop_write_buffer);
    restartOnFault(checkLostDeinit, environ, &sop_read_buffer, &sop_write_buffer);
    restartOnFault(checkLostMarkers, environ, &sop_read_buffer, &sop_write_buffer);
    restartOnFault(checkLostOnCreate, environ, &sop_read_buffer, &sop_write_buffer);
    restartOnFault(checkTerminalSignals, environ, &sop_read_buffer, &sop_write_buffer);
    checkInheritedFds(environ, &sop_read_buffer, &sop_write_buffer);
    checkDeinitInDraw(environ, &sop_read_buffer, &sop_write_buffer);
    restartOnFault(checkUnmappableBuffers, environ, &sop_read_buffer, &sop_write_buffer);
    if (options.skip_memory_exports) {
        std.log.info("unmappable image: skipped, built with -Dskip-memory-exports", .{});
    } else restartOnFault(checkUnmappableImage, environ, &sop_read_buffer, &sop_write_buffer);
    checkCrash(environ, &sop_read_buffer, &sop_write_buffer);
    checkExitWithSocketHeld(environ, &sop_read_buffer, &sop_write_buffer);
    checkSocketClosedEarly(environ, &sop_read_buffer, &sop_write_buffer);
    for (std.enums.values(layer_control.Guard)) |guard| {
        checkStackOverflow(environ, &sop_read_buffer, &sop_write_buffer, guard);
    }
    for (std.enums.values(layer_control.AtLoad)) |at_load| switch (at_load) {
        .thread, .interrupt => {
            checkBeforeMain(environ, layer_dir, at_load, &sop_read_buffer, &sop_write_buffer);
        },
        .hang => checkLoadVulkanClaim(environ, layer_dir, &sop_read_buffer, &sop_write_buffer),
    };
    checkCrashOnTwoThreads(environ, &sop_read_buffer, &sop_write_buffer);
    checkFailedCreates(environ, &sop_read_buffer, &sop_write_buffer);
    checkStackSignalFromOther(environ, &sop_read_buffer, &sop_write_buffer);
    checkVulkanLoadError(environ, lib_dir, &sop_read_buffer, &sop_write_buffer);
    checkRequestTimeouts(environ, &sop_read_buffer, &sop_write_buffer);
    checkResumes(environ, &sop_read_buffer, &sop_write_buffer);
    checkUnclaimedRequest(environ, &sop_read_buffer, &sop_write_buffer);
    checkBadFrame(environ, &sop_read_buffer, &sop_write_buffer, &too_many_passes);
    if (opt.bad_frames) for (&bad_frames) |*bad| {
        checkBadFrame(environ, &sop_read_buffer, &sop_write_buffer, bad);
    };
    checkShortMemfd(environ, &sop_read_buffer, &sop_write_buffer);
    if (std.debug.runtime_safety) checkFrameInFlight(environ, &sop_read_buffer, &sop_write_buffer);
    if (opt.print_logs) printLogs();
    if (opt.validation) {
        validation.check(&failValidation);
        validation.stop();
    }
}

/// With the test layer holding sop in vkCreateDevice and vkDeviceWaitIdle,
/// createDevice and destroyDevice time out, their resumes finish once sop is
/// let go, and Gpu.deinit logs where sop is held.
fn checkDeviceTimeouts(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) error{KnownDriverFault}!void {
    const init_log_start = sopLogSize();
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    checkState(&gpu, .unloaded);
    loadVulkan(&gpu);

    const index = devices.pickAny(&gpu).index;
    control.hangNext("vkCreateDevice", .{});
    deadline.waitFor("createDevice's timeout");
    expectDeviceTimeout(&gpu, index, .first);
    control.awaitAnswer(.hung, "vkCreateDevice");
    deadline.waitFor("createDeviceResume's timeout");
    expectDeviceTimeout(&gpu, index, .resumed);
    expectTimedOutMisuse(&gpu, .createDevice);
    expectSopStacks(&gpu);
    control.unstall();
    deadline.waitFor("createDeviceResume once sop is let go");
    {
        var err: vow.CreateDeviceError = undefined;
        gpu.createDeviceResume(&err, .{ .millis = device_timeout_ms }) catch switch (err.kind) {
            // NVIDIA's vkCreateDevice sometimes fails with device_lost
            .device_lost => try devices.create(&gpu, index, device_timeout_ms),
            .sop_exited => {
                devices.knownDriverFault("createDeviceResume", &err.message, init_log_start);
                gpu.deinit(.default);
                return error.KnownDriverFault;
            },
            else => errExit("createDeviceResume failed: {f}", .{&err}),
        };
    }
    checkState(&gpu, .created);
    // the Gpu has no Wayland connection
    if (std.debug.runtime_safety) expectPanic(
        &gpu,
        .{ .call = .setWindowBuffers },
        "panic: API misuse: setWindowBuffers of window main off Wayland",
    );

    control.hangNext("vkDeviceWaitIdle", .{});
    deadline.waitFor("destroyDevice's timeout");
    expectDestroyTimeout(&gpu, .first);
    control.awaitAnswer(.hung, "vkDeviceWaitIdle");
    deadline.waitFor("destroyDeviceResume's timeout");
    expectDestroyTimeout(&gpu, .resumed);
    expectTimedOutMisuse(&gpu, .destroyDevice);
    control.unstall();
    deadline.waitFor("destroyDeviceResume once sop is let go");
    {
        var err: vow.DestroyDeviceError = undefined;
        gpu.destroyDeviceResume(&err, .{ .millis = device_timeout_ms }) catch
            errExit("vow error: {f}", .{err});
    }
    checkState(&gpu, .no_device);

    control.hangNext("vkCreateDevice", .{});
    deadline.waitFor("createDevice with a timeout of 0");
    expectHeld(&gpu, .createDevice, index, "vkCreateDevice");
    if (gpuReadable(&gpu, 0)) errExit("sop's fd is readable while sop is held", .{});
    control.unstall();
    deadline.waitFor("createDeviceResume each time sop's fd is readable");
    switch (callUntilDone(&gpu, .createDevice, index)) {
        .finished => {},
        // NVIDIA's vkCreateDevice sometimes fails with device_lost
        .device_lost => try devices.create(&gpu, index, device_timeout_ms),
        .timed_out => unreachable,
        .sop_exited => |*message| {
            devices.knownDriverFault("createDeviceResume", message, init_log_start);
            gpu.deinit(.default);
            return error.KnownDriverFault;
        },
    }
    checkState(&gpu, .created);
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    control.hangNext("vkDeviceWaitIdle", .{});
    deadline.waitFor("destroyDevice with a timeout of 0");
    expectHeld(&gpu, .destroyDevice, index, "vkDeviceWaitIdle");
    if (gpuReadable(&gpu, 0)) errExit("sop's fd is readable while sop is held", .{});
    control.unstall();
    deadline.waitFor("destroyDeviceResume each time sop's fd is readable");
    switch (callUntilDone(&gpu, .destroyDevice, index)) {
        .finished => {},
        .sop_exited => |*message| errExit("vow error: {f}", .{message}),
        .timed_out, .device_lost => unreachable,
    }
    checkState(&gpu, .no_device);

    _ = devices.pickAny(&gpu);
    control.hangNext("vkCreateDevice", .{});
    deadline.waitFor("createDevice's timeout, before Gpu.deinit");
    expectDeviceTimeout(&gpu, index, .first);
    control.awaitAnswer(.hung, "vkCreateDevice");
    deadline.waitFor("Gpu.deinit with sop held in vkCreateDevice");
    const sop_log_start = sopLogSize();
    gpu.deinit(.default);
    expectStep("createDevice", "vkCreateDevice");
    checkSopStack(sop_log_start, "vkCreateDevice", null);
}

/// Runs check again, with a new sop, after each known driver fault, which
/// devices counts toward the test's limit.
fn restartOnFault(
    check: *const fn (
        std.process.Environ,
        *[vow.Gpu.sop_read_buffer_size]u8,
        *[vow.Gpu.sop_write_buffer_size]u8,
    ) error{KnownDriverFault}!void,
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    while (true) {
        check(environ, sop_read_buffer, sop_write_buffer) catch continue;
        return;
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
            _ = gpu.allocDeviceList(&err, .{ .millis = request_timeout_ms }) catch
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
                .{ .millis = request_timeout_ms },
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
            gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
        }
        control.hangNext("vkDestroyCommandPool", .{});
        deadline.waitFor("destroyImage's request timeout");
        const sop_log_start = sopLogSize();
        {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImage(&err, .main, .{}, .{ .millis = request_timeout_ms }) catch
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
            _ = gpu.allocDeviceList(&err, .default) catch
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
            gpu.deallocDeviceList(&err, .default) catch
                expectTimedOut(vow.DeallocDeviceListError, &err, .return_for_request);
        }
        killTimedOut(&gpu, sop_log_start, held.dealloc_device_list, "vkResetFences");
    }
}

/// Each call that times out, held in the driver or behind an image draw,
/// gets its result from its Resume once the layer lets sop go.
fn checkResumes(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    {
        var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
        // nothing holds sop before the layer connects, but loading takes over 0 ms
        deadline.waitFor("loadVulkan with a timeout of 0");
        {
            var err: vow.LoadVulkanError = undefined;
            if (gpu.loadVulkan(&err, .{ .millis = 0 })) {
                errExit("loadVulkan with a timeout of 0 didn't time out", .{});
            } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{err});
        }
        expectTimedOutMisuse(&gpu, .loadVulkan);
        {
            var err: vow.LoadVulkanError = undefined;
            gpu.loadVulkanResume(&err, .{ .millis = device_timeout_ms }) catch
                errExit("vow error: {f}", .{err});
        }
        control.accept();

        control.hangNext("vkEnumeratePhysicalDevices", .{});
        deadline.waitFor("allocDeviceList's request timeout");
        {
            var err: vow.AllocDeviceListError = undefined;
            _ = gpu.allocDeviceList(&err, .{ .millis = request_timeout_ms }) catch
                expectTimedOut(vow.AllocDeviceListError, &err, .reply);
        }
        control.awaitAnswer(.hung, "vkEnumeratePhysicalDevices");
        expectTimedOutMisuse(&gpu, .allocDeviceList);
        control.unstall();
        deadline.waitFor("allocDeviceListResume once sop is let go");
        readDevices(&gpu, resumeDeviceList(&gpu));
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
        }
        gpu.deinit(.default);
    }
    {
        var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
        control.hangNext("vkCreateCommandPool", .{});
        deadline.waitFor("createImage's request timeout");
        {
            var err: vow.CreateImageError = undefined;
            gpu.createImage(&err, .main, 4, 4, .{ .millis = request_timeout_ms }) catch expectTimedOut(vow.CreateImageError, &err, .reply);
        }
        control.awaitAnswer(.hung, "vkCreateCommandPool");
        expectTimedOutMisuse(&gpu, .createImage);
        control.unstall();
        deadline.waitFor("createImageResume once sop is let go");
        {
            var err: vow.CreateImageError = undefined;
            gpu.createImageResume(&err, .default) catch errExit("vow error: {f}", .{err});
        }

        control.hangNext("vkDestroyCommandPool", .{});
        deadline.waitFor("destroyImage's request timeout");
        {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImage(&err, .main, .{}, .{ .millis = request_timeout_ms }) catch
                expectTimedOut(vow.DestroyImageError, &err, .reply);
        }
        control.awaitAnswer(.hung, "vkDestroyCommandPool");
        expectTimedOutMisuse(&gpu, .destroyImage);
        control.unstall();
        deadline.waitFor("destroyImageResume once sop is let go");
        {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImageResume(&err, .default) catch errExit("vow error: {f}", .{err});
        }
        gpu.deinit(.default);
    }
    {
        var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
        {
            var err: vow.CreateImageError = undefined;
            gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
        }
        if (holdDraw(&gpu)) {
            std.log.info("sop finished the image's draw in its request, so the resumes " ++
                "behind the draw's finish in the main loop aren't checked", .{});
            control.unstall();
            gpu.deinit(.default);
            return;
        }
        {
            var err: vow.AllocDeviceListError = undefined;
            _ = gpu.allocDeviceList(&err, .default) catch
                expectTimedOut(vow.AllocDeviceListError, &err, .return_for_request);
        }
        expectTimedOutMisuse(&gpu, .allocDeviceList);
        control.unstall();
        deadline.waitFor("allocDeviceListResume once the draw is let go");
        readDevices(&gpu, resumeDeviceList(&gpu));
        awaitImageDrawn(&gpu, .main);

        _ = holdDraw(&gpu);
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch
                expectTimedOut(vow.DeallocDeviceListError, &err, .return_for_request);
        }
        expectTimedOutMisuse(&gpu, .deallocDeviceList);
        control.unstall();
        deadline.waitFor("deallocDeviceListResume once the draw is let go");
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceListResume(&err, .default) catch errExit("vow error: {f}", .{err});
        }
        awaitImageDrawn(&gpu, .main);

        _ = holdDraw(&gpu);
        {
            var err: vow.CreateImageError = undefined;
            gpu.createImage(&err, .other, 4, 4, .default) catch
                expectTimedOut(vow.CreateImageError, &err, .return_for_request);
        }
        expectTimedOutMisuse(&gpu, .createImage);
        control.unstall();
        deadline.waitFor("createImageResume once the draw is let go");
        {
            var err: vow.CreateImageError = undefined;
            gpu.createImageResume(&err, .default) catch errExit("vow error: {f}", .{err});
        }
        awaitImageDrawn(&gpu, .main);

        _ = holdDraw(&gpu);
        gpu.beginImageFrame(.other).pass(.{ .clear = .{ 0, 1, 0, 1 } });
        {
            var err: vow.DrawImageError = undefined;
            gpu.drawImage(&err, .other, .{}, .default) catch
                expectTimedOut(vow.DrawImageError, &err, .return_for_request);
        }
        expectTimedOutMisuse(&gpu, .drawImage);
        control.unstall();
        deadline.waitFor("drawImageResume once the draw is let go");
        {
            var err: vow.DrawImageError = undefined;
            gpu.drawImageResume(&err, .default) catch errExit("vow error: {f}", .{err});
        }
        awaitImageDrawn(&gpu, .main);
        awaitImageDrawn(&gpu, .other);
        // green, as BGRA
        if (!std.mem.eql(u8, gpu.imagePixels(.other)[0..4], &.{ 0, 255, 0, 255 })) errExit(
            "the resumed draw's first pixel is BGRA {any}, not green",
            .{gpu.imagePixels(.other)[0..4].*},
        );

        _ = holdDraw(&gpu);
        {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImage(&err, .other, .{}, .default) catch
                expectTimedOut(vow.DestroyImageError, &err, .return_for_request);
        }
        expectTimedOutMisuse(&gpu, .destroyImage);
        control.unstall();
        deadline.waitFor("destroyImageResume once the draw is let go");
        {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImageResume(&err, .default) catch errExit("vow error: {f}", .{err});
        }
        awaitImageDrawn(&gpu, .main);
        gpu.deinit(.default);
    }
}

fn resumeDeviceList(gpu: *vow.Gpu) u32 {
    var err: vow.AllocDeviceListError = undefined;
    return gpu.allocDeviceListResume(&err, .default) catch errExit("vow error: {f}", .{&err});
}

fn readDevices(gpu: *vow.Gpu, count: u32) void {
    if (count == 0) errExit("vow found no GPU", .{});
    for (0..count) |_| {
        var err: vow.ReadDeviceError = undefined;
        _ = gpu.readDevice(&err, .default) catch errExit("vow error: {f}", .{err});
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
    gpu.deinit(.default);
    var buffer: [64 * 1024]u8 = undefined;
    const expected = "the app misused vow's API: the request load_vulkan while vow has sop " ++
        "idle, not claimed for a request";
    const log = sopLogSince(sop_log_start, &buffer);
    if (std.mem.indexOf(u8, log, expected) == null) errExit(
        "sop's log doesn't have '{s}', but this:\n{s}",
        .{ expected, log },
    );
}

/// A frame that only a bug in vow, or something else writing to the shared
/// memory, makes. sop has to exit for API misuse.
const BadFrame = struct {
    /// Writes image other's frame, after beginImageFrame.
    write: *const fn (frame: *const proto.Frame) void,
    /// sop's log line, after "the app misused vow's API: ".
    expected: []const u8,
};

const too_many_passes: BadFrame = .{
    .write = struct {
        fn write(frame: *const proto.Frame) void {
            frame.counts.pass_count = @intCast(frame.passes.len + 1);
        }
    }.write,
    .expected = "a frame for image other with 4 passes, but its configuration allows 3",
};

/// The checks of sop's whose conditions are more than a count against a
/// limit. Each case starts a sop and creates a device, so only the run with
/// the argument bad-frames checks them.
const bad_frames = [_]BadFrame{
    .{
        .write = struct {
            fn write(frame: *const proto.Frame) void {
                frame.passes[0] = .{ .clear = @splat(0), .first_draw = 1, .load_op = .load };
                frame.counts.pass_count = 1;
                frame.counts.draw_count = 1;
            }
        }.write,
        .expected = "image other's frame's first pass starts at draw 1, leaving the draws " ++
            "before it out",
    },
    .{
        .write = struct {
            fn write(frame: *const proto.Frame) void {
                frame.counts.draw_count = 1;
            }
        }.write,
        .expected = "image other's frame has 1 draws but no pass",
    },
    .{
        .write = struct {
            fn write(frame: *const proto.Frame) void {
                frame.passes[0] = .{ .clear = @splat(0), .first_draw = 0, .load_op = .load };
                frame.passes[1] = .{ .clear = @splat(0), .first_draw = 2, .load_op = .load };
                frame.counts.pass_count = 2;
                frame.counts.draw_count = 1;
            }
        }.write,
        .expected = "pass 0 of image other's frame starts at draw 0 and ends at draw 2, but the " ++
            "frame has 1",
    },
    .{
        // pass 0 is valid, and sop records its draw before it reads pass 2
        .write = struct {
            fn write(frame: *const proto.Frame) void {
                frame.draws[0] = .{
                    .pipeline = 0,
                    .clip = .none,
                    .vertex_count = 0,
                    .instance_count = 0,
                };
                for (frame.passes, [_]u32{ 0, 1, 0 }) |*pass, first_draw| {
                    pass.* = .{ .clear = @splat(0), .first_draw = first_draw, .load_op = .load };
                }
                frame.counts.pass_count = 3;
                frame.counts.draw_count = 1;
            }
        }.write,
        .expected = "pass 1 of image other's frame starts at draw 1 and ends at draw 0, but the " ++
            "frame has 1",
    },
    .{
        // the texture is 64 bytes, and the buffer 16
        .write = struct {
            fn write(frame: *const proto.Frame) void {
                frame.uploads[0] = .{ .buffer = 0, .texture = 0, .offset = 0 };
                frame.counts.upload_count = 1;
            }
        }.write,
        .expected = "upload of 64 bytes of 4 byte texels at 0 in a 16 byte buffer",
    },
    .{
        .write = struct {
            fn write(frame: *const proto.Frame) void {
                frame.uploads[0] = .{ .buffer = 0, .texture = 0, .offset = 20 };
                frame.counts.upload_count = 1;
            }
        }.write,
        .expected = "upload of 64 bytes of 4 byte texels at 20 in a 16 byte buffer",
    },
};

fn checkBadFrame(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
    bad: *const BadFrame,
) void {
    const sop_log_start = sopLogSize();
    var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .other, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    bad.write(&gpu.beginImageFrame(.other).impl.shared);
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .other, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("sop to exit for the bad frame");
    var byte: [1]u8 = undefined;
    switch (linux.read(gpu.fd(), &byte)) {
        .size => |size| if (size != 0) errExit("sop sent something for a bad frame", .{}),
        .errno => |e| errExit("read from sop's socket failed, errno {d}", .{@backingInt(e)}),
    }
    gpu.deinit(.default);
    var buffer: [64 * 1024]u8 = undefined;
    var expected_buffer: [256]u8 = undefined;
    const expected = std.fmt.bufPrint(
        &expected_buffer,
        "the app misused vow's API: {s}",
        .{bad.expected},
    ) catch unreachable;
    const log = sopLogSince(sop_log_start, &buffer);
    if (std.mem.indexOf(u8, log, expected) == null) errExit(
        "sop's log doesn't have '{s}', but this:\n{s}",
        .{ expected, log },
    );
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
        return gpu.deinit(.default);
    }
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    // vow keeps the memfd at its largest image, so it doesn't grow it again
    switch (linux.ftruncate(gpu.image_memfds[0].fd, 0)) {
        .SUCCESS => {},
        else => |e| errExit("ftruncate of the image's memfd failed, errno {d}", .{@backingInt(e)}),
    }
    {
        var err: vow.CreateImageError = undefined;
        if (gpu.createImage(&err, .main, 4, 4, .default)) {
            errExit("createImage succeeded with its memfd short", .{});
        } else |_| if (err.kind != .sop_exited) errExit("vow error: {f}", .{err});
    }
    gpu.deinit(.default);
    var buffer: [64 * 1024]u8 = undefined;
    const expected = "the app's memfd for image main is 0 bytes, not ";
    const log = sopLogSince(sop_log_start, &buffer);
    if (std.mem.indexOf(u8, log, expected) == null) errExit(
        "sop's log doesn't have '{s}', but this:\n{s}",
        .{ expected, log },
    );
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
        gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 0, 0, 1, 1 } });
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    // without dispatch, vow has the image drawing
    expectPanic(&gpu, .{ .pass = &frame }, "panic: API misuse: a Frame written while sop " ++
        "reads its frame");
    gpu.deinit(.default);
}

fn initDevice(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) vow.Gpu {
    while (true) {
        var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
        loadVulkan(&gpu);
        devices.create(&gpu, devices.pickAny(&gpu).index, device_timeout_ms) catch continue;
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
        }
        return gpu;
    }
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
        gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    if (holdDraw(gpu)) {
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
        .alloc_device_list = "has been finishing image main's draw for over " ++ request_timeout_text ++ " ms, holding up " ++
            "alloc_device_list",
        .dealloc_device_list = "has been finishing image main's draw for over " ++ request_timeout_text ++ " ms, holding up " ++
            "dealloc_device_list",
    };
}

/// Holds sop finishing image main's draw. Returns whether it's in the request.
fn holdDraw(gpu: *vow.Gpu) bool {
    const frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 0, 0, 1, 1 } });
    control.hangNext("vkResetFences", .{});
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(
            &err,
            .main,
            .{ .draw_timeout = .{ .millis = request_timeout_ms } },
            .default,
        ) catch
            errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("sop held finishing the image's draw");
    control.awaitAnswer(.hung, "vkResetFences");
    return switch (gpu.impl.shared.status.owner.load(.acquire)) {
        .request, .request_return_wanted => true,
        .operating, .operating_return_wanted => false,
        .idle => errExit("sop is idle, hung in vkResetFences", .{}),
        _ => |owner| errExit("sop's owner is {f}", .{owner}),
    };
}

fn awaitImageDrawn(gpu: *vow.Gpu, id: vow.ImageId) void {
    deadline.waitFor("an image's draw");
    while (!gpu.imageDrawn(id)) {
        if (gpu.imageFailure(id)) |failure| errExit("vow error: {f}", .{failure});
        if (!gpuReadable(gpu, -1)) unreachable;
        var err: vow.DispatchError = undefined;
        gpu.dispatch(&err) catch errExit("vow error: {f}", .{err});
    }
}

/// call itself, another call, and another call's Resume are misuse.
fn expectTimedOutMisuse(gpu: *vow.Gpu, call: Call) void {
    if (!std.debug.runtime_safety) return;
    const others: [2]Call = if (call == .allocDeviceList)
        .{ .loadVulkan, .loadVulkanResume }
    else
        .{ .allocDeviceList, .allocDeviceListResume };
    for ([_]Call{ call, others[0], others[1] }) |misused| {
        var buffer: [256]u8 = undefined;
        const expected = std.fmt.bufPrint(
            &buffer,
            "panic: API misuse: {t} after {t} timed out, which only {t}Resume, or " ++
                "deinit, can follow",
            .{ misused, call, call },
        ) catch unreachable;
        expectPanic(gpu, .{ .call = misused }, expected);
    }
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
    if (ms != request_timeout_ms) errExit(
        "vow's timeout error says {d} ms, not {d}",
        .{ ms, request_timeout_ms },
    );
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
    const vow_log_start = vow_log.text().len;
    deadline.waitFor("Gpu.deinit after a request timed out");
    gpu.deinit(.default);
    var buffer: [256]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buffer,
        "killing sop, which {s}\n",
        .{timed_out},
    ) catch unreachable;
    if (std.mem.indexOfPos(u8, vow_log.text(), vow_log_start, line) == null) errExit(
        "vow didn't log '{s}', but this:\n{s}",
        .{ line[0 .. line.len - 1], vow_log.text()[vow_log_start..] },
    );
    checkSopStack(sop_log_start, function, null);
}

/// With the device lost, which the test layer reports through the marker sop
/// submits at Gpu.deinit, sop has to exit without destroying the device:
/// nothing of it is on the GPU, and freeing it waits on the driver. The test
/// layer hangs the call that destroying it starts with, and says if sop
/// got to it.
fn checkLostDeinit(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) error{KnownDriverFault}!void {
    const sop_log_start = sopLogSize();
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    try devices.create(&gpu, devices.pickAny(&gpu).index, device_timeout_ms);
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    if (std.mem.indexOf(u8, sopLogSince(sop_log_start, &buffer), "as sync files") != null) {
        std.log.info("this device has no sync files, so sop submits no marker at Gpu.deinit", .{});
        gpu.deinit(.default);
        return;
    }
    control.failNext("vkQueueSubmit", vk_error_device_lost);
    control.hangNext("vkDeviceWaitIdle", .{});
    deadline.waitFor("Gpu.deinit with the device lost");
    // long, as only a sop that goes on uses it up
    gpu.deinit(.{ .millis = device_timeout_ms });
    if (control.answeredBeforeExit(.hung, "vkDeviceWaitIdle")) errExit(
        "sop went on destroying the lost device at Gpu.deinit",
        .{},
    );
    const lost = "the device is lost, so sop exits without destroying it";
    if (std.mem.indexOf(u8, sopLogSince(sop_log_start, &buffer), lost) == null) errExit(
        "sop's log doesn't say it found the device lost at Gpu.deinit",
        .{},
    );
}

/// With the device lost, which the test layer reports through the markers
/// that destroyImage's retired renderer and destroyDevice submit, both calls
/// have to succeed. Under the validation layer, sop has to free each
/// marker's fence and semaphore only once a wait says the device is idle.
fn checkLostMarkers(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) error{KnownDriverFault}!void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const picked = devices.pickAny(&gpu);
    if (!picked.sync_files) {
        std.log.info("this device has no sync files, so sop submits no markers", .{});
        gpu.deinit(.default);
        return;
    }
    try devices.create(&gpu, picked.index, device_timeout_ms);
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    failImageDrawAfterSubmit(&gpu);
    control.failNext("vkQueueSubmit", vk_error_device_lost);
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    control.failNext("vkQueueSubmit", vk_error_device_lost);
    {
        var err: vow.DestroyDeviceError = undefined;
        gpu.destroyDevice(&err, .default) catch {
            // deinit kills sop, which logs where it's stuck
            if (err.kind == .timed_out) gpu.deinit(.default);
            errExit("vow error: {f}", .{err});
        };
    }
    gpu.deinit(.default);
}

/// sop's log past start.
/// vkCreateDevice losing the device, as NVIDIA 580.196.07's does now and then.
/// sop's log has to name the call, with its pid, which the kernel's Xid line
/// names, and the same sop has to create the device after.
fn checkLostOnCreate(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) error{KnownDriverFault}!void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    const sop_log_start = sopLogSize();
    control.failNext("vkCreateDevice", vk_error_device_lost);
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms })) {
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
    if (!std.mem.endsWith(u8, line, pid)) errExit(
        "sop logged '{s}' for vkCreateDevice losing the device, not its pid",
        .{line},
    );
    try devices.create(&gpu, index, device_timeout_ms);
    gpu.deinit(.default);
}

/// The signals a terminal sends the app's whole process group, such as
/// Ctrl-C's, can't end or stop sop, or it would skip destroying its device.
/// sop crashing in code without unwind information, as in a driver: vow has to
/// say sop exited, and sop's log has to name the fault, sop's main thread, and
/// the mapping and offset of the instruction.
fn checkCrash(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    const sop_log_start = sopLogSize();
    control.crashNext("vkCreateDevice");
    deadline.waitFor("createDevice to fail with sop crashed");
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms })) {
            errExit("createDevice succeeded with sop crashed in vkCreateDevice", .{});
        } else |_| if (err.kind != .sop_exited) errExit("vow error: {f}", .{&err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLogSince(sop_log_start, &buffer);
    for ([_][]const u8{
        "Segmentation fault at address 0x38\non sop's main thread\npc 0x",
        " is at /memfd:vow-test-crash (deleted)+0x0\n",
        "/memfd:vow-test-crash (deleted)\n",
        "words on the stack that point just past a call, innermost first:\n",
    }) |expected| {
        if (std.mem.indexOf(u8, log, expected) == null) errExit(
            "sop's log after its crash has no '{s}'",
            .{expected[0 .. expected.len - 1]},
        );
    }
    gpu.deinit(.default);
}

/// sop exiting with a child it forked, as a driver can, holding its end of the
/// socket, so vow's end doesn't hang up: at the timeout, vow has to say how sop
/// exited, both from a call and from Gpu.deinit.
fn checkExitWithSocketHeld(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const timeout_ms = 1000;
    {
        var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
        loadVulkan(&gpu);
        const index = devices.pickAny(&gpu).index;
        control.exitWithChildNext("vkCreateDevice", 23);
        deadline.waitFor("createDevice to time out with sop exited");
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = timeout_ms })) {
            errExit("createDevice succeeded with sop exited in vkCreateDevice", .{});
        } else |_| {
            var buffer: [256]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "{f}", .{&err}) catch unreachable;
            if (err.kind != .sop_exited or
                std.mem.indexOf(u8, message, "sop exited with code 23") == null)
            {
                errExit("createDevice with sop exited, its socket held: {s}", .{message});
            }
        }
        const vow_log_start = vow_log.text().len;
        gpu.deinit(.{ .millis = timeout_ms });
        if (vow_log.text().len != vow_log_start) errExit(
            "vow logged '{s}' at Gpu.deinit after a call said sop exited",
            .{vow_log.text()[vow_log_start..]},
        );
        control.disconnect();
    }
    {
        var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
        control.exitWithChildNext("vkDestroyDevice", 23);
        deadline.waitFor("Gpu.deinit with sop exited");
        const vow_log_start = vow_log.text().len;
        gpu.deinit(.{ .millis = timeout_ms });
        const log = vow_log.text()[vow_log_start..];
        const expected = "sop exited with code 23 at Gpu.deinit; sop's log says why\n";
        if (!std.mem.endsWith(u8, log, expected)) errExit(
            "vow logged '{s}' at Gpu.deinit with sop exited, its socket held",
            .{log},
        );
        control.disconnect();
    }
}

/// sop's end of the socket closing with sop still running, as a driver's bug
/// could close it: the call has to say that sop didn't exit, rather than wait
/// for it, and Gpu.deinit has to kill and reap sop.
fn checkSocketClosedEarly(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    control.closeSocketNext("vkCreateDevice", proto.fds.socket);
    deadline.waitFor("createDevice to fail with sop's socket closed");
    var err: vow.CreateDeviceError = undefined;
    if (gpu.createDevice(&err, index, &.{}, .{}, .infinite)) {
        errExit("createDevice succeeded with sop's socket closed", .{});
    } else |_| {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "{f}", .{&err}) catch unreachable;
        const expected = std.fmt.comptimePrint(
            "sop's end of the socket closed, and sop hadn't exited {d} ms later",
            .{vow.Gpu.exit_wait_ms},
        );
        if (err.kind != .sop_exited or std.mem.indexOf(u8, message, expected) == null) errExit(
            "createDevice with sop's socket closed: {s}",
            .{message},
        );
    }
    const sop_pid = gpu.impl.sop_pid;
    deadline.waitFor("Gpu.deinit to kill sop, which closed its socket");
    gpu.deinit(.default);
    switch (linux.waitidPid(.nohang, sop_pid, .keep)) {
        .errno => |e| if (e != .CHILD) errExit("waitid failed, errno {d}", .{@backingInt(e)}),
        else => errExit("Gpu.deinit left sop, which closed its socket, unreaped", .{}),
    }
    control.disconnect();
}

/// A stack overflow on a thread the driver started: sop gives each such
/// thread a signal stack, so its log still has the trace, which names the
/// thread as the driver's.
fn checkStackOverflow(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
    guard: layer_control.Guard,
) void {
    if (guard == .madvise and !hasGuardPages()) {
        std.log.info("Linux has no guard pages that madvise installs, so a stack " ++
            "overflow past them isn't checked", .{});
        return;
    }
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    const sop_log_start = sopLogSize();
    control.overflowNext("vkCreateDevice", guard);
    deadline.waitFor("createDevice to fail with a driver thread's stack overflowed");
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms })) {
            errExit("createDevice succeeded with a driver thread's stack overflowed", .{});
        } else |_| if (err.kind != .sop_exited) errExit("vow error: {f}", .{&err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLogSince(sop_log_start, &buffer);
    for ([_][]const u8{
        "Segmentation fault at address 0x",
        "\non driver thread ",
        // a stripped sop can't unwind
        if (variant.strip_sop) "stack tracing is disabled" else "(the frame above repeats ",
        "words on the stack that point just past a call, innermost first:\n  sp+0x",
    }) |expected| {
        if (std.mem.indexOf(u8, log, expected) == null) errExit(
            "sop's log after a stack overflow has no '{s}': {s}",
            .{ std.mem.trimEnd(u8, expected, "\n"), log },
        );
    }
    if (std.mem.indexOf(u8, log, "Stopping trace after") != null) errExit(
        "sop's trace of a stack overflow stopped early: {s}",
        .{log},
    );
    const skipped = "(the scan skipped 0x";
    switch (guard) {
        .mapping => {},
        .madvise => if (std.mem.indexOf(u8, log, skipped) == null) errExit(
            "sop's log after a stack overflow past guard pages has no '{s}': {s}",
            .{ skipped, log },
        ),
    }
    gpu.deinit(.default);
}

/// Whether this Linux has madvise's guard pages, from 6.13 on.
fn hasGuardPages() bool {
    const size = std.heap.page_size_min;
    const rc = std.os.linux.mmap(
        null,
        size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| errExit("mmap failed, errno {d}", .{@backingInt(e)}),
    }
    const page: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
    defer linux.munmap(page[0..size]);
    const guard = std.os.linux.madvise(page, size, layer_control.madv_guard_install);
    return switch (std.os.linux.errno(guard)) {
        .SUCCESS => true,
        .INVAL => false,
        else => |e| errExit("madvise failed, errno {d}", .{@backingInt(e)}),
    };
}

fn checkTerminalSignals(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) error{KnownDriverFault}!void {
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
    try devices.create(&gpu, devices.pickAny(&gpu).index, device_timeout_ms);
    const vow_log_start = vow_log.text().len;
    gpu.deinit(.{ .millis = device_timeout_ms });
    if (vow_log.text().len != vow_log_start) errExit(
        "vow logged '{s}' at Gpu.deinit after the terminal's signals",
        .{vow_log.text()[vow_log_start..]},
    );
}

fn checkDeinitInDraw(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initDevice(environ, sop_read_buffer, sop_write_buffer);
    _ = holdImageDraw(&gpu);
    const vow_log_start = vow_log.text().len;
    gpu.deinit(.{ .millis = 100 });
    const log = vow_log.text()[vow_log_start..];
    const prefix = "killing sop, stuck in deinit before a driver step, ";
    for ([_][]const u8{ "finishing image main's draw\n", "handling the request draw_image\n" }) |doing| {
        var buffer: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "{s}{s}", .{ prefix, doing }) catch unreachable;
        if (std.mem.indexOf(u8, log, line) != null) break;
    } else errExit("vow didn't log '{s}' and what sop is doing, but '{s}'", .{ prefix, log });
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
    if (!std.os.linux.W.IFEXITED(status) or std.os.linux.W.EXITSTATUS(status) != 0) errExit(
        "the inherited fds check failed, status 0x{x}",
        .{status},
    );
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
    // an app without stdin: sop's has to be /dev/null, not one of its own files
    switch (std.os.linux.errno(std.os.linux.close(0))) {
        .SUCCESS => {},
        else => |e| errExit("close of stdin failed, errno {d}", .{@backingInt(e)}),
    }
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    // until sop execs, its fds are a copy of the test's, which can have the
    // memfd at sop's fd numbers
    loadVulkan(&gpu);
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
            if (std.mem.indexOf(u8, link, name) != null) errExit(
                "sop has the app's fd at its fd {s}",
                .{entry.name},
            );
            if (std.mem.eql(u8, entry.name, "0") and !std.mem.eql(u8, link, "/dev/null")) errExit(
                "sop's stdin is {s}, with the app's closed",
                .{link},
            );
        },
        .end => break,
        .errno => |e| errExit("getdents64 of {s} failed, errno {d}", .{ dir_path, @backingInt(e) }),
    };
    linux.close(.ignore_flush_error, dir);
    // what the libraries sop loads print can't reach the app's stdout
    var std_files: [2]std.os.linux.Statx = undefined;
    for ([_]u8{ 1, 2 }, &std_files) |fd, *file| {
        var path_buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(
            &path_buffer,
            "/proc/{d}/fd/{d}",
            .{ gpu.impl.sop_pid, fd },
            0,
        ) catch unreachable;
        switch (std.os.linux.errno(std.os.linux.statx(
            std.os.linux.AT.FDCWD,
            path,
            0,
            .{ .INO = true },
            file,
        ))) {
            .SUCCESS => {},
            else => |e| errExit("statx of {s} failed, errno {d}", .{ path, @backingInt(e) }),
        }
    }
    if (std_files[0].ino != std_files[1].ino or
        std_files[0].dev_major != std_files[1].dev_major or
        std_files[0].dev_minor != std_files[1].dev_minor)
    {
        errExit("sop's stdout isn't its stderr", .{});
    }
    gpu.deinit(.default);
}

fn checkUnmappableBuffers(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) error{KnownDriverFault}!void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    for ([_]enum { createDevice, zero_timeout }{ .createDevice, .zero_timeout }) |call| {
        control.failNextHostImport(vk_error_invalid_external_handle);
        control.unmappableNextExport();
        var attempt: u8 = 1;
        while (true) : (attempt += 1) {
            var err: vow.CreateDeviceError = undefined;
            const created = switch (call) {
                .createDevice => if (gpu.createDevice(
                    &err,
                    index,
                    &.{},
                    .{},
                    .{ .millis = device_timeout_ms },
                )) true else |_| false,
                // resumed from the create's reply through sop's destroy of the
                // device
                .zero_timeout => blk: {
                    const timeout: vow.Timeout = .{ .millis = 0 };
                    if (gpu.createDevice(&err, index, &.{}, .{}, timeout)) {
                        break :blk true;
                    } else |_| if (err.kind != .timed_out) break :blk false;
                    while (true) {
                        deadline.waitFor("createDeviceResume with the buffers unmappable");
                        if (!gpuReadable(&gpu, -1)) unreachable;
                        if (gpu.createDeviceResume(&err, timeout)) {
                            break :blk true;
                        } else |_| if (err.kind != .timed_out) break :blk false;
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
                    gpu.deinit(.{ .millis = device_timeout_ms });
                    return;
                },
                else => {},
            }
            errExit("{t}: vow error: {f}", .{ call, &err });
        }
        checkState(&gpu, .no_device);
    }
    try devices.create(&gpu, index, device_timeout_ms);
    const vow_log_start = vow_log.text().len;
    gpu.deinit(.{ .millis = device_timeout_ms });
    if (vow_log.text().len != vow_log_start) errExit(
        "vow logged '{s}' at Gpu.deinit after the buffers were unmappable",
        .{vow_log.text()[vow_log_start..]},
    );
}

fn checkUnmappableImage(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) error{KnownDriverFault}!void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    control.failNextHostImport(vk_error_invalid_external_handle);
    try devices.pickAndCreate(&gpu, device_timeout_ms);
    if (gpu.impl.state.created.host_memory != .dma_buf) errExit(
        "sop imports memfds with the import failed",
        .{},
    );
    for ([_]enum { createImage, zero_timeout }{ .createImage, .zero_timeout }) |call| {
        control.unmappableNextExport();
        var err: vow.CreateImageError = undefined;
        const created = switch (call) {
            .createImage => if (gpu.createImage(&err, .main, 4, 4, .default)) true else |_| false,
            // resumed from the create's reply through sop's destroy of the
            // image
            .zero_timeout => blk: {
                const timeout: vow.Timeout = .{ .millis = 0 };
                if (gpu.createImage(&err, .main, 4, 4, timeout)) {
                    break :blk true;
                } else |_| if (err.kind != .timed_out) break :blk false;
                while (true) {
                    deadline.waitFor("createImageResume with the image unmappable");
                    if (!gpuReadable(&gpu, -1)) unreachable;
                    if (gpu.createImageResume(&err, timeout)) {
                        break :blk true;
                    } else |_| if (err.kind != .timed_out) break :blk false;
                }
            },
        };
        if (created) errExit("{t} succeeded with the image's dma-buf unmappable", .{call});
        if (err.message != .mmap_dma_buf) errExit("{t}: vow error: {f}", .{ call, &err });
    }
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    const vow_log_start = vow_log.text().len;
    gpu.deinit(.{ .millis = device_timeout_ms });
    if (vow_log.text().len != vow_log_start) errExit(
        "vow logged '{s}' at Gpu.deinit after the image was unmappable",
        .{vow_log.text()[vow_log_start..]},
    );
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
        if (gpu.loadVulkan(&err, .default)) {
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
    if (!std.mem.eql(u8, message, expected)) errExit(
        "loadVulkan's error is '{s}', not '{s}'",
        .{ message, expected },
    );
    gpu.deinit(.default);
}

/// A preloaded library's constructor, before sop's main sets up its
/// pthread_create and its signals. For interrupt, the app blocks SIGINT, as
/// an app that reads it from a signalfd does, and sop inherits the mask.
fn checkBeforeMain(
    environ: std.process.Environ,
    layer_dir: []const u8,
    at_load: layer_control.AtLoad,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var interrupt: std.os.linux.sigset_t = std.os.linux.sigemptyset();
    std.os.linux.sigaddset(&interrupt, .INT);
    if (at_load == .interrupt) setSignalMask(std.os.linux.SIG.BLOCK, &interrupt);
    var gpu = initGpu(
        preloadEnviron(environ, layer_dir, at_load),
        sop_read_buffer,
        sop_write_buffer,
    );
    if (at_load == .interrupt) setSignalMask(std.os.linux.SIG.UNBLOCK, &interrupt);
    loadVulkan(&gpu);
    gpu.deinit(.default);
}

/// loadVulkan times out claiming a sop the test layer holds before its main,
/// and loadVulkanResume gets its result once the layer lets sop go.
fn checkLoadVulkanClaim(
    environ: std.process.Environ,
    layer_dir: []const u8,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(
        preloadEnviron(environ, layer_dir, .hang),
        sop_read_buffer,
        sop_write_buffer,
    );
    deadline.waitFor("the test layer to connect from before sop's main");
    control.awaitConnect();
    control.awaitAnswer(.hung, "load");
    deadline.waitFor("loadVulkan's timeout with sop held before its main");
    {
        var err: vow.LoadVulkanError = undefined;
        if (gpu.loadVulkan(&err, .{ .millis = request_timeout_ms })) {
            errExit("loadVulkan succeeded with sop held before its main", .{});
        } else |_| expectTimedOut(vow.LoadVulkanError, &err, .return_for_request);
    }
    expectTimedOutMisuse(&gpu, .loadVulkan);
    control.unstall();
    deadline.waitFor("loadVulkanResume once sop is let go");
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkanResume(&err, .{ .millis = device_timeout_ms }) catch
            errExit("vow error: {f}", .{err});
    }
    gpu.deinit(.default);
}

/// environ, with the test layer preloaded into sop to do at_load.
fn preloadEnviron(
    environ: std.process.Environ,
    layer_dir: []const u8,
    at_load: layer_control.AtLoad,
) std.process.Environ {
    var count: usize = 0;
    for (environ.block.slice) |maybe_entry| {
        const entry = std.mem.span(maybe_entry.?);
        if (std.mem.startsWith(u8, entry, "LD_PRELOAD=")) continue;
        if (count == library_environ.len - 2) errExit("over {d} environment variables", .{count});
        library_environ[count] = entry.ptr;
        count += 1;
    }
    library_environ[count] = (std.fmt.bufPrintSentinel(
        &library_path_variable,
        "LD_PRELOAD={s}/libVkLayer_vow_test.so",
        .{layer_dir},
        0,
    ) catch errExit("{s} is too long a path", .{layer_dir})).ptr;
    library_environ[count + 1] = switch (at_load) {
        inline else => |tag| layer_control.at_load_variable ++ "=" ++ @tagName(tag),
    };
    library_environ[count + 2] = null;
    return .{ .block = .{ .slice = library_environ[0 .. count + 2 :null] } };
}

fn setSignalMask(how: u32, set: *const std.os.linux.sigset_t) void {
    switch (std.os.linux.errno(std.os.linux.sigprocmask(how, set, null))) {
        .SUCCESS => {},
        else => |e| errExit("sigprocmask failed, errno {d}", .{@backingInt(e)}),
    }
}

/// Each create of createDevice's resources failing, which the test layer has
/// leave a stale handle, as a driver can: sop must destroy only what it made.
fn checkFailedCreates(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    const Case = struct {
        function: []const u8,
        /// In the message, naming the record the call was for.
        named: ?[]const u8 = null,
    };
    for ([_]Case{
        .{ .function = "vkCreateDescriptorSetLayout" },
        .{ .function = "vkCreatePipelineLayout" },
        .{ .function = "vkCreateShaderModule", .named = "shader of pipeline solid failed" },
        .{ .function = "vkCreateGraphicsPipelines", .named = "for pipeline solid failed" },
        .{ .function = "vkCreateImage", .named = "for texture texture failed" },
        .{ .function = "vkCreateImageView", .named = "for texture texture failed" },
        .{ .function = "vkCreateSampler", .named = "for sampler sampler failed" },
        .{ .function = "vkCreateDescriptorPool" },
        .{ .function = "vkCreateBuffer" },
    }) |case| {
        const function = case.function;
        var lost: u8 = 0;
        while (true) {
            const init_log_start = sopLogSize();
            var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
            loadVulkan(&gpu);
            const index = devices.pickAny(&gpu).index;
            control.failNext(function, vk_error_out_of_device_memory);
            deadline.waitFor("createDevice with a create failed");
            var err: vow.CreateDeviceError = undefined;
            if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms })) {
                errExit("createDevice succeeded with {s} failed", .{function});
            } else |_| switch (err.kind) {
                .out_of_device_memory => {},
                // NVIDIA's vkCreateDevice sometimes fails with device_lost,
                // before the create the test layer fails, so a new sop has
                // the layer fail it again
                .device_lost => {
                    lost += 1;
                    if (lost == 3) errExit(
                        "createDevice with {s} failed: vkCreateDevice lost the device {d} times",
                        .{ function, lost },
                    );
                    gpu.deinit(.default);
                    continue;
                },
                .sop_exited, .timed_out => {
                    var call_buffer: [128]u8 = undefined;
                    const call = std.fmt.bufPrint(
                        &call_buffer,
                        "createDevice, with the test layer failing {s},",
                        .{function},
                    ) catch unreachable;
                    devices.knownDriverFault(call, &err.message, init_log_start);
                    gpu.deinit(.default);
                    continue;
                },
                else => errExit("createDevice with {s} failed: {f}", .{ function, &err }),
            }
            if (case.named) |named| {
                var buffer: [256]u8 = undefined;
                const message = std.fmt.bufPrint(&buffer, "{f}", .{&err}) catch
                    errExit("createDevice's error doesn't fit {d} bytes", .{buffer.len});
                if (std.mem.indexOf(u8, message, named) == null) errExit(
                    "createDevice with {s} failed without \"{s}\": {s}",
                    .{ function, named, message },
                );
            }
            gpu.deinit(.default);
            control.disconnect();
            break;
        }
    }
}

/// Two threads crashing at once: the second waits for the first's trace,
/// which then ends sop with SIGABRT.
fn checkCrashOnTwoThreads(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    const sop_log_start = sopLogSize();
    control.crashOnTwoThreadsNext("vkCreateDevice");
    deadline.waitFor("createDevice to fail with sop crashed on two threads");
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms })) {
            errExit("createDevice succeeded with sop crashed on two threads", .{});
        } else |_| {
            var buffer: [256]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "{f}", .{&err}) catch unreachable;
            if (err.kind != .sop_exited or
                std.mem.indexOf(u8, message, "killed by signal 6") == null)
            {
                var log_buffer: [64 * 1024]u8 = undefined;
                errExit("createDevice with sop crashed on two threads: {s}; sop's log: {s}", .{
                    message,
                    sopLogSince(sop_log_start, &log_buffer),
                });
            }
        }
    }
    gpu.deinit(.default);
}

/// proto.stack_signal from a process other than the app, as a `kill -USR1`
/// of the app's process group sends: sop ignores it.
fn checkStackSignalFromOther(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const sop_pid = gpu.impl.sop_pid;
    const pid = switch (linux.fork()) {
        .child => switch (std.os.linux.errno(std.os.linux.kill(sop_pid, proto.stack_signal))) {
            .SUCCESS => std.os.linux.exit_group(0),
            else => std.os.linux.exit_group(1),
        },
        .parent => |pid| pid,
        .parent_errno => |e| errExit("fork failed, errno {d}", .{@backingInt(e)}),
    };
    const status = switch (linux.waitpid(.block, pid)) {
        .status => |status| status,
        .errno => |e| errExit("waitpid failed, errno {d}", .{@backingInt(e)}),
    };
    if (!std.os.linux.W.IFEXITED(status) or std.os.linux.W.EXITSTATUS(status) != 0) errExit(
        "the kill of sop with the stack signal failed, status 0x{x}",
        .{status},
    );
    const index = devices.pickAny(&gpu).index;
    var err: vow.CreateDeviceError = undefined;
    gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms }) catch
        errExit("createDevice after another process sent the stack signal: {f}", .{&err});
    gpu.deinit(.default);
}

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
    return switch (linux.preadAll(sop_log.fd(), buffer, start)) {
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
) error{KnownDriverFault}!void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    try devices.create(&gpu, devices.pickAny(&gpu).index, device_timeout_ms);
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    control.failNext("vkDeviceWaitIdle", vk_error_out_of_device_memory);
    deadline.waitFor("Gpu.deinit with vkDeviceWaitIdle failing");
    const sop_log_start = sopLogSize();
    const vow_log_start = vow_log.text().len;
    gpu.deinit(.{ .millis = device_timeout_ms });
    const expected = "sop exited with code 1 at Gpu.deinit; sop's log says why\n";
    if (std.mem.indexOfPos(u8, vow_log.text(), vow_log_start, expected) == null) errExit(
        "vow didn't log sop's failed exit at Gpu.deinit",
        .{},
    );
    var buffer: [64 * 1024]u8 = undefined;
    const log = sopLogSince(sop_log_start, &buffer);
    const failure = "vkDeviceWaitIdle of a destroyed device failed with " ++
        "error_out_of_device_memory";
    if (std.mem.indexOf(u8, log, failure) == null) errExit(
        "sop's log doesn't say vkDeviceWaitIdle failed at Gpu.deinit",
        .{},
    );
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
        .sop_stderr = .{ .fd = sop_log.fd() },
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
        gpu.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch
            errExit("vow error: {f}", .{err});
    }
    control.accept();
}

/// The test layer in the current sop, which stands in for a driver that hangs.
var control: layer_control.Control = undefined;

/// A call times out, and sop finishes it before Gpu.deinit, which then has to
/// end sop as usual, not kill it.
fn checkDeinitAfterFinish(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    control.hangNext("vkCreateDevice", .{});
    deadline.waitFor("createDevice with a timeout of 0, before Gpu.deinit");
    expectHeld(&gpu, .createDevice, index, "vkCreateDevice");
    control.unstall();
    deadline.waitFor("sop to finish createDevice");
    if (!gpuReadable(&gpu, -1)) unreachable;
    const vow_log_start = vow_log.text().len;
    const sop_log_start = sopLogSize();
    deadline.waitFor("Gpu.deinit after sop finished the timed-out call");
    gpu.deinit(.default);
    const log = vow_log.text()[vow_log_start..];
    if (std.mem.indexOf(u8, log, "killing sop") != null) errExit(
        "Gpu.deinit killed sop, which had finished the call:\n{s}",
        .{log},
    );
    var buffer: [64 * 1024]u8 = undefined;
    const sop_lines = sopLogSince(sop_log_start, &buffer);
    if (std.mem.indexOf(u8, sop_lines, "vow is killing") != null) errExit(
        "sop's log has a kill after it finished the call:\n{s}",
        .{sop_lines},
    );
}

fn checkStuckSop(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
) void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    control.hangNext("vkCreateDevice", .{ .block_signals = true });
    deadline.waitFor("createDevice's timeout with every signal blocked");
    expectDeviceTimeout(&gpu, index, .first);
    control.awaitAnswer(.hung, "vkCreateDevice");
    deadline.waitFor("Gpu.deinit with sop's signals blocked");
    const sop_pid = gpu.impl.sop_pid;
    gpu.deinit(.default);
    expectStep("createDevice", "vkCreateDevice");

    const log = vow_log.text();
    if (std.mem.indexOf(u8, log, "sop didn't print its stack") == null) errExit(
        "vow logged nothing about the stuck sop",
        .{},
    );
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
) error{KnownDriverFault}!void {
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const index = devices.pickAny(&gpu).index;
    deadline.waitFor("createDevice before holding destroyDevice");
    try devices.create(&gpu, index, device_timeout_ms);
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    control.hangNext("vkDeviceWaitIdle", .{});
    deadline.waitFor("destroyDevice's timeout");
    expectDestroyTimeout(&gpu, .first);
    control.awaitAnswer(.hung, "vkDeviceWaitIdle");
    deadline.waitFor("Gpu.deinit with sop held in destroyDevice");
    const sop_log_start = sopLogSize();
    gpu.deinit(.default);
    expectStep("destroyDevice", "vkDeviceWaitIdle");
    checkSopStack(sop_log_start, "vkDeviceWaitIdle", null);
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
    /// The sop function that makes the call, when ReleaseSmall inlines it
    /// into its caller. The unwinder shows no inlined frames, so the stack
    /// then shows the caller's call to this function instead.
    inlined_caller: ?[]const u8 = null,
};

/// Long enough for sop's work before the hung call, beside the other tests,
/// almost always. A step check that sop didn't get to in time runs again,
/// with longer.
const first_deinit_timeout_ms = 1000;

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
    .{
        .request = .deinit,
        .function = "vkDestroyInstance",
        .step = "vkDestroyInstance",
        .inlined_caller = "freeVulkanAtHangUp",
    },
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
    var deinit_timeout_ms: u32 = first_deinit_timeout_ms;
    while (true) : (attempt += 1) {
        switch (checkStepOnce(environ, sop_read_buffer, sop_write_buffer, case, deinit_timeout_ms)) {
            .checked => return,
            .too_slow => {
                if (deinit_timeout_ms * 4 > device_timeout_ms) errExit(
                    "sop didn't get to {s} within {d} ms of Gpu.deinit",
                    .{ case.function, deinit_timeout_ms },
                );
                std.log.info("sop didn't get to {s} within {d} ms of Gpu.deinit, so again " ++
                    "with 4 times that", .{ case.function, deinit_timeout_ms });
                deinit_timeout_ms *= 4;
            },
            // NVIDIA's vkCreateDevice sometimes fails with device_lost
            .device_lost => if (attempt == 3) errExit(
                "{s}: vkCreateDevice lost the device {d} times",
                .{ case.function, attempt },
            ),
            // devices counts each toward the test's limit
            .known_driver_fault => {},
        }
    }
}

fn checkStepOnce(
    environ: std.process.Environ,
    sop_read_buffer: *[vow.Gpu.sop_read_buffer_size]u8,
    sop_write_buffer: *[vow.Gpu.sop_write_buffer_size]u8,
    case: *const StepCase,
    deinit_timeout_ms: u32,
) enum { checked, device_lost, too_slow, known_driver_fault } {
    const init_log_start = sopLogSize();
    var gpu = initGpu(environ, sop_read_buffer, sop_write_buffer);
    loadVulkan(&gpu);
    const picked = devices.pickAny(&gpu);
    const index = picked.index;
    if (case.retired_renderer and !picked.sync_files) {
        std.log.info("this device has no sync files, so it doesn't take destroyDevice's " ++
            "step {s}", .{case.step});
        gpu.deinit(.default);
        return .checked;
    }
    if (case.request != .createDevice) {
        devices.create(&gpu, index, device_timeout_ms) catch return .known_driver_fault;
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
        }
    }
    if (case.retired_renderer) retireImageRenderer(&gpu);
    if (case.live_image) {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    if (case.fail) |function| control.failNext(function, vk_error_out_of_device_memory);
    control.hangNext(case.function, .{});
    switch (case.request) {
        .deinit => switch (checkDeinitStep(&gpu, case, deinit_timeout_ms)) {
            .checked => return .checked,
            .too_slow => return .too_slow,
        },
        .createDevice, .destroyDevice => {},
    }
    const request: DeviceRequest = switch (case.request) {
        .createDevice => .createDevice,
        .destroyDevice => .destroyDevice,
        .deinit => unreachable,
    };
    var call_buffer: [128]u8 = undefined;
    const call = std.fmt.bufPrint(&call_buffer, "{t}, with the test layer to hang {s},", .{
        request,
        case.function,
    }) catch unreachable;
    var called = deviceCall(&gpu, request, index, .first);
    if (case.retired_renderer) control.unstall();
    deadline.waitFor(case.function);
    if (resumeUntilAnswer(&gpu, request, index, called)) |finished| {
        called = finished;
        switch (called) {
            .device_lost => {
                gpu.deinit(.default);
                return .device_lost;
            },
            .sop_exited => |*message| {
                devices.knownDriverFault(call, message, init_log_start);
                gpu.deinit(.default);
                return .known_driver_fault;
            },
            .timed_out => unreachable,
            .finished => {},
        }
        if (case.on_every_device) errExit("{t} finished without calling {s}, of step {s}", .{
            case.request,
            case.function,
            case.step,
        });
        std.log.info("this device doesn't take {t}'s step {s}, which calls {s}", .{
            case.request,
            case.step,
            case.function,
        });
        gpu.deinit(.default);
        return .checked;
    }
    if (!control.answeredBeforeExit(.hung, case.function)) {
        const ended = callUntilDone(&gpu, request, index);
        if (ended != .sop_exited) errExit(
            "the test layer's socket closed before it answered hung in {s}, and {t} ended {t}",
            .{ case.function, request, ended },
        );
        devices.knownDriverFault(call, &ended.sop_exited, init_log_start);
        gpu.deinit(.default);
        return .known_driver_fault;
    }
    const sop_log_start = sopLogSize();
    gpu.deinit(.default);
    expectStep(@tagName(case.request), case.step);
    checkSopStack(sop_log_start, case.function, case.inlined_caller);
    return .checked;
}

/// Gpu.deinit with the test layer hanging case's function in sop's
/// destroying of the device.
fn checkDeinitStep(
    gpu: *vow.Gpu,
    case: *const StepCase,
    deinit_timeout_ms: u32,
) enum { checked, too_slow } {
    deadline.waitFor(case.function);
    const sop_log_start = sopLogSize();
    const vow_log_start = vow_log.text().len;
    gpu.deinit(.{ .millis = deinit_timeout_ms });
    const timed_out = std.mem.indexOfPos(
        u8,
        vow_log.text(),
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
        return .checked;
    }
    // a sop killed before it got to the hang is in an earlier step
    if (!control.answeredBeforeExit(.hung, case.function)) return .too_slow;
    expectStep("deinit", case.step);
    checkSopStack(sop_log_start, case.function, case.inlined_caller);
    return .checked;
}

/// Draws the image, failing the draw after its submit, then destroys it with
/// the marker that sop's retired renderer waits for stalled. For a device
/// with sync files.
fn retireImageRenderer(gpu: *vow.Gpu) void {
    failImageDrawAfterSubmit(gpu);
    control.stallNextSubmit();
    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    control.awaitAnswer(.stalled, "vkQueueSubmit");
}

/// Creates the image and draws it, failing the draw after its submit, where
/// sop exports the frame's sync file, so that destroying it retires its
/// renderer behind a marker. For a device with sync files.
fn failImageDrawAfterSubmit(gpu: *vow.Gpu) void {
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, 4, 4, .default) catch errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 0, 0, 1, 1 } });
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
        {
            var err: vow.DispatchError = undefined;
            gpu.dispatch(&err) catch errExit("vow error: {f}", .{err});
        }
    }
}

const Attempt = enum { first, resumed };

/// With sop held in a driver call, logSopStacks has to log sop's threads and
/// return addresses, and leave sop to finish the call.
fn expectSopStacks(gpu: *const vow.Gpu) void {
    const vow_log_start = vow_log.text().len;
    deadline.waitFor("logSopStacks");
    gpu.logSopStacks();
    const log = vow_log.text()[vow_log_start..];
    for ([_][]const u8{
        "the app asked for sop's stacks",
        "sop thread ",
        "sop's executable mappings:\n",
        ": 0x",
    }) |expected| {
        if (std.mem.indexOf(u8, log, expected) == null) errExit(
            "logSopStacks didn't log '{s}', but this:\n{s}",
            .{ expected, log },
        );
    }
}

/// createDevice, with the test layer holding sop in vkCreateDevice, has to
/// fail with timed_out.
fn expectDeviceTimeout(gpu: *vow.Gpu, index: u32, attempt: Attempt) void {
    var err: vow.CreateDeviceError = undefined;
    const timeout: vow.Timeout = .{ .millis = 50 };
    const created = switch (attempt) {
        .first => gpu.createDevice(&err, index, &.{}, .{}, timeout),
        .resumed => gpu.createDeviceResume(&err, timeout),
    };
    if (created) {
        errExit("createDevice succeeded while sop is held", .{});
    } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{&err});
}

/// destroyDevice, with the test layer holding sop in vkDeviceWaitIdle, has to
/// fail with timed_out.
fn expectDestroyTimeout(gpu: *vow.Gpu, attempt: Attempt) void {
    var err: vow.DestroyDeviceError = undefined;
    const timeout: vow.Timeout = .{ .millis = 50 };
    const destroyed = switch (attempt) {
        .first => gpu.destroyDevice(&err, timeout),
        .resumed => gpu.destroyDeviceResume(&err, timeout),
    };
    if (destroyed) {
        errExit("destroyDevice succeeded while sop is held", .{});
    } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{err});
}

/// That vow's last stuck sop was at step of request.
fn expectStep(request: []const u8, step: []const u8) void {
    const prefix = "killing sop, stuck in ";
    const log = vow_log.text();
    const start = std.mem.lastIndexOf(u8, log, prefix) orelse
        errExit("vow didn't log the step of the sop it killed", .{});
    const line = log[start + prefix.len .. std.mem.indexOfScalarPos(u8, log, start, '\n').?];
    var buffer: [128]u8 = undefined;
    const expected = std.fmt.bufPrint(&buffer, "{s} at the driver step {s}", .{
        request,
        step,
    }) catch unreachable;
    if (!std.mem.eql(u8, line, expected)) errExit(
        "vow logged sop stuck in '{s}', not '{s}'",
        .{ line, expected },
    );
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

/// Waits until gpu's fd is readable, then dispatches, or until its next
/// timeout: returns whether it dispatched.
/// Whether sop's fd turns readable within timeout_ms, -1 for none.
fn gpuReadable(gpu: *const vow.Gpu, timeout_ms: i32) bool {
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    return switch (linux.poll(&fds, timeout_ms)) {
        .ready => |ready| ready != 0,
        .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
    };
}

const DeviceRequest = enum { createDevice, destroyDevice };
const Called = union(enum) {
    finished,
    timed_out,
    device_lost,
    /// The error, for devices.knownDriverFault.
    sop_exited: proto.ErrorMessage,
};

/// With a timeout of 0.
fn deviceCall(
    gpu: *vow.Gpu,
    request: DeviceRequest,
    index: u32,
    attempt: Attempt,
) Called {
    const timeout: vow.Timeout = .{ .millis = 0 };
    switch (request) {
        .createDevice => {
            var err: vow.CreateDeviceError = undefined;
            const created = switch (attempt) {
                .first => gpu.createDevice(&err, index, &.{}, .{}, timeout),
                .resumed => gpu.createDeviceResume(&err, timeout),
            };
            created catch
                return switch (err.kind) {
                    .timed_out => .timed_out,
                    .device_lost => .device_lost,
                    .sop_exited => .{ .sop_exited = err.message },
                    else => errExit("vow error: {f}", .{&err}),
                };
        },
        .destroyDevice => {
            var err: vow.DestroyDeviceError = undefined;
            const destroyed = switch (attempt) {
                .first => gpu.destroyDevice(&err, timeout),
                .resumed => gpu.destroyDeviceResume(&err, timeout),
            };
            destroyed catch
                return switch (err.kind) {
                    .timed_out => .timed_out,
                    .sop_exited => .{ .sop_exited = err.message },
                };
        },
    }
    return .finished;
}

/// Resumes the request each time sop's fd is readable, until the layer
/// answers (null) or it finishes. The first call's claim can time out before
/// the request is sent.
fn resumeUntilAnswer(gpu: *vow.Gpu, request: DeviceRequest, index: u32, first: Called) ?Called {
    var called = first;
    while (called == .timed_out) {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = control.layer.?, .events = std.os.linux.POLL.IN, .revents = 0 },
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        if (fds[0].revents != 0) return null;
        called = deviceCall(gpu, request, index, .resumed);
    }
    return called;
}

/// The layer has to hold the request in function.
fn expectHeld(gpu: *vow.Gpu, request: DeviceRequest, index: u32, function: []const u8) void {
    const first = deviceCall(gpu, request, index, .first);
    if (resumeUntilAnswer(gpu, request, index, first)) |*called| switch (called.*) {
        .sop_exited => |*message| errExit(
            "{t} with a timeout of 0 failed while sop is held: {f}",
            .{ request, message },
        ),
        else => errExit("{t} with a timeout of 0 ended {t} while sop is held", .{ request, called.* }),
    };
    control.awaitAnswer(.hung, function);
}

/// Resumes the request each time sop's fd is readable, until it finishes.
fn callUntilDone(gpu: *vow.Gpu, request: DeviceRequest, index: u32) Called {
    while (true) {
        if (!gpuReadable(gpu, -1)) unreachable;
        const called = deviceCall(gpu, request, index, .resumed);
        if (called != .timed_out) return called;
    }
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
                .pass => |frame| frame.pass(.load),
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
            gpu.loadVulkan(&err, .default) catch {};
        },
        .allocDeviceList => {
            var err: vow.AllocDeviceListError = undefined;
            _ = gpu.allocDeviceList(&err, .default) catch {};
        },
        .deallocDeviceList => {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch {};
        },
        .readDevice => {
            var err: vow.ReadDeviceError = undefined;
            _ = gpu.readDevice(&err, .default) catch {};
        },
        .createDevice => {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(&err, 0, &.{}, .{}, .default) catch {};
        },
        .destroyDevice => {
            var err: vow.DestroyDeviceError = undefined;
            gpu.destroyDevice(&err, .default) catch {};
        },
        .attachWindow => {
            var err: vow.AttachWindowError = undefined;
            gpu.attachWindow(&err, .main, .{
                .width = 1,
                .height = 1,
                .handle = .{ .wayland = 1 },
            }, .default) catch {};
        },
        .detachWindow => {
            var err: vow.DetachWindowError = undefined;
            gpu.detachWindow(&err, .main, .{}, .default) catch {};
        },
        .resizeWindow => {
            var err: vow.ResizeWindowError = undefined;
            gpu.resizeWindow(&err, .main, 1, 1, .{}, .default) catch {};
        },
        .newWindowImages => {
            var err: vow.NewWindowImagesError = undefined;
            _ = gpu.newWindowImages(&err, .main, .default) catch {};
        },
        .setWindowBuffers => {
            var err: vow.SetWindowBuffersError = undefined;
            gpu.setWindowBuffers(&err, .main, .{ .ids = &.{ 1, 2 }, .explicit_sync = null }, .default) catch {};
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
            gpu.createImage(&err, .main, 1, 1, .default) catch {};
        },
        .destroyImage => {
            var err: vow.DestroyImageError = undefined;
            gpu.destroyImage(&err, .main, .{}, .default) catch {};
        },
        .beginImageFrame => _ = gpu.beginImageFrame(.main),
        .drawImage => {
            var err: vow.DrawImageError = undefined;
            gpu.drawImage(&err, .main, .{}, .default) catch {};
        },
        .imageDrawn => _ = gpu.imageDrawn(.main),
        .imageFailure => _ = gpu.imageFailure(.main),
        .imagePixels => _ = gpu.imagePixels(.main),
        .loadVulkanResume => {
            var err: vow.LoadVulkanError = undefined;
            _ = gpu.loadVulkanResume(&err, .default) catch {};
        },
        .allocDeviceListResume => {
            var err: vow.AllocDeviceListError = undefined;
            _ = gpu.allocDeviceListResume(&err, .default) catch {};
        },
        .deallocDeviceListResume => {
            var err: vow.DeallocDeviceListError = undefined;
            _ = gpu.deallocDeviceListResume(&err, .default) catch {};
        },
        .createDeviceResume => {
            var err: vow.CreateDeviceError = undefined;
            _ = gpu.createDeviceResume(&err, .default) catch {};
        },
        .destroyDeviceResume => {
            var err: vow.DestroyDeviceError = undefined;
            _ = gpu.destroyDeviceResume(&err, .default) catch {};
        },
        .attachWindowResume => {
            var err: vow.AttachWindowError = undefined;
            _ = gpu.attachWindowResume(&err, .default) catch {};
        },
        .detachWindowResume => {
            var err: vow.DetachWindowError = undefined;
            _ = gpu.detachWindowResume(&err, .default) catch {};
        },
        .resizeWindowResume => {
            var err: vow.ResizeWindowError = undefined;
            _ = gpu.resizeWindowResume(&err, .default) catch {};
        },
        .newWindowImagesResume => {
            var err: vow.NewWindowImagesError = undefined;
            _ = gpu.newWindowImagesResume(&err, .default) catch {};
        },
        .setWindowBuffersResume => {
            var err: vow.SetWindowBuffersError = undefined;
            _ = gpu.setWindowBuffersResume(&err, .default) catch {};
        },
        .createImageResume => {
            var err: vow.CreateImageError = undefined;
            _ = gpu.createImageResume(&err, .default) catch {};
        },
        .destroyImageResume => {
            var err: vow.DestroyImageError = undefined;
            _ = gpu.destroyImageResume(&err, .default) catch {};
        },
        .drawImageResume => {
            var err: vow.DrawImageError = undefined;
            _ = gpu.drawImageResume(&err, .default) catch {};
        },
    }
}

fn sopLogSize() u63 {
    return switch (linux.fileSize(sop_log.fd())) {
        .size => |size| @intCast(size),
        .errno => |e| errExit("statx of sop's log failed, errno {d}", .{@backingInt(e)}),
    };
}

/// That the stack sop printed into its log past start is whole, and unless sop
/// is stripped, shows sop calling function, where the test layer holds it.
fn checkSopStack(start: u63, function: []const u8, inlined_caller: ?[]const u8) void {
    const header = "exiting, since vow is killing sop stuck here:\n";
    var buffer: [64 * 1024]u8 = undefined;
    const log = switch (linux.preadAll(sop_log.fd(), &buffer, start)) {
        .full => errExit("sop's log is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
    const index = std.mem.indexOf(u8, log, header) orelse
        errExit("sop's log has no stack after Gpu.deinit", .{});
    const stack = log[index + header.len ..];
    if (std.mem.indexOf(u8, stack, header) != null) errExit(
        "sop printed its stack more than once",
        .{},
    );
    if (!hasReturnAddressInSop(stack)) errExit(
        "sop's scan of its stack found no return address in its code",
        .{},
    );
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
    if (!showsSopCalling(stack[0..sources_start], function, inlined_caller)) errExit(
        "sop's unwound stack doesn't show sop calling {s}",
        .{function},
    );
    if (!showsSopCalling(stack[sources_start..], function, inlined_caller)) errExit(
        "the source of the words in sop's code doesn't show sop calling {s}",
        .{function},
    );
}

/// Whether trace, as std.debug prints a stack trace, has a frame in sop's code
/// that calls function: sop.zig's, or the Vulkan bindings' that sop calls
/// through.
fn showsSopCalling(trace: []const u8, function: []const u8, inlined_caller: ?[]const u8) bool {
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "/sop/sop.zig:") == null and
            std.mem.indexOf(u8, line, "/vk.zig:") == null) continue;
        // path:line:column: address in name (file)
        var fields = std.mem.splitScalar(u8, line, ':');
        const path = fields.next().?;
        const number = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (sourceCalls(path, number, function)) return true;
        if (inlined_caller) |caller| if (sourceCalls(path, number, caller)) return true;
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

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &printLogs);
}

/// sop's log, then vow's.
fn printLogs() void {
    sop_log.print();
    std.debug.print("{s}", .{vow_log.text()});
    sop_log.printLayerExits();
}

const std = @import("std");
const test_validation = @import("validation");
const deadline = @import("deadline");
const linux = @import("linux");
const sop_log = @import("sop_log");
const proto = @import("proto");
const layer_control = @import("layer_control");
const options = @import("options");
const variant = @import("variant");
const vow_log = @import("vow_log");
const devices = @import("devices").Devices(vow, &printLogs);
