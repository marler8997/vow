//! Creates the device and destroys it, over and over, and in each device
//! attaches a window, draws into it, resizes it and detaches it, over and
//! over, checking sop's fds and memory stay flat across both. Under the
//! validation layer, each destroyed device reports any Vulkan object it
//! leaves.

const device_cycles = 10;
/// Window cycles in each device cycle.
const window_cycles = 8;
/// Frames drawn in each window cycle, resizing halfway.
const window_frames = 6;
/// Cycles before the first measurement of each kind, for what the driver
/// allocates once.
const warmup_cycles = 2;
/// How much sop's memory may grow after the warmup.
const rss_growth_limit_kb = 2048;

const background = [4]f32{ 0.2, 0.2, 0.2, 1 };
const triangle = [3][2]f32{ .{ -0.5, 0.5 }, .{ 0.5, 0.5 }, .{ 0, -0.5 } };
const colors = [3][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } };

pub fn main(init: std.process.Init.Minimal) !void {
    const display_env = blk: {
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
    var stream_reader: std.Io.net.Stream.Reader = undefined;
    var stream_writer: std.Io.net.Stream.Writer = undefined;
    var restarts: u8 = 0;
    while (true) : (restarts += 1) {
        var connection = blk: {
            var err: display.ConnectError = undefined;
            break :blk display.connect(
                &err,
                &display_env,
                io,
                &stream_reader,
                &read_buffer,
                &stream_writer,
                &write_buffer,
            ) catch errExit("{f}", .{err});
        };
        defer connection.close();

        run(&connection, &display_env, io, init.environ, restarts) catch |err| switch (err) {
            error.DeviceLost => continue,
            error.WriteFailed => errExit(
                "write to display socket failed with {t}",
                .{connection.writeError()},
            ),
            error.ReadFailed => errExit(
                "read from display socket failed with {t}",
                .{connection.streamReader().err.?},
            ),
            error.EndOfStream => errExit("the display server closed the connection", .{}),
        };
        return;
    }
}

/// The NVIDIA fault in TODO's first entry loses the device as it's made or at
/// its first frame, which a new sop gets past, but one that keeps failing
/// would restart forever.
const max_restarts = 3;

/// Starts the cycles over with a new sop, since its stats are the cycles',
/// up to max_restarts in a row.
fn deviceLost(restarts: u8, comptime E: type, err: *const E) error{DeviceLost} {
    if (restarts == max_restarts) errExit(
        "vow error: {f}, after restarting sop {d} times in a row",
        .{ err, max_restarts },
    );
    std.log.warn("vow error: {f}, starting the cycles over with a new sop", .{err});
    return error.DeviceLost;
}

const Stats = struct { fds: u32, rss_kb: u64 };

fn run(
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    environ: std.process.Environ,
    restarts: u8,
) error{ WriteFailed, ReadFailed, EndOfStream, DeviceLost }!void {
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu: ?vow.Gpu = null;
    defer if (gpu) |*started| started.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var dmabuf_modifiers: std.ArrayList(u64) = std.ArrayList(u64).initCapacity(arena, 32) catch
        errExit("out of memory", .{});

    var window: ?vow.Window = null;
    var device_cycle: u32 = 0;
    var window_cycle: u32 = 0;
    var frames: u32 = 0;
    // the highest over each warmup: the driver's fd count moves within a
    // range, so a leak is a count above it
    var baseline_window: Stats = undefined;
    var baseline_device: Stats = undefined;
    var presenting = false;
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
                .ready => {
                    try connection.writeCreateWindow(.main, .{ .width = 640, .height = 480 });
                    try connection.writeShowWindow(.main);
                    gpu = startGpu(
                        connection,
                        display_env,
                        environ,
                        &sop_read_buffer,
                        &sop_write_buffer,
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
                    try attach(connection, &gpu.?, window.?);
                    presenting = try drawFrame(connection, &gpu.?);
                },
                .close => errExit("the window closed before the cycles were done", .{}),
                .x11_error => |*e| errExit("X11 error: {f}", .{e}),
                // the cycles resize it themselves
                .resize => {},
                .shown => {
                    gpu.?.frameShown(.main);
                    frames += 1;
                    if (frames == window_frames / 2) {
                        var err: vow.ResizeWindowError = undefined;
                        gpu.?.resizeWindow(&err, .main, 800, 600) catch
                            errExit("vow error: {f}", .{err});
                        try giveWindowImages(connection, &gpu.?);
                    }
                    if (frames == window_frames) {
                        frames = 0;
                        var detach_err: vow.DetachWindowError = undefined;
                        gpu.?.detachWindow(&detach_err, .main) catch
                            errExit("vow error: {f}", .{detach_err});
                        connection.forgetWindowImages(.main);
                        window_cycle += 1;
                        const window_stats = sopStats(&gpu.?, io);
                        warmUp(&baseline_window, window_cycle, window_stats);
                        if (window_cycle == window_cycles) {
                            checkFlat("window cycles", baseline_window, window_stats);
                            window_cycle = 0;
                            var destroy_err: vow.DestroyDeviceError = undefined;
                            gpu.?.destroyDevice(&destroy_err) catch
                                errExit("vow error: {f}", .{destroy_err});
                            device_cycle += 1;
                            const device_stats = sopStats(&gpu.?, io);
                            std.log.info(
                                "device cycle {d}: sop has {d} fds and {d} kB resident",
                                .{ device_cycle, device_stats.fds, device_stats.rss_kb },
                            );
                            warmUp(&baseline_device, device_cycle, device_stats);
                            if (device_cycle == device_cycles) {
                                checkFlat("device cycles", baseline_device, device_stats);
                                std.log.info(
                                    "{d} device cycles of {d} window cycles without a leak",
                                    .{ device_cycles, window_cycles },
                                );
                                return;
                            }
                            try createDevice(&gpu.?, dmabuf_modifiers.items, restarts);
                        }
                        try attach(connection, &gpu.?, window.?);
                    }
                    presenting = try drawFrame(connection, &gpu.?);
                },
                .buffer_released => |*released| gpu.?.releaseWindowBuffer(.main, released.index),
                .window_buffers => |*new| {
                    var err: vow.SetWindowBuffersError = undefined;
                    gpu.?.setWindowBuffers(&err, .main, new.buffers) catch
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
                var err: vow.DispatchError = undefined;
                gpu.?.dispatch(&err) catch errExit("vow error: {f}", .{err});
                if (!presenting) presenting = try drawFrame(connection, &gpu.?);
            }
            if (fds[0].revents != 0) {
                try connection.fillMore();
                break;
            }
        }
    }
}

