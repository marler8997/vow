//! Creates the device and destroys it, over and over, and in each device
//! attaches a window, draws into it, resizes it and detaches it, over and
//! over, checking sop's fds and memory stay flat across both. Under the
//! validation layer, which the test enables, each destroyed device reports
//! any Vulkan object it leaves. On X11 another client destroys the window at
//! the end of each window cycle, each Destroy in turn, and it's created again.
//!
//! Its first argument is the test layer's directory, test/layer, which tells
//! it when sop frees a detached window's renderer. Its second is the display
//! server it starts for itself, a test_server.Kind, which decides how windows
//! present. A server that takes dma-bufs, given a render node, is followed
//! by dmabufs, or by shm where it has none. Or the second is inherit, for
//! the display server in its environment, and the third how windows present
//! there, a vow.Presenting. With the argument dri3-1.0 last, it tells sop the
//! X server has no DRI3 1.2, so windows get linear dma-bufs, as from an X
//! server with DRI3 1.0.
//!
//! On X11 it first checks createDevice's step linear_exports, which only an X
//! server without DRI3 1.2 takes: with the test layer hanging the step's
//! driver call, Gpu.deinit has to log the step, and sop the stack it's held
//! on.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { main },
    .ModuleId = enum { app },
}, .{
    .application_name = "cycle",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 1 } },
    .window_buffering = .double_buffered,
    .modules = .{ .app = .{ .pipelines = &.{.{
        .name = "triangle",
        .Push = Push,
        .vertex_spirv = @embedFile("cycle.vert.spv"),
        .fragment_spirv = @embedFile("cycle.frag.spv"),
    }} } },
});

const Push = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

pub const std_options: std.Options = .{ .logFn = vow_log.logFn };

const device_cycles = 30;
/// Device cycles before the first measurement. lavapipe's memory grows less
/// with each device it creates, and levels off after about 20.
const device_warmup_cycles = 20;
/// Window cycles in each device cycle.
const window_cycles = 8;
/// Window cycles in each device cycle before the first measurement: past
/// each Destroy's first use, whose first allocations count toward the
/// baseline. .attached_again's attach comes after its cycle's measurement, so
/// its memory shows in the next one.
const window_warmup_cycles = std.enums.values(Destroy).len + 1;
/// Frames drawn in each window cycle, resizing halfway.
const window_frames = 6;

/// vkCreateInstance can wait on NVIDIA's kernel driver tearing down a sop
/// another test killed, past vow's default: a cycle sop waited over 5 s with
/// an Xid 32 in another sop (12-10).
const load_timeout_ms = 60_000;
/// How much sop's memory may grow after the warmup. A leak grows it each
/// cycle, so only growth past half of this in both halves of the cycles
/// after the warmup fails: lavapipe's allocations can grow it over 1 MB in
/// a single cycle and then level off (CI, 12-15).
const rss_growth_limit_kb = 2048;

const background = [4]f32{ 0.2, 0.2, 0.2, 1 };
const triangle = [3][2]f32{ .{ -0.5, 0.5 }, .{ 0.5, 0.5 }, .{ 0, -0.5 } };
const colors = [3][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } };

const Options = struct {
    /// Tell sop the X server has no DRI3 1.2, even if it does.
    dri3_without_modifiers: bool = false,
    /// sop's stderr, instead of sop_log's memfd.
    sop_log: ?std.os.linux.fd_t = null,
};

