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
//! present on a device that exports dma-bufs. Or the second is inherit, for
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

pub const std_options: std.Options = .{ .logFn = logFn };

const device_cycles = 30;
/// Device cycles before the first measurement. lavapipe's memory grows less
/// with each device it creates, and levels off after about 20.
const device_warmup_cycles = 20;
/// Window cycles in each device cycle.
const window_cycles = 8;
/// Window cycles in each device cycle before the first measurement.
const window_warmup_cycles = 2;
/// Frames drawn in each window cycle, resizing halfway.
const window_frames = 6;

/// vkCreateInstance can wait on NVIDIA's kernel driver tearing down a sop
/// another test killed, past vow's default: a cycle sop waited over 5 s with
/// an Xid 32 in another sop (12-10).
const load_timeout_ms = 60_000;
/// How much sop's memory may grow after the warmup.
const rss_growth_limit_kb = 2048;

const background = [4]f32{ 0.2, 0.2, 0.2, 1 };
const triangle = [3][2]f32{ .{ -0.5, 0.5 }, .{ 0.5, 0.5 }, .{ 0, -0.5 } };
const colors = [3][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } };

const Options = struct {
    /// Tell sop the X server has no DRI3 1.2, even if it does.
    dri3_without_modifiers: bool = false,
    /// sop's stderr, instead of the test's.
    sop_log: ?std.os.linux.fd_t = null,
};

