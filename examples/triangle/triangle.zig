//! Draws a spinning triangle in a window, on Wayland or X11. With
//! --two-windows, a second window spins its triangle the other way.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { main, second },
    .ModuleId = enum { app },
}, .{
    .application_name = "triangle",
    .application_version = 0,
    .windows = .{
        .main = .{ .max_passes = 1, .max_draws = 1 },
        .second = .{ .max_passes = 1, .max_draws = 1 },
    },
    .modules = .{ .app = .{ .pipelines = &.{.{
        .name = "triangle",
        .Push = Push,
        .vertex_spirv = @embedFile("triangle.vert.spv"),
        .fragment_spirv = @embedFile("triangle.frag.spv"),
    }} } },
});

const Push = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

const background = [4]f32{ 0.2, 0.2, 0.2, 1 };

const triangle = [3][2]f32{ .{ -0.5, 0.5 }, .{ 0.5, 0.5 }, .{ 0, -0.5 } };
/// One for each corner of the triangle, blended across it.
const colors = [3][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } };
const radians_per_second = 1.0;

pub fn main(init: std.process.Init.Minimal) !void {
    const window_ids = std.enums.values(vow.WindowId);
    const windows = blk: {
        var args = init.args.iterate();
        _ = args.next();
        const arg = args.next() orelse break :blk window_ids[0..1];
        if (!std.mem.eql(u8, arg, "--two-windows")) {
            std.log.err("unknown argument '{s}'", .{arg});
            std.process.exit(1);
        }
        if (args.next()) |extra| {
            std.log.err("extra argument '{s}'", .{extra});
            std.process.exit(1);
        }
        break :blk window_ids;
    };
    const display_env = blk: {
        var err: display.EnvironError = undefined;
        break :blk display.initEnviron(&err, init.environ) catch {
            std.log.err("{f}", .{err});
            std.process.exit(1);
        };
    };

    var threaded: std.Io.Threaded = .init(.failing, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var read_buffer: [display.read_buffer_size]u8 = undefined;
    var write_buffer: [display.write_buffer_size]u8 = undefined;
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
        ) catch errExitDialog(&display_env, io, "{f}", .{err});
    };
    defer connection.close();

    run(&connection, &display_env, io, init.environ, windows) catch |err| switch (err) {
        error.WriteFailed => if (connection.writeSawClose()) errExitDialog(
            &display_env,
            io,
            "the display server closed the connection",
            .{},
        ) else errExitDialog(
            &display_env,
            io,
            "write to display socket failed with {t}",
            .{connection.writeError()},
        ),
        error.ReadFailed => errExitDialog(
            &display_env,
            io,
            "read from display socket failed with {t}",
            .{connection.streamReader().err.?},
        ),
        error.EndOfStream => errExitDialog(
            &display_env,
            io,
            "the display server closed the connection",
            .{},
        ),
    };
}

fn run(
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    environ: std.process.Environ,
    windows: []const vow.WindowId,
) error{ WriteFailed, ReadFailed, EndOfStream }!void {
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_instance.deinit();
    var app: App = .{
        .connection = connection,
        .display_env = display_env,
        .io = io,
        .environ = environ,
        .windows = windows,
        .arena = arena_instance.allocator(),
        .sop_read_buffer = &sop_read_buffer,
        .sop_write_buffer = &sop_write_buffer,
        .dmabuf_modifiers = std.ArrayList(u64).initCapacity(arena_instance.allocator(), 32) catch
            errExitDialog(display_env, io, "out of memory", .{}),
        .start = .now(io, .awake),
    };
    defer if (app.gpu) |*gpu| gpu.deinit(.default);
    while (true) app.step() catch |err| switch (err) {
        error.Restart => try app.restart(),
        error.Close => return,
        error.WriteFailed, error.ReadFailed, error.EndOfStream => |e| return e,
    };
}

/// A new sop fixes sop exiting and a lost device, but one that keeps
/// failing would restart forever.
const max_restarts = 3;
comptime {
    // each restart forgets a frame's feedback that may never be answered
    std.debug.assert(max_restarts <= display.max_forgotten_feedbacks);
}