pub fn main(init: std.process.Init.Minimal) !void {
    // vow's log, kept only around the call that checks it
    vow_log.capturing = false;
    vow_log.printing = true;
    var args = init.args.iterate();
    _ = args.next();
    const layer_dir = args.next() orelse errExit("missing the test layer's directory", .{});
    const server_name = args.next() orelse errExit("missing the display server", .{});
    const server_kind: ?test_server.Kind = if (std.mem.eql(u8, server_name, "inherit"))
        null
    else
        std.meta.stringToEnum(test_server.Kind, server_name) orelse
            errExit("invalid display server '{s}'", .{server_name});
    const inherit_presenting: ?vow.Presenting = if (server_kind == null) blk: {
        const name = args.next() orelse errExit("inherit needs the way windows present", .{});
        break :blk std.meta.stringToEnum(vow.Presenting, name) orelse
            errExit("invalid way to present '{s}'", .{name});
    } else null;
    // what a GPU server's windows must present through: sop takes shared
    // memory on its own when the server has no render node, and a regression
    // to it must fail
    const dmabufs = if (server_kind) |kind| switch (kind) {
        .gnome, .gnome_x11, .weston_gl, .sway_gles2, .xwayland => dmabufs: {
            const arg = args.next() orelse errExit("missing dmabufs or shm", .{});
            if (std.mem.eql(u8, arg, "dmabufs")) break :dmabufs true;
            if (std.mem.eql(u8, arg, "shm")) break :dmabufs false;
            errExit("'{s}' isn't dmabufs or shm", .{arg});
        },
        else => false,
    } else false;
    const options: Options = blk: {
        const arg = args.next() orelse break :blk .{};
        if (!std.mem.eql(u8, arg, "dri3-1.0")) errExit("invalid argument '{s}'", .{arg});
        if (server_kind != null and server_kind != .xwayland) errExit(
            "dri3-1.0 needs an X server with DRI3",
            .{},
        );
        if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
        break :blk .{ .dri3_without_modifiers = true };
    };
    server_presenting = if (server_kind) |kind| switch (kind) {
        .xvfb,
        .weston_pixman,
        .sway_pixman,
        .kwin_x11,
        .kwin_opengl,
        .kwin_qpainter,
        => .shm,
        .gnome, .gnome_x11, .weston_gl, .sway_gles2 => if (dmabufs) .dmabuf else .shm,
        .xwayland => if (!dmabufs)
            .shm
        else if (options.dri3_without_modifiers)
            .linear_dmabuf
        else
            .dmabuf,
    } else inherit_presenting.?;
    deadline.start(.{ .seconds = 300, .on_expire = cleanUp });
    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    if (server_kind) |kind| {
        server.start(kind, init.environ, .{});
        server_started = true;
    }
    defer if (server_started) {
        server_started = false;
        server.stop();
    };
    validation.start(init.environ);
    validation_started = true;
    control = .listen(&cleanUp);
    const environ = control.environ(validation.environ(init.environ), layer_dir);
    const display_env = if (server_started) server.environment(init.environ) else blk: {
        var err: display.EnvironError = undefined;
        break :blk display.initEnviron(&err, init.environ) catch errExit("{f}", .{err});
    };

    var threaded: std.Io.Threaded = .init(.failing, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var read_buffer: [display.read_buffer_size]u8 = undefined;
    var write_buffer: [display.write_buffer_size]u8 = undefined;
    var restarts: u8 = 0;
    while (true) : (restarts += 1) {
        var stream_reader = display.initReader(&read_buffer);
        var stream_writer = display.initWriter(&write_buffer);
        var display_storage: display.Storage(display_limits) = undefined;
        var connection = blk: {
            var err: display.ConnectError = undefined;
            break :blk display.connect(
                &err,
                &display_env,
                io,
                &stream_reader,
                &stream_writer,
                display_limits,
                &display_storage,
                .{},
            ) catch errExit("{f}", .{err});
        };
        defer connection.close();

        run(
            &connection,
            &display_env,
            io,
            environ,
            restarts,
            options,
        ) catch |err| switch (err) {
            error.RestartSop => continue,
            error.WriteFailed => if (connection.writeSawClose())
                errExit("the display server closed the connection", .{})
            else
                errExit("write to display socket failed with {t}", .{connection.writeError()}),
            error.ReadFailed => errExit(
                "read from display socket failed with {t}",
                .{connection.streamReader().err.?},
            ),
            error.EndOfStream => errExit("the display server closed the connection", .{}),
        };
        sop_log.print();
        validation.check(&failValidation);
        validation_started = false;
        validation.stop();
        return;
    }
}

/// NVIDIA 580.196.07 loses the device now and then in a process's first GPU
/// work, which can be its first frame. A new sop gets past it, but one that
/// keeps failing would restart forever.
const max_restarts = 3;

/// Starts the cycles over with a new sop, up to max_restarts in a row: the
/// recovery FrameError.device_lost gives as deinit and a new Gpu.
/// test/stall covers the other, in the same sop.
fn deviceLost(restarts: u8, comptime E: type, err: *const E) error{RestartSop} {
    if (restarts == max_restarts) errExit(
        "vow error: {f}, after restarting sop {d} times in a row",
        .{ err, max_restarts },
    );
    sop_log.print();
    std.log.err("vow error: {f}, starting the cycles over with a new sop", .{err});
    return error.RestartSop;
}

/// Where the current sop's log starts in sop_log's memfd.
var sop_log_start: u63 = 0;

/// NVIDIA 580.196.07 can also lose the device as it's made, in a process's
/// first GPU work. CreateDeviceError's device_lost says to create it again,
/// in the same sop.
const max_recreates = 3;

fn deviceLostOnCreate(recreates: u8, err: *const vow.CreateDeviceError) void {
    if (recreates == max_recreates) errExit(
        "vow error: {f}, after creating the device again {d} times",
        .{ err, max_recreates },
    );
    std.log.err("vow error: {f}, creating the device again", .{err});
}

const Stats = struct { fds: u32, rss_kb: u64 };

fn run(
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    environ: std.process.Environ,
    restarts: u8,
    options: Options,
) error{ WriteFailed, ReadFailed, EndOfStream, RestartSop }!void {
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu: ?vow.Gpu = null;
    defer if (gpu) |*started| started.deinit(.default);
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var dmabuf_modifiers: std.ArrayList(u64) = std.ArrayList(u64).initCapacity(arena, 32) catch
        errExit("out of memory", .{});
    var dmabuf_main_device: ?u64 = null;

    var window: ?vow.Window = null;
    var cycles: Cycles = .{ .io = io, .restarts = restarts };
    var frames: u32 = 0;
    var presenting = false;
    var destroy: ?Destroy = null;
    while (true) {
        while (true) {
            const event = blk: {
                var err: display.EventError = undefined;
                break :blk connection.handleBufferedEvents(&err) catch
                    errExit("display error: {f}", .{err});
            } orelse break;
            switch (event) {
                .dmabuf_modifier => |modifier| dmabuf_modifiers.append(arena, modifier) catch
                    errExit("out of memory", .{}),
                .dmabuf_main_device => |device| dmabuf_main_device = device,
                // its devices don't ask for it
                .explicit_sync => {},
                .ready => {
                    switch (connection.*) {
                        .x11 => checkLinearExportsHang(
                            connection,
                            display_env,
                            io,
                            environ,
                            &sop_read_buffer,
                            &sop_write_buffer,
                        ),
                        .wayland => {},
                    }
                    try connection.writeCreateWindow(.main, .{ .width = 640, .height = 480 });
                    try connection.writeShowWindow(.main);
                    sop_log_start = devices.sopLogSize();
                    gpu = startGpu(
                        connection,
                        dmabuf_main_device,
                        display_env,
                        io,
                        environ,
                        &sop_read_buffer,
                        &sop_write_buffer,
                        options,
                    );
                    try createDevice(&gpu.?, dmabuf_modifiers.items);
                },
                .created => |*created| {
                    window = .{
                        .width = created.size.width,
                        .height = created.size.height,
                        .handle = switch (created.handle) {
                            .x11 => |id| .{ .x11 = id },
                            .wayland => |surface| .{ .wayland = surface },
                        },
                    };
                    try attach(connection, &gpu.?, window.?, .{});
                    presenting = try drawFrame(connection, &gpu.?);
                },
                .close => errExit("the window closed before the cycles were done", .{}),
                // display's config doesn't ask for pointer events, and the test
                // sends no X11 requests or presents of its own
                .pointer, .x11_reply, .x11_pixmap_idle => unreachable,
                // destroyAsOtherClient's, attached again at .created
                .destroyed => {
                    switch (destroy.?) {
                        .detached => {},
                        .attached => {
                            try detach(connection, &gpu.?, .{ .destroyed = true });
                            presenting = false;
                            if (try cycles.endWindow(&gpu.?, dmabuf_modifiers.items)) return;
                        },
                        .attached_again => {
                            try detach(connection, &gpu.?, .{ .destroyed = true });
                            presenting = false;
                        },
                    }
                    destroy = null;
                    try connection.writeCreateWindow(.main, .{ .width = 640, .height = 480 });
                    try connection.writeShowWindow(.main);
                },
                .x11_error => |*e| errExit("X11 error: {f}", .{e}),
                // the cycles resize it themselves
                .resize => {},
                .shown => {
                    gpu.?.frameShown(.main);
                    // shown before destroyAsOtherClient's destroy, whose
                    // .destroyed comes next
                    if (destroy != null) continue;
                    frames += 1;
                    if (frames == 1 and cycles.device == 0 and cycles.window == 0) {
                        switch (window.?.handle) {
                            .x11 => |id| presentAsOtherClient(display_env, io, id),
                            .wayland => {},
                        }
                    }
                    if (frames == window_frames / 2) {
                        if (connection.* == .x11) sendMappingNotify(display_env, io);
                        {
                            var err: vow.ResizeWindowError = undefined;
                            gpu.?.resizeWindow(&err, .main, 800, 600, .{}, .default) catch
                                errExit("vow error: {f}", .{err});
                        }
                        try giveWindowImages(connection, &gpu.?);
                    }
                    if (frames == window_frames) {
                        frames = 0;
                        const x11_window = switch (window.?.handle) {
                            .x11 => |id| id,
                            .wayland => {
                                try detach(connection, &gpu.?, .{});
                                if (try cycles.endWindow(&gpu.?, dmabuf_modifiers.items)) return;
                                try attach(connection, &gpu.?, window.?, .{});
                                presenting = try drawFrame(connection, &gpu.?);
                                continue;
                            },
                        };
                        const destroys = std.enums.values(Destroy);
                        destroy = destroys[cycles.window % destroys.len];
                        switch (destroy.?) {
                            .detached => {
                                try detach(connection, &gpu.?, .{});
                                if (try cycles.endWindow(&gpu.?, dmabuf_modifiers.items)) return;
                                destroyAsOtherClient(display_env, io, x11_window);
                            },
                            .attached => {
                                presenting = try drawFrame(connection, &gpu.?);
                                destroyAsOtherClient(display_env, io, x11_window);
                            },
                            .attached_again => {
                                try detach(connection, &gpu.?, .{});
                                if (try cycles.endWindow(&gpu.?, dmabuf_modifiers.items)) return;
                                destroyAsOtherClient(display_env, io, x11_window);
                                try attach(connection, &gpu.?, window.?, .{ .destroyed = true });
                                presenting = try drawFrame(connection, &gpu.?);
                            },
                        }
                        continue;
                    }
                    presenting = try drawFrame(connection, &gpu.?);
                },
                .buffer_released => |*released| gpu.?.releaseWindowBuffer(.main, released.index),
                .window_buffers => |*new| {
                    var err: vow.SetWindowBuffersError = undefined;
                    gpu.?.setWindowBuffers(&err, .main, .{ .ids = new.buffers.ids, .explicit_sync = null }, .default) catch
                        errExit("vow error: {f}", .{err});
                    if (!presenting) presenting = try drawFrame(connection, &gpu.?);
                },
                .window_images_wanted => {
                    try giveWindowImages(connection, &gpu.?);
                    if (!presenting) presenting = try drawFrame(connection, &gpu.?);
                },
                .window_buffers_refused => errExit("the compositor refused the window's dma-bufs", .{}),
            }
        }

        deadline.waitFor("an event from the display server or sop");
        while (true) {
            if (gpu) |*started| if (started.frameFailure(.main)) |*failure| {
                if (failure.kind == .device_lost) {
                    return deviceLost(restarts, vow.FrameError, failure);
                }
                devices.knownDriverFault("a frame", &failure.message, sop_log_start);
                return error.RestartSop;
            };
            try connection.flush();
            var fds = [_]std.os.linux.pollfd{
                .{
                    .fd = connection.socket().handle,
                    .events = std.os.linux.POLL.IN,
                    .revents = 0,
                },
                .{
                    // poll skips a negative fd
                    .fd = if (gpu) |*started| started.fd() else -1,
                    .events = std.os.linux.POLL.IN,
                    .revents = 0,
                },
            };
            switch (linux.poll(&fds, -1)) {
                .ready => {},
                .errno => |e| errExit("poll failed, errno {d}", .{e}),
            }
            if (fds[1].revents != 0) {
                {
                    var err: vow.DispatchError = undefined;
                    gpu.?.dispatch(&err) catch {
                        devices.knownDriverFault("dispatch", &err.message, sop_log_start);
                        return error.RestartSop;
                    };
                }
                if (!presenting) presenting = try drawFrame(connection, &gpu.?);
            }
            if (fds[0].revents != 0) {
                try connection.fillMore();
                break;
            }
        }
    }
}

/// How another client destroys the window at the end of a window cycle on
/// X11.
const Destroy = enum {
    /// Once it's detached.
    detached,
    /// While it's attached, with a frame in flight, detached at .destroyed.
    attached,
    /// Once it's detached, then attached again, with a frame in flight,
    /// before the app takes its .destroyed: sop's requests naming it fail.
    attached_again,
};

const Cycles = struct {
    io: std.Io,
    restarts: u8,
    device: u32 = 0,
    /// In this device.
    window: u32 = 0,
    // the highest over each warmup: the driver's fd count moves within a
    // range, so a leak is a count above it
    baseline_window: Stats = undefined,
    baseline_device: Stats = undefined,
    /// Halfway through the cycles after each warmup.
    midpoint_window: Stats = undefined,
    midpoint_device: Stats = undefined,

    /// Measures sop after a window cycle's detach, and after the device's
    /// last, destroys the device and creates it again. Whether every cycle
    /// is done.
    fn endWindow(
        cycles: *Cycles,
        gpu: *vow.Gpu,
        dmabuf_modifiers: []const u64,
    ) error{RestartSop}!bool {
        cycles.window += 1;
        const window_stats = sopStats(gpu, cycles.io);
        warmUp(&cycles.baseline_window, window_warmup_cycles, cycles.window, window_stats);
        if (cycles.window == midpoint(window_warmup_cycles, window_cycles)) {
            cycles.midpoint_window = window_stats;
        }
        if (cycles.window < window_cycles) return false;
        checkFlat("window cycles", cycles.baseline_window, cycles.midpoint_window, window_stats);
        cycles.window = 0;
        {
            var destroy_err: vow.DestroyDeviceError = undefined;
            gpu.destroyDevice(&destroy_err, .default) catch {
                if (destroy_err.kind != .timed_out) errExit("vow error: {f}", .{destroy_err});
                return deviceLost(cycles.restarts, vow.DestroyDeviceError, &destroy_err);
            };
        }
        cycles.device += 1;
        const device_stats = sopStats(gpu, cycles.io);
        std.log.info(
            "device cycle {d}: sop has {d} fds and {d} kB resident",
            .{ cycles.device, device_stats.fds, device_stats.rss_kb },
        );
        warmUp(&cycles.baseline_device, device_warmup_cycles, cycles.device, device_stats);
        if (cycles.device == midpoint(device_warmup_cycles, device_cycles)) {
            cycles.midpoint_device = device_stats;
        }
        if (cycles.device == device_cycles) {
            checkFlat("device cycles", cycles.baseline_device, cycles.midpoint_device, device_stats);
            std.log.info(
                "{d} device cycles of {d} window cycles without a leak",
                .{ device_cycles, window_cycles },
            );
            return true;
        }
        try createDevice(gpu, dmabuf_modifiers);
        return false;
    }
};

fn detach(
    connection: *display.Connection,
    gpu: *vow.Gpu,
    options: vow.Gpu.DetachOptions,
) error{WriteFailed}!void {
    // the window's renderer, freed now or once the GPU is done with it
    control.reportNext("vkDestroyCommandPool");
    {
        var err: vow.DetachWindowError = undefined;
        gpu.detachWindow(&err, .main, options, .default) catch errExit("vow error: {f}", .{err});
    }
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = control.layer.?, .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    const limit_ms = 10_000;
    switch (linux.poll(&fds, limit_ms)) {
        .ready => |ready| if (ready == 0) errExit(
            "sop didn't free the detached window's renderer in {d} ms",
            .{limit_ms},
        ),
        .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
    }
    control.awaitAnswer(.called, "vkDestroyCommandPool");
    // sop takes its next request once the free is done
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .default) catch errExit("vow error: {f}", .{&err});
    };
    for (0..device_count) |_| {
        var err: vow.ReadDeviceError = undefined;
        _ = gpu.readDevice(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    connection.forgetRenderer(.main) catch |e| switch (e) {
        error.ForgottenFeedbacksFull => errExit(
            "the compositor didn't answer the window's last {d} feedbacks",
            .{display_limits.max_forgotten_feedbacks},
        ),
    };
}

/// destroyed: another client destroyed the window already, so sop picks a way
/// to present without asking the X server.
fn attach(
    connection: *display.Connection,
    gpu: *vow.Gpu,
    window: vow.Window,
    opt: struct { destroyed: bool = false },
) error{WriteFailed}!void {
    {
        var err: vow.AttachWindowError = undefined;
        gpu.attachWindow(&err, .main, window, .default) catch errExit("vow error: {f}", .{err});
    }
    if (!opt.destroyed and gpu.presenting(.main) != server_presenting) errExit(
        "the window presents through {t}, not {t}",
        .{ gpu.presenting(.main), server_presenting },
    );
    try giveWindowImages(connection, gpu);
}

fn checkFlat(cycles: []const u8, baseline: Stats, middle: Stats, last: Stats) void {
    if (last.fds > baseline.fds) errExit(
        "sop leaked fds over {s}: at most {d} warming up, {d} at the end",
        .{ cycles, baseline.fds, last.fds },
    );
    const half_limit_kb = rss_growth_limit_kb / 2;
    if (middle.rss_kb > baseline.rss_kb + half_limit_kb and
        last.rss_kb > middle.rss_kb + half_limit_kb) errExit(
        "sop's memory grew over {s} from {d} kB to {d} kB halfway and {d} kB at the end, " ++
            "over {d} kB in each half",
        .{ cycles, baseline.rss_kb, middle.rss_kb, last.rss_kb, half_limit_kb },
    );
}

/// The cycle halfway through those after the warmup.
fn midpoint(warmup_cycles: u32, cycles: u32) u32 {
    return warmup_cycles + (cycles - warmup_cycles) / 2;
}

/// Takes the highest stats over the warmup cycles into baseline.
fn warmUp(baseline: *Stats, warmup_cycles: u32, cycle: u32, stats: Stats) void {
    if (cycle == 1) {
        baseline.* = stats;
    } else if (cycle <= warmup_cycles) {
        baseline.* = .{
            .fds = @max(baseline.fds, stats.fds),
            .rss_kb = @max(baseline.rss_kb, stats.rss_kb),
        };
    }
}

/// From /proc: how many fds sop has open, and its resident memory.
/// After detach, or destroyDevice, has everything they free freed.
fn sopStats(gpu: *const vow.Gpu, io: std.Io) Stats {
    var path_buffer: [64]u8 = undefined;
    var file_buffer: [4096]u8 = undefined;
    const pid: u64 = @intCast(gpu.impl.sop_pid);

    const fd_path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/fd", .{pid}) catch unreachable;
    var fd_dir = std.Io.Dir.cwd().openDir(io, fd_path, .{ .iterate = true }) catch |e|
        errExit("opening {s} failed with {t}", .{ fd_path, e });
    defer fd_dir.close(io);
    var fds: u32 = 0;
    var entries = fd_dir.iterate();
    while (entries.next(io) catch |e| errExit("reading {s} failed with {t}", .{ fd_path, e })) |_| {
        fds += 1;
    }

    const status_path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/status", .{pid}) catch
        unreachable;
    const status = std.Io.Dir.cwd().readFile(io, status_path, &file_buffer) catch |e|
        errExit("reading {s} failed with {t}", .{ status_path, e });
    return .{ .fds = fds, .rss_kb = procField(status, "VmRSS:", status_path, 10) };
}

/// The number in base after name at the start of one of text's lines.
fn procField(text: []const u8, comptime name: []const u8, path: []const u8, base: u8) u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, name)) continue;
        var words = std.mem.tokenizeAny(u8, line[name.len..], " \t");
        const number = words.next() orelse errExit("{s} has no number after {s}", .{ path, name });
        return std.fmt.parseInt(u64, number, base) catch
            errExit("{s} has '{s}' after {s}", .{ path, number, name });
    }
    errExit("{s} has no {s}", .{ path, name });
}