fn attach(
    connection: *display.Connection,
    gpu: *vow.Gpu,
    window: vow.Window,
) error{WriteFailed}!void {
    var err: vow.AttachWindowError = undefined;
    gpu.attachWindow(&err, .main, window) catch errExit("vow error: {f}", .{err});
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
fn warmUp(baseline: *Stats, cycle: u32, stats: Stats) void {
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
fn sopStats(gpu: *const vow.Gpu, io: std.Io) Stats {
    var path_buffer: [64]u8 = undefined;
    var file_buffer: [4096]u8 = undefined;
    const fdinfo_path = std.fmt.bufPrint(&path_buffer, "/proc/self/fdinfo/{d}", .{gpu.sop}) catch
        unreachable;
    const fdinfo = std.Io.Dir.cwd().readFile(io, fdinfo_path, &file_buffer) catch |e|
        errExit("reading {s} failed with {t}", .{ fdinfo_path, e });
    const pid = procField(fdinfo, "Pid:", fdinfo_path);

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
    return .{ .fds = fds, .rss_kb = procField(status, "VmRSS:", status_path) };
}

/// The number after name at the start of one of text's lines.
fn procField(text: []const u8, comptime name: []const u8, path: []const u8) u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, name)) continue;
        var words = std.mem.tokenizeAny(u8, line[name.len..], " \t");
        const number = words.next() orelse errExit("{s} has no number after {s}", .{ path, name });
        return std.fmt.parseInt(u64, number, 10) catch
            errExit("{s} has '{s}' after {s}", .{ path, number, name });
    }
    errExit("{s} has no {s}", .{ path, name });
}