pub fn main(init: std.process.Init.Minimal) !void {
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
    const options: Options = blk: {
        const arg = args.next() orelse break :blk .{};
        if (!std.mem.eql(u8, arg, "dri3-1.0")) errExit("invalid argument '{s}'", .{arg});
        if (server_kind != null and server_kind != .xwayland) {
            errExit("dri3-1.0 needs an X server with DRI3", .{});
        }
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
        .gnome, .gnome_x11 => .dmabuf,
        .weston_gl, .sway_gles2 => .dmabuf,
        .xwayland => if (options.dri3_without_modifiers) .linear_dmabuf else .dmabuf,
    } else inherit_presenting.?;
    deadline.start(.{ .seconds = 300, .on_expire = cleanUp });
    if (server_kind) |kind| {
        server.start(kind, init.environ);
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
        var display_storage: display.Storage = undefined;
        var connection = blk: {
            var err: display.ConnectError = undefined;
            break :blk display.connect(
                &err,
                &display_env,
                io,
                &stream_reader,
                &stream_writer,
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
            error.DeviceLost => continue,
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
        validation.check(&failValidation);
        validation_started = false;
        validation.stop();
        return;
    }
}

/// The NVIDIA fault in TODO's first entry can also lose the device at its
/// first frame, which a new sop gets past, but one that keeps failing would
/// restart forever.
const max_restarts = 3;

/// Starts the cycles over with a new sop, up to max_restarts in a row: the
/// recovery FrameError.device_lost gives as deinit and a new Gpu.
/// test/stall covers the other, in the same sop.
fn deviceLost(restarts: u8, comptime E: type, err: *const E) error{DeviceLost} {
    if (restarts == max_restarts) errExit(
        "vow error: {f}, after restarting sop {d} times in a row",
        .{ err, max_restarts },
    );
    std.log.warn("vow error: {f}, starting the cycles over with a new sop", .{err});
    return error.DeviceLost;
}

/// The NVIDIA fault in TODO's first entry loses the device as it's made, in a
/// process's first GPU work. CreateDeviceError's device_lost says to create
/// it again, in the same sop.
const max_recreates = 3;

fn deviceLostOnCreate(recreates: u8, err: *const vow.CreateDeviceError) void {
    if (recreates == max_recreates) errExit(
        "vow error: {f}, after creating the device again {d} times",
        .{ err, max_recreates },
    );
    std.log.warn("vow error: {f}, creating the device again", .{err});
}

const Stats = struct { fds: u32, rss_kb: u64 };

fn run(
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    environ: std.process.Environ,
    restarts: u8,
    options: Options,
) error{ WriteFailed, ReadFailed, EndOfStream, DeviceLost }!void {
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu: ?vow.Gpu = null;
    defer if (gpu) |*started| started.deinit(.{});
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
                    try createDevice(&gpu.?, dmabuf_modifiers.items, restarts);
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
                    if (frames == window_frames / 2) {
                        if (connection.* == .x11) sendMappingNotify(display_env, io);
                        {
                            var err: vow.ResizeWindowError = undefined;
                            gpu.?.resizeWindow(&err, .main, 800, 600, .{}) catch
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
                    gpu.?.setWindowBuffers(&err, .main, .{ .ids = new.buffers.ids, .explicit_sync = null }, .{}) catch
                        errExit("vow error: {f}", .{err});
                },
            }
        }

        while (true) {
            if (gpu) |*started| if (started.frameFailure(.main)) |failure| {
                if (failure.kind == .device_lost) {
                    return deviceLost(restarts, vow.FrameError, failure);
                }
                errExit("vow error: {f}", .{failure});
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
                    gpu.?.dispatch(&err, .{}) catch errExit("vow error: {f}", .{err});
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

    /// Measures sop after a window cycle's detach, and after the device's
    /// last, destroys the device and creates it again. Whether every cycle
    /// is done.
    fn endWindow(
        cycles: *Cycles,
        gpu: *vow.Gpu,
        dmabuf_modifiers: []const u64,
    ) error{DeviceLost}!bool {
        cycles.window += 1;
        const window_stats = sopStats(gpu, cycles.io);
        warmUp(&cycles.baseline_window, window_warmup_cycles, cycles.window, window_stats);
        if (cycles.window < window_cycles) return false;
        checkFlat("window cycles", cycles.baseline_window, window_stats);
        cycles.window = 0;
        {
            var destroy_err: vow.DestroyDeviceError = undefined;
            gpu.destroyDevice(&destroy_err, .{}) catch {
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
        if (cycles.device == device_cycles) {
            checkFlat("device cycles", cycles.baseline_device, device_stats);
            std.log.info(
                "{d} device cycles of {d} window cycles without a leak",
                .{ device_cycles, window_cycles },
            );
            return true;
        }
        try createDevice(gpu, dmabuf_modifiers, cycles.restarts);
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
        gpu.detachWindow(&err, .main, options) catch errExit("vow error: {f}", .{err});
    }
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = control.layer.?, .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    const limit_ms = 10_000;
    switch (linux.poll(&fds, limit_ms)) {
        .ready => |ready| if (ready == 0) {
            errExit("sop didn't free the detached window's renderer in {d} ms", .{limit_ms});
        },
        .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
    }
    control.awaitAnswer(.called, "vkDestroyCommandPool");
    // sop takes its next request once the free is done
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{&err});
    };
    for (0..device_count) |_| {
        var err: vow.ReadDeviceError = undefined;
        _ = gpu.readDevice(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
    connection.forgetRenderer(.main) catch |e| switch (e) {
        error.ForgottenFeedbacksFull => errExit(
            "the compositor didn't answer the window's last {d} feedbacks",
            .{display.max_forgotten_feedbacks},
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
        gpu.attachWindow(&err, .main, window, .{}) catch errExit("vow error: {f}", .{err});
    }
    // inherit names the way exactly
    const expected: vow.Presenting = if (server_started and !device_dmabufs)
        .shm
    else
        server_presenting;
    if (!opt.destroyed and gpu.presenting(.main) != expected) errExit(
        "the window presents through {t}, not {t}",
        .{ gpu.presenting(.main), expected },
    );
    try giveWindowImages(connection, gpu);
}

fn checkFlat(cycles: []const u8, baseline: Stats, last: Stats) void {
    if (last.fds > baseline.fds) errExit(
        "sop leaked fds over {s}: at most {d} warming up, {d} at the end",
        .{ cycles, baseline.fds, last.fds },
    );
    if (last.rss_kb > baseline.rss_kb + rss_growth_limit_kb) errExit(
        "sop's memory grew over {s} from {d} kB to {d} kB",
        .{ cycles, baseline.rss_kb, last.rss_kb },
    );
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
    const pid = sopPid(gpu, io);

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
                            .shm_event_base = shm.event_base,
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
            .sop_stderr = if (options.sop_log) |fd| .{ .fd = fd } else .inherit,
            .sop_log_level = .info,
            .sop_read_buffer = sop_read_buffer,
            .sop_write_buffer = sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    expectSopFdsCloexec(&gpu, io);
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err, .{ .timeout = .{ .millis = load_timeout_ms } }) catch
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
    const pid = sopPid(gpu, io);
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
            @backingInt(std.os.linux.SYS.poll),
        }))) break;
        const millisecond: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        switch (std.os.linux.errno(std.os.linux.nanosleep(&millisecond, null))) {
            .SUCCESS, .INTR => {},
            else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
    switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(gpu.impl.sop, .STOP, null, 0))) {
        .SUCCESS => {},
        else => |e| errExit("pidfd_send_signal failed, errno {d}", .{@backingInt(e)}),
    }
    var info: std.os.linux.siginfo_t = undefined;
    const flags = std.os.linux.W.STOPPED | std.os.linux.W.NOWAIT;
    switch (std.os.linux.errno(std.os.linux.waitid(.PIDFD, gpu.impl.sop, &info, flags, null))) {
        .SUCCESS => {},
        else => |e| errExit("waitid failed, errno {d}", .{@backingInt(e)}),
    }
}