/// Destroys the window from a connection of its own, as another client can.
fn destroyAsOtherClient(display_env: *const display.Environment, io: std.Io, window: u32) void {
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [1024]u8 = undefined;
    var stream_reader: std.Io.net.Stream.Reader, _ = x11.draft.connect(
        io,
        display_env.x11.display,
        display_env.x11.auth,
        &read_buffer,
    ) catch |e| errExit("connect to the X server failed with {t}", .{e});
    defer x11.disconnect(io, stream_reader.stream);
    const reader = &stream_reader.interface;
    {
        const setup = x11.readSetupSuccess(reader) catch |e|
            errExit("reading the X server's setup failed with {t}", .{e});
        var setup_source: x11.Source = .initFinishSetup(reader, &setup);
        setup_source.discardRemaining() catch |e|
            errExit("reading the X server's setup failed with {t}", .{e});
    }
    var stream_writer = stream_reader.stream.writer(io, &write_buffer);
    var sink: x11.RequestSink = .{ .writer = &stream_writer.interface };
    var source: x11.Source = .initAfterSetup(reader);
    sink.DestroyWindow(@fromBackingInt(window)) catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    // its reply comes once the window is destroyed
    sink.GetInputFocus() catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    stream_writer.interface.flush() catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    const kind = source.readKind() catch |e|
        errExit("reading from the X server failed with {t}", .{e});
    switch (kind) {
        .Reply => {
            _ = source.read2(.Reply) catch |e|
                errExit("reading from the X server failed with {t}", .{e});
            source.discardRemaining() catch |e|
                errExit("reading from the X server failed with {t}", .{e});
        },
        else => errExit("the X server answered DestroyWindow with {}", .{kind}),
    }
}