const App = struct {
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    environ: std.process.Environ,
    windows: []const vow.WindowId,
    arena: std.mem.Allocator,
    sop_read_buffer: []u8,
    sop_write_buffer: []u8,
    /// The compositor's, for vow.
    dmabuf_modifiers: std.ArrayList(u64),
    dmabuf_main_device: ?u64 = null,
    explicit_sync: bool = false,
    start: std.Io.Timestamp,
    gpu: ?vow.Gpu = null,
    /// To attach again after a restart.
    window: std.EnumArray(vow.WindowId, ?vow.Window) = .initFill(null),
    presenting: std.EnumArray(vow.WindowId, bool) = .initFill(false),
    /// Since a frame was last shown.
    restarts: u8 = 0,

    /// Handles what the display server has sent, then waits for more,
    /// handling vow meanwhile.
    fn step(app: *App) error{ WriteFailed, ReadFailed, EndOfStream, Restart, Close }!void {
        const connection = app.connection;
        while (true) {
            const event = blk: {
                var err: display.EventError = undefined;
                break :blk connection.handleBufferedEvents(&err) catch
                    app.errExitDialogWithSop("display error: {f}", .{err});
            } orelse break;
            switch (event) {
                .dmabuf_modifier => |modifier| {
                    app.dmabuf_modifiers.append(app.arena, modifier) catch
                        app.errExitDialogWithSop("out of memory", .{});
                },
                .dmabuf_main_device => |device| app.dmabuf_main_device = device,
                .explicit_sync => app.explicit_sync = true,
                .ready => {
                    for (app.windows) |id| {
                        try connection.writeCreateWindow(id, .{ .width = 640, .height = 480 });
                        try connection.writeShowWindow(id);
                    }
                    try app.initGpu();
                },
                .created => |*created| {
                    app.window.set(created.window, .{
                        .width = created.size.width,
                        .height = created.size.height,
                        .handle = switch (created.handle) {
                            .x11 => |id| .{ .x11 = id },
                            .wayland => |surface| .{ .wayland = surface },
                        },
                    });
                    try app.attach(created.window);
                },
                .close, .destroyed => return error.Close,
                .x11_error => |*e| app.errExitDialogWithSop("X11 error: {f}", .{e}),
                // display's config doesn't ask for pointer events, and the app
                // sends no X11 requests or presents of its own
                .pointer, .x11_reply, .x11_pixmap_idle => unreachable,
                .resize => |*resize| {
                    const window = &app.window.getPtr(resize.window).*.?;
                    window.width = resize.size.width;
                    window.height = resize.size.height;
                    {
                        var err: vow.ResizeWindowError = undefined;
                        app.gpu.?.resizeWindow(
                            &err,
                            resize.window,
                            resize.size.width,
                            resize.size.height,
                            .{},
                            .default,
                        ) catch return app.fail(vow.ResizeWindowError, &err);
                    }
                    try app.giveWindowImages(resize.window);
                    try app.drawIfStopped(resize.window);
                },
                .shown => |id| {
                    app.restarts = 0;
                    app.gpu.?.frameShown(id);
                    app.presenting.set(id, try app.drawFrame(id));
                },
                .buffer_released => |*released| {
                    app.gpu.?.releaseWindowBuffer(released.window, released.index);
                },
                .window_buffers => |*new| {
                    {
                        var err: vow.SetWindowBuffersError = undefined;
                        app.gpu.?.setWindowBuffers(
                            &err,
                            new.window,
                            vowBuffers(&new.buffers),
                            .default,
                        ) catch return app.fail(vow.SetWindowBuffersError, &err);
                    }
                    try app.drawIfStopped(new.window);
                },
                .window_buffers_refused => |id| {
                    // sop picks shared memory without the compositor's modifiers
                    std.log.warn("the compositor refused window {t}'s dma-bufs, so sop restarts without them", .{id});
                    app.dmabuf_modifiers.clearRetainingCapacity();
                    return error.Restart;
                },
            }
        }

        while (true) {
            if (app.gpu) |*gpu| for (app.windows) |id| if (gpu.frameFailure(id)) |*failure| {
                return app.fail(vow.FrameError, failure);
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
                    .fd = if (app.gpu) |*gpu| gpu.fd() else -1,
                    .events = std.os.linux.POLL.IN,
                    .revents = 0,
                },
            };
            switch (linux.poll(&fds, -1)) {
                .ready => {},
                .errno => |e| app.errExitDialogWithSop(
                    "poll failed, errno {d}",
                    .{e},
                ),
            }
            if (fds[1].revents != 0) {
                {
                    var err: vow.DispatchError = undefined;
                    app.gpu.?.dispatch(&err) catch return app.fail(vow.DispatchError, &err);
                }
                for (app.windows) |id| try app.drawIfStopped(id);
            }
            if (fds[0].revents != 0) {
                try connection.fillMore();
                return;
            }
        }
    }

    /// Restarts sop, up to max_restarts in a row, or shows the error and
    /// exits.
    fn fail(app: *App, comptime E: type, err: *const E) error{Restart} {
        if (app.restarts == max_restarts) app.errExitDialogWithSop(
            "vow error: {f}, after restarting sop {d} times in a row",
            .{ err, max_restarts },
        );
        app.restarts += 1;
        std.log.err("vow error: {f}, restarting sop", .{err});
        return error.Restart;
    }

    /// errExitDialog, ending sop first: after a timed-out call, deinit logs
    /// where sop is stuck. The message is formatted first, since args can
    /// point into the Gpu.
    fn errExitDialogWithSop(app: *App, comptime format: []const u8, args: anytype) noreturn {
        std.log.err(format, args);
        const message = dialogMessage(format, args);
        if (app.gpu) |*gpu| gpu.deinit(.default);
        exitDialog(app.display_env, app.io, message);
    }

    fn restart(app: *App) error{WriteFailed}!void {
        while (true) {
            for (app.windows) |id| app.connection.forgetRenderer(id) catch |e| switch (e) {
                // the compositor answers them in commit order, by a shown frame,
                // which resets restarts
                error.ForgottenFeedbacksFull => app.errExitDialogWithSop(
                    "the compositor didn't answer window {t}'s last {d} frames' feedbacks",
                    .{ id, display.max_forgotten_feedbacks },
                ),
            };
            if (app.gpu) |*gpu| gpu.deinit(.default);
            app.gpu = null;
            app.initGpu() catch |err| switch (err) {
                error.Restart => continue,
            };
            const attached = for (app.windows) |id| {
                if (app.window.get(id) == null) continue;
                app.attach(id) catch |err| switch (err) {
                    error.Restart => break false,
                    error.WriteFailed => |e| return e,
                };
            } else true;
            if (attached) return;
        }
    }

    fn attach(app: *App, id: vow.WindowId) error{ WriteFailed, Restart }!void {
        {
            var err: vow.AttachWindowError = undefined;
            app.gpu.?.attachWindow(&err, id, app.window.get(id).?, .default) catch
                return app.fail(vow.AttachWindowError, &err);
        }
        try app.giveWindowImages(id);
        app.presenting.set(id, try app.drawFrame(id));
    }

    /// Starts sop and picks a GPU, once the display's setup is done.
    fn initGpu(app: *App) error{Restart}!void {
        // not app.gpu = blk: its error paths read app.gpu
        const started = blk: {
            var err: vow.InitError = undefined;
            break :blk vow.Gpu.init(&err, .{
                .environ = app.environ,
                .display = switch (app.connection.*) {
                    .x11 => |*x11| .{ .x11 = renderer: {
                        const shm = x11.shm orelse app.errExitDialogWithSop(
                            "vow unable to render to this window, X server missing MIT-SHM 1.2",
                            .{},
                        );
                        const present = x11.present orelse app.errExitDialogWithSop(
                            "vow unable to render to this window, " ++
                                "X server missing Present extension",
                            .{},
                        );
                        const renderer = connected: {
                            var connect_err: display.ConnectError = undefined;
                            break :connected x11.connectRenderer(
                                &connect_err,
                                &app.display_env.x11,
                            ) catch app.errExitDialogWithSop(
                                "display error: {f}",
                                .{connect_err},
                            );
                        };
                        break :renderer .{
                            .socket = renderer.socket,
                            .resource_id_base = renderer.resource_id_base,
                            .resource_id_mask = renderer.resource_id_mask,
                            .depth = x11.depth,
                            .shm_opcode = shm.opcode_base,
                            .present_opcode = present.opcode_base,
                            .dri3 = if (x11.dri3) |dri3| .{
                                .opcode = dri3.extension.opcode_base,
                                .modifiers = dri3.modifiers,
                            } else null,
                            .root = @backingInt(x11.root),
                            .present_serial_base = renderer.present_serial_base,
                        };
                    } },
                    .wayland => .{ .wayland = .{
                        .socket = app.connection.socket().handle,
                        .main_device = app.dmabuf_main_device,
                    } },
                },
                .sop_stderr = .inherit,
                .sop_read_buffer = app.sop_read_buffer,
                .sop_write_buffer = app.sop_write_buffer,
            }) catch return app.fail(vow.InitError, &err);
        };
        app.gpu = started;
        const gpu = &app.gpu.?;

        {
            var err: vow.LoadVulkanError = undefined;
            gpu.loadVulkan(&err, .default) catch return app.fail(vow.LoadVulkanError, &err);
        }
        const device_count = blk: {
            var err: vow.AllocDeviceListError = undefined;
            break :blk gpu.allocDeviceList(&err, .default) catch
                return app.fail(vow.AllocDeviceListError, &err);
        };
        // prefers a discrete GPU, then an integrated one
        var best: ?struct { index: u32, rank: u2 } = null;
        for (0..device_count) |index| {
            const device = blk: {
                var err: vow.ReadDeviceError = undefined;
                break :blk gpu.readDevice(&err, .default) catch return app.fail(
                    vow.ReadDeviceError,
                    &err,
                );
            };
            std.log.info("device {d}: {s}, {t}, missing {t}, dma_buf {}", .{
                index,
                std.mem.sliceTo(&device.name, 0),
                device.type,
                device.missing,
                device.flags.dma_buf,
            });
            if (device.missing != .nothing) continue;
            const rank: u2 = switch (device.type) {
                .discrete_gpu => 3,
                .integrated_gpu => 2,
                else => 1,
            };
            if (best == null or rank > best.?.rank) {
                best = .{ .index = @intCast(index), .rank = rank };
            }
        }
        {
            const picked = best orelse
                app.errExitDialogWithSop("vow found no GPU it can use", .{});
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(
                &err,
                picked.index,
                app.dmabuf_modifiers.items,
                .{ .explicit_sync = app.explicit_sync },
                .default,
            ) catch return app.fail(vow.CreateDeviceError, &err);
        }
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch return app.fail(
                vow.DeallocDeviceListError,
                &err,
            );
        }
    }

    /// Draws a frame if none is out, such as after a frame found the window
    /// with no buffers.
    fn drawIfStopped(app: *App, id: vow.WindowId) error{WriteFailed}!void {
        if (app.presenting.get(id)) return;
        app.presenting.set(id, try app.drawFrame(id));
    }

    /// Wayland: gives the window the images vow made at its attach or resize
    /// as new buffers, so sop can draw a frame left pending into them.
    fn giveWindowImages(app: *App, id: vow.WindowId) error{ WriteFailed, Restart }!void {
        const new_images = blk: {
            var err: vow.NewWindowImagesError = undefined;
            break :blk app.gpu.?.newWindowImages(&err, id, .default) catch
                return app.fail(vow.NewWindowImagesError, &err);
        };
        const images = new_images orelse return;
        const buffers = try app.connection.writeWindowBuffers(id, .{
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
            app.gpu.?.setWindowBuffers(&err, id, vowBuffers(&buffers), .default) catch
                return app.fail(vow.SetWindowBuffersError, &err);
        }
    }

    /// Draws and submits the window's next frame if vow can present into it.
    /// Called only with no frame in flight.
    fn drawFrame(app: *App, id: vow.WindowId) error{WriteFailed}!bool {
        const gpu = &app.gpu.?;
        if (!gpu.windowReady(id)) return false;

        const elapsed = app.start.durationTo(.now(app.io, .awake)).nanoseconds;
        const seconds = @as(f32, @floatFromInt(elapsed)) / std.time.ns_per_s;
        const direction: f32 = switch (id) {
            .main => 1,
            .second => -1,
        };
        const push: Push = .{
            .colors = colors,
            .positions = rotate(triangle, direction * seconds * radians_per_second),
        };
        const frame = gpu.beginFrame(id);
        frame.pass(.{ .clear = background });
        frame.draw(.{ .app = .triangle }, .{ .push = push, .vertex_count = 3 });
        // Wayland: the presentation feedback request has to reach the
        // compositor before sop's commit, so it's written and flushed first
        try app.connection.writePresentationFeedback(id);
        try app.connection.flush();
        gpu.submit(id, .{});
        return true;
    }
};