fn continueSop(gpu: *const vow.Gpu) void {
    switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(gpu.impl.sop, .CONT, null, 0))) {
        .SUCCESS => {},
        else => |e| errExit("pidfd_send_signal failed, errno {d}", .{@backingInt(e)}),
    }
}

fn sopPid(gpu: *const vow.Gpu, io: std.Io) u64 {
    var path_buffer: [64]u8 = undefined;
    var file_buffer: [4096]u8 = undefined;
    const fdinfo_path = std.fmt.bufPrint(
        &path_buffer,
        "/proc/self/fdinfo/{d}",
        .{gpu.impl.sop},
    ) catch unreachable;
    const fdinfo = std.Io.Dir.cwd().readFile(io, fdinfo_path, &file_buffer) catch |e|
        errExit("reading {s} failed with {t}", .{ fdinfo_path, e });
    return procField(fdinfo, "Pid:", fdinfo_path, 10);
}

/// Creates the device on the best GPU sop lists.
fn createDevice(
    gpu: *vow.Gpu,
    dmabuf_modifiers: []const u64,
    restarts: u8,
) error{DeviceLost}!void {
    const index = pickDevice(gpu);
    var recreates: u8 = 0;
    while (true) : (recreates += 1) {
        {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(&err, index, dmabuf_modifiers, .{}) catch switch (err.kind) {
                .device_lost => {
                    deviceLostOnCreate(recreates, &err);
                    continue;
                },
                // only deinit is left
                .timed_out => return deviceLost(restarts, vow.CreateDeviceError, &err),
                else => errExit("vow error: {f}", .{&err}),
            };
        }
        break;
    }
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{err});
    }
}