/// Presents into the window from a connection of its own, while sop presents
/// into it too. The X server sends the IdleNotify of every present into the
/// window to sop, this one's included, which sop has to ignore. It returns at
/// its own IdleNotify, which the server sends at the same time.
fn presentAsOtherClient(display_env: *const display.Environment, io: std.Io, window: u32) void {
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [1024]u8 = undefined;
    var stream_reader: std.Io.net.Stream.Reader, _ = x11.draft.connect(
        io,
        display_env.x11.display,
        display_env.x11.auth,
        &read_buffer,
    ) catch |e| errExit("connect to the X server failed with {t}", .{e});
    defer x11.disconnect(io, stream_reader.stream);
    const reader = &stream_reader.interface;
    const setup = x11.readSetupSuccess(reader) catch |e|
        errExit("reading the X server's setup failed with {t}", .{e});
    {
        var setup_source: x11.Source = .initFinishSetup(reader, &setup);
        setup_source.discardRemaining() catch |e|
            errExit("reading the X server's setup failed with {t}", .{e});
    }
    var stream_writer = stream_reader.stream.writer(io, &write_buffer);
    var sink: x11.RequestSink = .{ .writer = &stream_writer.interface };
    var source: x11.Source = .initAfterSetup(reader);
    const x11_window: x11.Window = @fromBackingInt(window);
    sink.QueryExtension(x11.present.name) catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    const present = blk: {
        const reply = awaitReply(&stream_writer, &source, "QueryExtension");
        const extension, _ = source.readReplyFull(reply, .QueryExtension) catch |e|
            errExit("reading QueryExtension's reply failed with {t}", .{e});
        break :blk (x11.Extension.init(extension) catch
            errExit("the X server's Present extension has no opcode", .{})) orelse
            errExit("the X server has no Present extension", .{});
    };
    x11.present.queryVersion(&sink, present.opcode_base, 1, 2) catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    {
        const reply = awaitReply(&stream_writer, &source, "Present QueryVersion");
        _ = source.readReplyFull(reply, .present_QueryVersion) catch |e|
            errExit("reading Present QueryVersion's reply failed with {t}", .{e});
    }
    sink.GetGeometry(x11_window.drawable()) catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    const depth = blk: {
        const reply = awaitReply(&stream_writer, &source, "GetGeometry");
        _, const depth = source.readReplyFull(reply, .GetGeometry) catch |e|
            errExit("reading GetGeometry's reply failed with {t}", .{e});
        break :blk x11.Depth.init(depth) orelse errExit("the window's depth is {d}", .{depth});
    };
    const pixmap = setup.resource_id_base.add(0).pixmap();
    sink.CreatePixmap(pixmap, x11_window.drawable(), .{ .depth = depth, .width = 1, .height = 1 }) catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    x11.present.selectInput(
        &sink,
        present.opcode_base,
        @backingInt(setup.resource_id_base.add(1)),
        x11_window,
        .{ .idle_notify = true },
    ) catch errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    // a generation no renderer of the test's reaches
    const serial: u32 = 0x80 << 24 | 1;
    x11.present.presentPixmap(&sink, present.opcode_base, x11_window, pixmap, serial, .{}, 0, 0, 0) catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    stream_writer.interface.flush() catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    deadline.waitFor("the IdleNotify of another client's present");
    while (true) {
        const kind = source.readKind() catch |e|
            errExit("reading from the X server failed with {t}", .{e});
        switch (kind) {
            .GenericEvent => {
                const event = source.read2(.GenericEvent) catch |e|
                    errExit("reading from the X server failed with {t}", .{e});
                if (!event.isPresentIdleNotify(present.opcode_base)) errExit(
                    "the X server sent generic event {}",
                    .{event},
                );
                const idle = source.read3Full(.present_IdleNotify) catch |e|
                    errExit("reading from the X server failed with {t}", .{e});
                if (idle.pixmap == pixmap and idle.serial == serial) return;
                errExit("IdleNotify for pixmap {d}, serial {d}", .{
                    @backingInt(idle.pixmap),
                    idle.serial,
                });
            },
            .Error => {
                const err = source.read2(.Error) catch |e|
                    errExit("reading from the X server failed with {t}", .{e});
                errExit("the X server sent error {f}", .{err});
            },
            // sent to every client
            .MappingNotify => source.discardRemaining() catch |e|
                errExit("reading from the X server failed with {t}", .{e}),
            else => errExit("the X server sent {}", .{kind}),
        }
    }
}