fn vowBuffers(buffers: *const display.WindowBuffers) vow.WindowBuffers {
    return .{
        .ids = buffers.ids,
        .explicit_sync = if (buffers.explicit_sync) |*sync| .{
            .surface = sync.surface,
            .timelines = sync.timelines,
        } else null,
    };
}

fn rotate(points: [3][2]f32, angle: f32) [3][2]f32 {
    const cos = @cos(angle);
    const sin = @sin(angle);
    var rotated: [3][2]f32 = undefined;
    for (points, &rotated) |p, *r| r.* = .{ cos * p[0] - sin * p[1], sin * p[0] + cos * p[1] };
    return rotated;
}

/// Logs the error and shows it in the error dialog, then exits.
fn errExitDialog(
    display_env: *const display.Environment,
    io: std.Io,
    comptime format: []const u8,
    args: anytype,
) noreturn {
    std.log.err(format, args);
    exitDialog(display_env, io, dialogMessage(format, args));
}

fn dialogMessage(comptime format: []const u8, args: anytype) []const u8 {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    return std.fmt.allocPrint(arena.allocator(), format, args) catch |e| switch (e) {
        error.OutOfMemory => {
            std.log.err("no memory for the error dialog", .{});
            std.process.exit(1);
        },
    };
}

/// Shows message in the error dialog, then exits.
fn exitDialog(display_env: *const display.Environment, io: std.Io, message: []const u8) noreturn {
    {
        var err: display.ErrorDialogError = undefined;
        display.errorDialog(&err, display_env, io, message) catch
            std.log.err("the error dialog failed: {f}", .{err});
    }
    std.process.exit(1);
}

const std = @import("std");
const linux = @import("linux");
const display = @import("display").configure(.{ .WindowId = vow.WindowId });