fn startGpu(
    connection: *display.Connection,
    display_env: *const display.Environment,
    environ: std.process.Environ,
    sop_read_buffer: []u8,
    sop_write_buffer: []u8,
) vow.Gpu {
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = environ,
            .display = switch (connection.*) {
                .x11 => |*x11| .{ .x11 = renderer: {
                    const shm = x11.shm orelse errExit("the X server has no MIT-SHM 1.2", .{});
                    const present = x11.present orelse
                        errExit("the X server has no Present extension", .{});
                    var connect_err: display.ConnectError = undefined;
                    const renderer = x11.connectRenderer(&connect_err, &display_env.x11) catch
                        errExit("display error: {f}", .{connect_err});
                    break :renderer .{
                        .socket = renderer.socket,
                        .resource_id_base = renderer.resource_id_base,
                        .resource_id_mask = renderer.resource_id_mask,
                        .depth = x11.depth,
                        .shm_opcode = shm.opcode_base,
                        .shm_event_base = shm.event_base,
                        .present_opcode = present.opcode_base,
                        .dri3_opcode = if (x11.dri3) |dri3| dri3.opcode_base else null,
                    };
                } },
                .wayland => .{ .wayland = .{ .socket = connection.socket().handle } },
            },
            .sop_stderr = .inherit,
            .sop_read_buffer = sop_read_buffer,
            .sop_write_buffer = sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    var err: vow.LoadVulkanError = undefined;
    gpu.loadVulkan(&err) catch errExit("vow error: {f}", .{err});
    return gpu;
}

/// Creates the device on the best GPU sop lists: a discrete one, then an
/// integrated one.
fn createDevice(
    gpu: *vow.Gpu,
    dmabuf_modifiers: []const u64,
    restarts: u8,
) error{DeviceLost}!void {
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err) catch errExit("vow error: {f}", .{&err});
    };
    var best: ?struct { index: u32, rank: u2 } = null;
    for (0..device_count) |index| {
        const device = blk: {
            var err: vow.ReadDeviceError = undefined;
            break :blk gpu.readDevice(&err) catch errExit("vow error: {f}", .{err});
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
    {
        var err: vow.CreateDeviceError = undefined;
        gpu.createDevice(&err, picked.index, dmabuf_modifiers) catch {
            if (err.kind == .device_lost) return deviceLost(restarts, vow.CreateDeviceError, &err);
            errExit("vow error: {f}", .{&err});
        };
    }
    var err: vow.DeallocDeviceListError = undefined;
    gpu.deallocDeviceList(&err) catch errExit("vow error: {f}", .{err});
}

/// Wayland: gives the window the images vow made for it at its attach or
/// resize, as new buffers, right after it: sop draws a frame left pending
/// into them.
fn giveWindowImages(connection: *display.Connection, gpu: *vow.Gpu) error{WriteFailed}!void {
    const new_images = blk: {
        var err: vow.NewWindowImagesError = undefined;
        break :blk gpu.newWindowImages(&err, .main) catch errExit("vow error: {f}", .{err});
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
                } },
            },
        }) orelse return;
        var err: vow.SetWindowBuffersError = undefined;
        gpu.setWindowBuffers(&err, .main, buffers) catch
            errExit("vow error: {f}", .{err});
    }
}

/// Submits a frame if vow can present into the window.
fn drawFrame(connection: *display.Connection, gpu: *vow.Gpu) error{WriteFailed}!bool {
    if (!gpu.windowReady(.main)) return false;
    gpu.frame(.main).* = .{
        .pass_count = 1,
        .passes = .{.{
            .clear = background,
            .draw_count = 1,
            .draws = .{.{ .app = .{ .triangle = .{
                .push = .{ .colors = colors, .positions = triangle },
                .vertex_count = 3,
            } } }},
        }},
    };
    // Wayland: the presentation feedback request has to reach the compositor
    // before sop's commit, so it's written and flushed first
    try connection.writePresentationFeedback(.main);
    try connection.flush();
    gpu.submit(.main);
    return true;
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const linux = @import("linux");
const display = @import("display").configure(.{ .WindowId = vow.config.WindowId });
const vow = @import("vow");