fn awaitReply(
    stream_writer: *std.Io.net.Stream.Writer,
    source: *x11.Source,
    request: []const u8,
) x11.servermsg.Reply {
    stream_writer.interface.flush() catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    const kind = source.readKind() catch |e|
        errExit("reading from the X server failed with {t}", .{e});
    switch (kind) {
        .Reply => return source.read2(.Reply) catch |e|
            errExit("reading {s}'s reply failed with {t}", .{ request, e }),
        .Error => {
            const err = source.read2(.Error) catch |e|
                errExit("reading from the X server failed with {t}", .{e});
            errExit("the X server answered {s} with error {f}", .{ request, err });
        },
        else => errExit("the X server answered {s} with {}", .{ request, kind }),
    }
}

/// Has the X server send MappingNotify to every client, sop and the app
/// included, which every client has to take whatever it waits for. It sets a
/// keycode to the keysyms it has, so the keyboard stays the same, on a
/// connection of its own, whose next reply comes once the server sent them.
fn sendMappingNotify(display_env: *const display.Environment, io: std.Io) void {
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [1024]u8 = undefined;
    // not connectRenderer's, which would make it the windows' renderer
    var stream_reader: std.Io.net.Stream.Reader, _ = x11.draft.connect(
        io,
        display_env.x11.display,
        display_env.x11.auth,
        &read_buffer,
    ) catch |e| errExit("connect to the X server failed with {t}", .{e});
    defer x11.disconnect(io, stream_reader.stream);
    const reader = &stream_reader.interface;
    {
        const setup = x11.readSetupSuccess(reader) catch |e|
            errExit("reading the X server's setup failed with {t}", .{e});
        var setup_source: x11.Source = .initFinishSetup(reader, &setup);
        setup_source.discardRemaining() catch |e|
            errExit("reading the X server's setup failed with {t}", .{e});
    }
    var stream_writer = stream_reader.stream.writer(io, &write_buffer);
    var sink: x11.RequestSink = .{ .writer = &stream_writer.interface };
    var source: x11.Source = .initAfterSetup(reader);
    // every server's lowest
    const keycodes: x11.KeycodeRange = .{ .min = 8, .max = 8 };
    var mapping = x11.synchronousGetKeyboardMapping(&sink, &source, keycodes) catch |e|
        errExit("GetKeyboardMapping failed with {t}", .{e});
    if (mapping.syms_per_keycode == 0) errExit("keycode 8 has no keysyms", .{});
    const syms = mapping.readSyms(&source) catch |e|
        errExit("reading GetKeyboardMapping's reply failed with {t}", .{e});
    sink.ChangeKeyboardMapping(keycodes.min, mapping.syms_per_keycode, syms) catch
        errExit("send to the X server failed with {t}", .{stream_writer.err.?});
    var after = x11.synchronousGetKeyboardMapping(&sink, &source, keycodes) catch |e|
        errExit("GetKeyboardMapping failed with {t}", .{e});
    _ = after.readSyms(&source) catch |e|
        errExit("reading GetKeyboardMapping's reply failed with {t}", .{e});
}