/// The best GPU sop lists: a discrete one, then an integrated one. The list
/// stays allocated.
fn pickDevice(gpu: *vow.Gpu) u32 {
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .{}) catch errExit("vow error: {f}", .{&err});
    };
    var best: ?struct { index: u32, rank: u2, dmabufs: bool } = null;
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
        if (best == null or rank > best.?.rank) best = .{
            .index = @intCast(index),
            .rank = rank,
            .dmabufs = device.flags.dma_buf and device.flags.display,
        };
    }
    const device = best orelse errExit("vow found no GPU it can use", .{});
    device_dmabufs = device.dmabufs;
    return device.index;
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
    const sop_log = switch (linux.memfdCreate("sop log", .{})) {
        .fd => |memfd| memfd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.memfd, sop_log);
    var gpu = startGpu(
        connection,
        null,
        display_env,
        io,
        environ,
        sop_read_buffer,
        sop_write_buffer,
        .{ .dri3_without_modifiers = true, .sop_log = sop_log },
    );
    const index = pickDevice(&gpu);
    // a device lost before the step leaves the hang for the next attempt
    control.hangNext(function, .{});
    var recreates: u8 = 0;
    while (true) : (recreates += 1) {
        {
            var err: vow.CreateDeviceError = undefined;
            gpu.startCreateDevice(&err, index, &.{}, .{ .timeout = .{ .millis = 60_000 } }) catch
                errExit("vow error: {f}", .{&err});
        }
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = control.layer.?, .events = std.os.linux.POLL.IN, .revents = 0 },
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        if (fds[0].revents != 0) break;
        {
            var err: vow.DispatchError = undefined;
            gpu.dispatch(&err, .{}) catch errExit("vow error: {f}", .{err});
        }
        {
            var err: vow.CreateDeviceError = undefined;
            _ = gpu.createdDevice(&err) catch {
                if (err.kind == .device_lost) {
                    deviceLostOnCreate(recreates, &err);
                    continue;
                }
                errExit("vow error: {f}", .{&err});
            };
        }
        std.log.info("this device or X server doesn't take createDevice's step " ++
            "linear_exports", .{});
        gpu.deinit(.{});
        return;
    }
    control.awaitAnswer(.hung, function);
    vow_log_size = 0;
    capturing_vow_log = true;
    // the layer holds sop, so it can't finish createDevice
    gpu.deinit(.{ .timeout = .{ .millis = 100 } });
    capturing_vow_log = false;
    var buffer: [64 * 1024]u8 = undefined;
    const log = switch (linux.preadAll(sop_log, &buffer, 0)) {
        .full => errExit("sop's log is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |fail| errExit("read of sop's log failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
    const expected = "killing sop, stuck in createDevice at the driver step linear_exports\n";
    if (std.mem.indexOf(u8, vow_log[0..vow_log_size], expected) == null) {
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

var capturing_vow_log = false;
var vow_log: [64 * 1024]u8 = undefined;
var vow_log_size: usize = 0;

/// Keeps vow's log while capturing_vow_log, and prints every log.
fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (scope == .vow and capturing_vow_log) {
        const line = std.fmt.bufPrint(vow_log[vow_log_size..], format ++ "\n", args) catch
            std.debug.panic("vow's log is over {d} bytes", .{vow_log.len});
        vow_log_size += line.len;
    }
    std.log.defaultLog(level, scope, format, args);
}

/// Wayland: gives the window the images vow made for it at its attach or
/// resize, as new buffers, right after it: sop draws a frame left pending
/// into them.
fn giveWindowImages(connection: *display.Connection, gpu: *vow.Gpu) error{WriteFailed}!void {
    const new_images = blk: {
        var err: vow.NewWindowImagesError = undefined;
        break :blk gpu.newWindowImages(&err, .main, .{}) catch errExit("vow error: {f}", .{err});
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
            gpu.setWindowBuffers(&err, .main, .{ .ids = buffers.ids, .explicit_sync = null }, .{}) catch
                errExit("vow error: {f}", .{err});
        }
    }
}

/// Submits a frame if vow can present into the window.
fn drawFrame(connection: *display.Connection, gpu: *vow.Gpu) error{WriteFailed}!bool {
    if (!gpu.windowReady(.main)) return false;
    const frame = gpu.beginFrame(.main);
    frame.pass(background);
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
/// How windows present when the device can give the server dma-bufs, or
/// with inherit, always.
var server_presenting: vow.Presenting = undefined;
/// The device sop uses exports dma-bufs the server can read.
var device_dmabufs: bool = undefined;
var validation: test_validation.Validation = undefined;
var validation_started = false;

fn failValidation() noreturn {
    errExit("sop broke Vulkan's rules", .{});
}

/// On a failure: prints the server's log, and removes what the test made.
fn cleanUp() void {
    if (server_started) {
        server_started = false;
        server.printLog();
        server.stop();
    }
    if (validation_started) {
        validation_started = false;
        validation.stop();
    }
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    cleanUp();
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const linux = @import("linux");
const x11 = @import("x11");
const display = @import("display").configure(.{ .WindowId = vow.WindowId });
const layer_control = @import("layer_control");
const test_server = @import("server");
const test_validation = @import("validation");
const deadline = @import("deadline");
const variant = @import("variant");