fn startGpu(
    connection: *display.Connection,
    dmabuf_main_device: ?u64,
    display_env: *const display.Environment,
    io: std.Io,
    environ: std.process.Environ,
    sop_read_buffer: []u8,
    sop_write_buffer: []u8,
    options: Options,
) vow.Gpu {
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = environ,
            .display = switch (connection.*) {
                .x11 => |*app_x11| .{
                    .x11 = renderer: {
                        const shm = app_x11.shm orelse
                            errExit("the X server has no MIT-SHM 1.2", .{});
                        const present = app_x11.present orelse
                            errExit("the X server has no Present extension", .{});
                        const renderer = connected: {
                            var connect_err: display.ConnectError = undefined;
                            break :connected app_x11.connectRenderer(
                                &connect_err,
                                &display_env.x11,
                            ) catch errExit("display error: {f}", .{connect_err});
                        };
                        // before sop's first request, DRI3 Open, whose reply sop
                        // then reads after it
                        sendMappingNotify(display_env, io);
                        break :renderer .{
                            .socket = renderer.socket,
                            .resource_id_base = renderer.resource_id_base,
                            .resource_id_mask = renderer.resource_id_mask,
                            .depth = app_x11.depth,
                            .shm_opcode = shm.opcode_base,
                            .present_opcode = present.opcode_base,
                            .dri3 = if (app_x11.dri3) |dri3| .{
                                .opcode = dri3.extension.opcode_base,
                                .modifiers = dri3.modifiers and
                                    !options.dri3_without_modifiers,
                            } else null,
                            .root = @backingInt(app_x11.root),
                            .present_serial_base = renderer.present_serial_base,
                        };
                    },
                },
                .wayland => .{ .wayland = .{
                    .socket = connection.socket().handle,
                    .main_device = dmabuf_main_device,
                } },
            },
            .sop_stderr = .{ .fd = options.sop_log orelse sop_log.fd() },
            .sop_log_level = .info,
            .sop_read_buffer = sop_read_buffer,
            .sop_write_buffer = sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    expectSopFdsCloexec(&gpu, io);
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err, .{ .millis = load_timeout_ms }) catch
            errExit("vow error: {f}", .{err});
    }
    control.accept();
    return gpu;
}

/// The test layer in the current sop.
var control: layer_control.Control = undefined;

/// Each of sop's fds but stdin, stdout and stderr, once sop is started and
/// before it loads the driver, which opens its own, is close-on-exec, so a
/// process the driver starts doesn't get them.
fn expectSopFdsCloexec(gpu: *const vow.Gpu, io: std.Io) void {
    stopSopInPoll(gpu, io);
    defer continueSop(gpu);
    var path_buffer: [64]u8 = undefined;
    var file_buffer: [4096]u8 = undefined;
    const pid: u64 = @intCast(gpu.impl.sop_pid);
    const fdinfo_path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/fdinfo", .{pid}) catch
        unreachable;
    var fdinfo_dir = std.Io.Dir.cwd().openDir(io, fdinfo_path, .{ .iterate = true }) catch |e|
        errExit("opening {s} failed with {t}", .{ fdinfo_path, e });
    defer fdinfo_dir.close(io);
    const cloexec: u32 = @bitCast(std.os.linux.O{ .CLOEXEC = true });
    var entries = fdinfo_dir.iterate();
    while (true) {
        const entry = entries.next(io) catch |e|
            errExit("reading {s} failed with {t}", .{ fdinfo_path, e }) orelse break;
        const fd = std.fmt.parseInt(u32, entry.name, 10) catch
            errExit("{s} has entry '{s}'", .{ fdinfo_path, entry.name });
        if (fd <= 2) continue;
        const fdinfo = fdinfo_dir.readFile(io, entry.name, &file_buffer) catch |e|
            errExit("reading {s}/{s} failed with {t}", .{ fdinfo_path, entry.name, e });
        const flags = procField(fdinfo, "flags:", fdinfo_path, 8);
        if (flags & cloexec == 0) errExit("sop's fd {d} isn't close-on-exec", .{fd});
    }
}

/// sop waits in std.os.linux.poll, which makes ppoll on aarch64, since it has
/// no poll syscall.
const poll_syscall: std.os.linux.SYS = if (@hasField(std.os.linux.SYS, "poll")) .poll else .ppoll;

/// Returns once sop's main thread is stopped, after it got to its main loop's
/// poll, the only one before it loads Vulkan, so it's started and its fds
/// stay as they are.
fn stopSopInPoll(gpu: *const vow.Gpu, io: std.Io) void {
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/syscall", .{gpu.impl.sop_pid}) catch
        unreachable;
    const limit_ms = 10_000;
    var waited_ms: u32 = 0;
    while (true) : (waited_ms += 1) {
        if (waited_ms == limit_ms) errExit("sop didn't get to its poll in {d} ms", .{limit_ms});
        var file_buffer: [256]u8 = undefined;
        const syscall = std.Io.Dir.cwd().readFile(io, path, &file_buffer) catch |e|
            errExit("reading {s} failed with {t}", .{ path, e });
        const number = syscall[0 .. std.mem.indexOfAny(u8, syscall, " \n") orelse syscall.len];
        if (std.mem.eql(u8, number, std.fmt.comptimePrint("{d}", .{
            @backingInt(poll_syscall),
        }))) break;
        const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
            .SUCCESS, .INTR => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
    switch (linux.kill(gpu.impl.sop_pid, .STOP)) {
        .SUCCESS => {},
        else => |e| errExit("kill failed, errno {d}", .{@backingInt(e)}),
    }
    var info: std.os.linux.siginfo_t = undefined;
    const flags = std.os.linux.W.STOPPED | std.os.linux.W.NOWAIT;
    switch (std.os.linux.errno(std.os.linux.waitid(.PID, gpu.impl.sop_pid, &info, flags, null))) {
        .SUCCESS => {},
        else => |e| errExit("waitid failed, errno {d}", .{@backingInt(e)}),
    }
}

fn continueSop(gpu: *const vow.Gpu) void {
    switch (linux.kill(gpu.impl.sop_pid, .CONT)) {
        .SUCCESS => {},
        else => |e| errExit("kill failed, errno {d}", .{@backingInt(e)}),
    }
}

/// Creates the device on the best GPU sop lists.
fn createDevice(gpu: *vow.Gpu, dmabuf_modifiers: []const u64) error{RestartSop}!void {
    const index = devices.pickAny(gpu).index;
    var recreates: u8 = 0;
    while (true) : (recreates += 1) {
        {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(&err, index, dmabuf_modifiers, .{}, .default) catch switch (err.kind) {
                .device_lost => {
                    deviceLostOnCreate(recreates, &err);
                    continue;
                },
                .timed_out, .sop_exited => {
                    devices.knownDriverFault("createDevice", &err.message, sop_log_start);
                    return error.RestartSop;
                },
                else => errExit("vow error: {f}", .{&err}),
            };
        }
        break;
    }
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
}

/// X11: with the test layer hanging the driver call that starts
/// createDevice's step linear_exports, Gpu.deinit has to log the step, and
/// sop's log has to have the stack it's held on, unwound to the step's
/// function unless sop is stripped. A device or X server that doesn't take
/// the step creates the device, and the test says so.
fn checkLinearExportsHang(
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    environ: std.process.Environ,
    sop_read_buffer: []u8,
    sop_write_buffer: []u8,
) void {
    const function = "vkGetPhysicalDeviceImageFormatProperties2";
    const linear_exports_log = switch (linux.memfdCreate("sop log", .{})) {
        .fd => |memfd| memfd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.memfd, linear_exports_log);
    var gpu = startGpu(
        connection,
        null,
        display_env,
        io,
        environ,
        sop_read_buffer,
        sop_write_buffer,
        .{ .dri3_without_modifiers = true, .sop_log = linear_exports_log },
    );
    const index = devices.pickAny(&gpu).index;
    // a device lost before the step leaves the hang for the next attempt
    control.hangNext(function, .{});
    // createDevice returns at once, and createDeviceResume is called each time
    // sop sends something, until the layer says it holds sop
    var recreates: u8 = 0;
    var resume_create = false;
    while (true) {
        {
            var err: vow.CreateDeviceError = undefined;
            const timeout: vow.Timeout = .{ .millis = 0 };
            const created = if (resume_create)
                gpu.createDeviceResume(&err, timeout)
            else
                gpu.createDevice(&err, index, &.{}, .{}, timeout);
            if (created) {
                std.log.info("this device or X server doesn't take createDevice's step " ++
                    "linear_exports", .{});
                gpu.deinit(.default);
                return;
            } else |_| switch (err.kind) {
                .timed_out => resume_create = true,
                .device_lost => {
                    deviceLostOnCreate(recreates, &err);
                    recreates += 1;
                    resume_create = false;
                    continue;
                },
                else => errExit("vow error: {f}", .{&err}),
            }
        }
        deadline.waitFor("the test layer to hold sop at linear_exports, or sop's reply");
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = control.layer.?, .events = std.os.linux.POLL.IN, .revents = 0 },
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        if (fds[0].revents != 0) break;
    }
    control.awaitAnswer(.hung, function);
    vow_log.clear();
    vow_log.capturing = true;
    // createDevice timed out, which deinit takes as sop stuck
    gpu.deinit(.default);
    vow_log.capturing = false;
    var buffer: [64 * 1024]u8 = undefined;
    const log = switch (linux.preadAll(linear_exports_log, &buffer, 0)) {
        .full => errExit("sop's log is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
    const expected = "killing sop, stuck in createDevice at the driver step linear_exports\n";
    if (std.mem.indexOf(u8, vow_log.text(), expected) == null) {
        std.debug.print("sop's log:\n{s}", .{log});
        errExit("vow didn't log sop stuck in linear_exports", .{});
    }
    const header = "exiting, since vow is killing sop stuck here:\n";
    const stack_start = std.mem.indexOf(u8, log, header) orelse {
        std.debug.print("sop's log:\n{s}", .{log});
        errExit("sop's log has no stack after Gpu.deinit", .{});
    };
    if (!variant.strip_sop and std.mem.indexOf(u8, log[stack_start..], "linearExports") == null) {
        std.debug.print("sop's log:\n{s}", .{log});
        errExit("sop's stack doesn't show linearExports, where the test layer holds it", .{});
    }
}

/// Wayland: gives the window the images vow made for it at its attach or
/// resize, as new buffers, right after it: sop draws a frame left pending
/// into them.
fn giveWindowImages(connection: *display.Connection, gpu: *vow.Gpu) error{WriteFailed}!void {
    const new_images = blk: {
        var err: vow.NewWindowImagesError = undefined;
        break :blk gpu.newWindowImages(&err, .main, .default) catch errExit("vow error: {f}", .{err});
    };
    if (new_images) |*images| {
        const buffers = try connection.writeWindowBuffers(.main, .{
            .width = images.width,
            .height = images.height,
            .memory = switch (images.memory) {
                .shm => |shm| .{ .shm = .{
                    .memfd = shm.memfd,
                    .size = shm.size,
                    .stride = shm.stride,
                    .offsets = shm.offsets,
                } },
                .dmabuf => |dmabuf| .{ .dmabuf = .{
                    .fds = dmabuf.fds,
                    .modifiers = dmabuf.modifiers,
                    .offsets = dmabuf.offsets,
                    .strides = dmabuf.strides,
                    .timelines = dmabuf.timelines,
                } },
            },
        }) orelse return;
        {
            var err: vow.SetWindowBuffersError = undefined;
            gpu.setWindowBuffers(&err, .main, .{ .ids = buffers.ids, .explicit_sync = null }, .default) catch
                errExit("vow error: {f}", .{err});
        }
    }
}

/// Submits a frame if vow can present into the window.
fn drawFrame(connection: *display.Connection, gpu: *vow.Gpu) error{WriteFailed}!bool {
    if (!gpu.windowReady(.main)) return false;
    const frame = gpu.beginFrame(.main);
    frame.pass(.{ .clear = background });
    frame.draw(.{ .app = .triangle }, .{
        .push = .{ .colors = colors, .positions = triangle },
        .vertex_count = 3,
    });
    // Wayland: the presentation feedback request has to reach the compositor
    // before sop's commit, so it's written and flushed first
    try connection.writePresentationFeedback(.main);
    try connection.flush();
    gpu.submit(.main, .{});
    return true;
}

/// The display server the test started, which it stops on any exit, so its
/// runtime directory goes too.
var server: test_server.Server = undefined;
var server_started = false;
/// How windows must present.
var server_presenting: vow.Presenting = undefined;
var validation: test_validation.Validation = undefined;
var validation_started = false;

fn failValidation() noreturn {
    errExit("sop broke Vulkan's rules", .{});
}

/// On a failure: prints sop's and the server's logs, and removes what the test
/// made.
fn cleanUp() void {
    sop_log.print();
    if (server_started) {
        server_started = false;
        server.printLog();
        server.stop();
    }
    if (validation_started) {
        validation_started = false;
        validation.stop();
    }
    sop_log.printLayerExits();
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &cleanUp);
}

const std = @import("std");
const linux = @import("linux");
const sop_log = @import("sop_log");
const x11 = @import("x11");
const display = @import("display").configure(.{ .WindowId = vow.WindowId });
/// Each cycle forgets the frame's feedback, which the compositor answers
/// while the next ones run.
const display_limits: @import("display").Limits = .{
    .max_window_images = vow.window_image_count,
    .max_forgotten_feedbacks = 4,
};
const layer_control = @import("layer_control");
const test_server = @import("server");
const test_validation = @import("validation");
const deadline = @import("deadline");
const variant = @import("variant");
const devices = @import("devices").Devices(vow, &cleanUp);
const vow_log = @import("vow_log");
