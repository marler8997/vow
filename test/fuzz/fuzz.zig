const vow = @import("vow_template").configure(.{
    .WindowId = enum { w0, w1, w2, w3, w4, w5, w6, w7, w8, w9 },
    .ImageId = enum { i0, i1, i2 },
    // The same module three times, so ids in one module never name another's.
    .ModuleId = enum { a, b, c },
}, .{
    .application_name = "fuzz",
    .application_version = 0,
    .windows = .{
        .w0 = limits,
        .w1 = limits,
        .w2 = limits,
        .w3 = limits,
        .w4 = limits,
        .w5 = limits,
        .w6 = limits,
        .w7 = limits,
        .w8 = limits,
        .w9 = limits,
    },
    .images = .{ .i0 = limits, .i1 = limits, .i2 = limits },
    .modules = .{ .a = fuzz_module, .b = fuzz_module, .c = fuzz_module },
});

const SolidPush = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

const TexturedPush = extern struct {
    positions: [3][2]f32,
    texture: u32,
    sampler: u32,
};

/// rects.vert's, which draws an instance per rect.
const RectsPush = extern struct {
    /// The device address of a module's small buffer, where the rects are.
    rects: u64,
};

/// In normalized device coordinates.
const Rect = extern struct {
    min: [2]f32,
    max: [2]f32,
    color: [4]f32,
};

const max_rects = 4;

const limits: vow_config.FrameLimits = .{
    .max_uploads = 4,
    .max_passes = 3,
    .max_draws = 12,
    .max_clips = 12,
};

const fuzz_module: vow_config.Module = .{
    .textures = &.{
        .{ .name = "color", .width = 64, .height = 32, .format = .bgra8_unorm },
        .{ .name = "mask", .width = 33, .height = 17, .format = .r8_unorm },
        .{ .name = "srgb", .width = 16, .height = 8, .format = .rgba8_srgb },
        .{ .name = "pairs", .width = 7, .height = 5, .format = .rg8_unorm },
    },
    .samplers = &.{
        .{ .name = "nearest", .filter = .nearest },
        .{ .name = "linear", .filter = .linear },
        .{ .name = "repeat", .filter = .linear, .address_mode = .repeat },
        .{ .name = "mirrored", .filter = .nearest, .address_mode = .mirrored_repeat },
    },
    .buffers = &.{
        .{ .name = "staging", .size = 64 * 32 * 4 + 33 * 17 },
        .{ .name = "small", .size = 600 },
    },
    .pipelines = &.{
        .{
            .name = "solid",
            .Push = SolidPush,
            .vertex_spirv = @embedFile("solid.vert.spv"),
            .fragment_spirv = @embedFile("solid.frag.spv"),
        },
        .{
            .name = "blended",
            .Push = SolidPush,
            .vertex_spirv = @embedFile("solid.vert.spv"),
            .fragment_spirv = @embedFile("solid.frag.spv"),
            .topology = .triangle_strip,
            .blend = .{
                .color = .{ .src = .src_alpha, .dst = .one_minus_src_alpha },
                .alpha = .{ .src = .one, .dst = .one_minus_src_alpha },
            },
        },
        .{
            .name = "textured",
            .Push = TexturedPush,
            .vertex_spirv = @embedFile("textured.vert.spv"),
            .fragment_spirv = @embedFile("textured.frag.spv"),
        },
        .{
            .name = "rects",
            .Push = RectsPush,
            .vertex_spirv = @embedFile("rects.vert.spv"),
            .fragment_spirv = @embedFile("solid.frag.spv"),
        },
    },
};

const background = [4]f32{ 0.2, 0.2, 0.2, 1 };
const triangle = [3][2]f32{ .{ -0.5, 0.5 }, .{ 0.5, 0.5 }, .{ 0, -0.5 } };
const colors = [3][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } };
const translucent_colors = [3][4]f32{ .{ 1, 1, 0, 0.5 }, .{ 0, 1, 1, 0.5 }, .{ 1, 0, 1, 0.5 } };
/// What every module's small buffer starts with, for its rects draws.
const rects = [max_rects]Rect{
    .{ .min = .{ -0.9, -0.9 }, .max = .{ -0.1, -0.1 }, .color = colors[0] },
    .{ .min = .{ 0.1, -0.9 }, .max = .{ 0.9, -0.1 }, .color = colors[1] },
    .{ .min = .{ -0.9, 0.1 }, .max = .{ -0.1, 0.9 }, .color = colors[2] },
    .{ .min = .{ -0.5, -0.5 }, .max = .{ 0.5, 0.5 }, .color = translucent_colors[0] },
};
/// Past the driver's own timeout of GPU work, after which sop exits: NVIDIA's
/// takes about 5 s.
const frame_timeout_ns = 10 * std.time.ns_per_s;

/// The time each input, and the servers' start, has before the test fails
/// as hung. Over twice the longest input seen, with sop restarts.
const input_seconds = 120;

/// A new sop fixes sop exiting and a lost device, but one that keeps
/// failing would restart forever.
const max_restarts = 3;
comptime {
    // each restart forgets a frame's feedback that may never be answered
    std.debug.assert(max_restarts <= display.max_forgotten_feedbacks);
}

const window_ids = std.enums.values(vow.WindowId);
const image_ids = std.enums.values(vow.ImageId);
const max_image_width = 160;
const max_image_height = 120;

/// background as an image's BGRA pixels.
const background_pixel = [4]u8{
    unorm(background[2]),
    unorm(background[1]),
    unorm(background[0]),
    unorm(background[3]),
};

/// The display servers the test starts.
const Server = enum {
    x11_shm,
    x11_dmabuf,
    wayland_shm,
    wayland_dmabuf,

    fn kind(server: Server) test_server.Kind {
        return switch (server) {
            .x11_shm => .xvfb,
            .x11_dmabuf => .xwayland,
            .wayland_shm => .weston_pixman,
            .wayland_dmabuf => .weston_gl,
        };
    }

    /// The path the server is there to fuzz, on a device that exports
    /// dma-bufs it can read.
    fn presenting(server: Server) vow.Presenting {
        return switch (server) {
            .x11_shm, .wayland_shm => .shm,
            .x11_dmabuf, .wayland_dmabuf => .dmabuf,
        };
    }
};
const servers = std.enums.values(Server);

/// A connection to one of the servers, and the fuzzing on it, which lasts
/// across inputs.
const Session = struct {
    server: test_server.Server,
    display_env: display.Environment,
    read_buffer: [display.read_buffer_size]u8,
    write_buffer: [display.write_buffer_size]u8,
    stream_reader: std.Io.net.Stream.Reader,
    stream_writer: std.Io.net.Stream.Writer,
    display_storage: display.Storage,
    connection: display.Connection,
    fuzz: Fuzz,

    /// Connects to the server, once started, and creates the windows.
    fn connect(
        session: *Session,
        err: *display.ConnectError,
        server: Server,
        io: std.Io,
        environ: std.process.Environ,
    ) error{ Error, WriteFailed, ReadFailed, EndOfStream }!void {
        session.display_env = session.server.environment(environ);
        session.stream_reader = display.initReader(&session.read_buffer);
        session.stream_writer = display.initWriter(&session.write_buffer);
        session.connection = try display.connect(
            err,
            &session.display_env,
            io,
            &session.stream_reader,
            &session.stream_writer,
            &session.display_storage,
            .{},
        );
        errdefer session.connection.close();
        session.fuzz = .{
            .server = server,
            .connection = &session.connection,
            .display_env = &session.display_env,
            .io = io,
            .start = .now(io, .awake),
        };
        try session.fuzz.createWindows();
    }
};

const Sessions = struct {
    all: [servers.len]Session = undefined,
    /// From VOW_FUZZ_SERVERS, the servers' names, or every server.
    enabled: [servers.len]Server = undefined,
    enabled_count: usize = 0,
    /// Of the enabled, in order, those whose server is running.
    started_count: usize = 0,
};

test "fuzz" {
    const io = std.testing.io;
    const environ = std.testing.environ;
    deadline.start(.{ .seconds = input_seconds, .on_expire = cleanUp });
    if (environ.getPosix("VOW_FUZZ_SERVERS")) |names| {
        var names_iterator = std.mem.tokenizeScalar(u8, names, ' ');
        while (names_iterator.next()) |name| {
            sessions.enabled[sessions.enabled_count] = std.meta.stringToEnum(Server, name) orelse
                errExit("unknown server '{s}' in VOW_FUZZ_SERVERS", .{name});
            sessions.enabled_count += 1;
        }
        if (sessions.enabled_count == 0) errExit("VOW_FUZZ_SERVERS names no server", .{});
    } else {
        sessions.enabled = servers.*;
        sessions.enabled_count = servers.len;
    }
    validation.start(environ);
    validation_started = true;
    sop_environ = validation.environ(environ);
    for (sessions.enabled[0..sessions.enabled_count]) |server| {
        const session = &sessions.all[@backingInt(server)];
        session.server.start(server.kind(), environ, .{});
        sessions.started_count += 1;
        {
            var err: display.ConnectError = undefined;
            session.connect(&err, server, io, environ) catch |e| switch (e) {
                error.Error => errExit("{t}: {f}", .{ server, err }),
                else => |connection_err| session.fuzz.connectionExit(connection_err),
            };
        }
    }
    deadline.waitFor("the fuzzer's first input");
    try std.testing.fuzz(&sessions, runSession, .{ .corpus = &corpus });
    deadline.waitFor("the servers to stop");
    while (sessions.started_count > 0) {
        sessions.started_count -= 1;
        const session = &sessions.all[@backingInt(sessions.enabled[sessions.started_count])];
        session.connection.close();
        session.server.stop();
    }
    validation_started = false;
    validation.stop();
    deadline.stop();
}

/// Each input picks the server it runs on first.
fn runSession(fuzz_sessions: *Sessions, smith: *std.testing.Smith) anyerror!void {
    deadline.rearm();
    deadline.waitFor("the input's steps, whose last the log shows");
    const server = fuzz_sessions.enabled[smith.index(fuzz_sessions.enabled_count)];
    std.log.info("server {t}", .{server});
    try fuzz_sessions.all[@backingInt(server)].fuzz.run(smith);
    validation.check(&failValidation);
}

var sessions: Sessions = .{};
var validation: test_validation.Validation = undefined;
var validation_started = false;
/// The test's environment, with the validation layer.
var sop_environ: std.process.Environ = undefined;

fn failValidation() noreturn {
    errExit("sop broke Vulkan's rules", .{});
}

/// On a failure: prints the servers' logs, and removes what the test made.
fn cleanUp() void {
    while (sessions.started_count > 0) {
        sessions.started_count -= 1;
        const session = &sessions.all[@backingInt(sessions.enabled[sessions.started_count])];
        session.server.printLog();
        session.server.stop();
    }
    if (validation_started) {
        validation_started = false;
        validation.stop();
    }
}

const corpus = blk: {
    var inputs: [3 * servers.len][]const u8 = undefined;
    for (servers, 0..) |server, index| {
        // start the Gpu, load Vulkan, create the device, attach, resize three
        // times without waiting for the compositor, then wait
        inputs[3 * index] = input(server, &.{
            &.{1},
            &.{2},
            &.{2},
            &.{3},
            &.{ 2, 100, 100 },
            &.{ 2, 200, 150 },
            &.{ 2, 300, 200 },
            &.{0},
        });
        // start the Gpu, load Vulkan, create the device, kill sop, then wait,
        // which recovers
        inputs[3 * index + 1] = input(server, &.{ &.{1}, &.{2}, &.{2}, &.{16}, &.{0} });
        // start the Gpu, load Vulkan, create the device, create an image,
        // draw a clear and a solid triangle, then a clear and 4 rects clipped
        // to 10,5 to 29,19, keep them, clear it, keep it with no passes,
        // destroy it, then wait
        inputs[3 * index + 2] = input(server, &.{
            &.{1},
            &.{2},
            &.{2},
            &.{ 13, 40, 30 },
            &.{ 12, 0, 1, 1, 1, 0, 0, 0 },
            &.{ 12, 0, 1, 1, 1, 0, 3, 4, 1, 10, 5, 20, 15 },
            &.{ 12, 0, 1, 0, 0 },
            &.{ 12, 0, 1, 1, 0 },
            &.{ 12, 0, 0 },
            &.{13},
            &.{0},
        });
    }
    break :blk inputs;
};

/// An input as Smith reads it: its server's index, then each step's index
/// among validChoices and its arguments.
fn input(comptime server: Server, comptime steps: []const []const u64) []const u8 {
    return comptime blk: {
        var size = 8 + 1;
        for (steps) |step| size += 1 + 8 * step.len;
        var bytes: [size]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], @backingInt(server), .little);
        var offset = 8;
        for (steps) |step| {
            bytes[offset] = 0;
            offset += 1;
            for (step) |value| {
                std.mem.writeInt(u64, bytes[offset..][0..8], value, .little);
                offset += 8;
            }
        }
        bytes[offset] = 1;
        const final = bytes;
        break :blk &final;
    };
}

const Choice = union(enum) {
    start_gpu,
    load_vulkan,
    create_device,
    destroy_device,
    restart_sop,
    kill_sop,
    attach: vow.WindowId,
    detach: vow.WindowId,
    resize: vow.WindowId,
    submit: vow.WindowId,
    create_image: vow.ImageId,
    destroy_image: vow.ImageId,
    draw_image: vow.ImageId,
    wait,

    pub fn format(choice: Choice, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (choice) {
            inline else => |id, tag| if (@TypeOf(id) == void) {
                try writer.print("{t}", .{tag});
            } else {
                try writer.print("{t} {t}", .{ tag, id });
            },
        }
    }
};

const Window = struct {
    handle: ?vow.Window = null,
    attached: bool = false,
    in_flight: ?std.Io.Timestamp = null,
    /// The last shm images given to display, for a protocol error's report,
    /// which comes after the steps that follow them.
    given: [4]GivenImages = undefined,
    /// Over the session, each at given[index % given.len].
    given_count: u32 = 0,
};

/// Copied from what display got, which keeps vow's slices until it makes
/// the buffers.
const GivenImages = struct {
    width: u16,
    height: u16,
    size: u32,
    stride: u32,
    offsets: [proto.window_buffer_count]u32,
    /// vow's, as display holds them.
    vow_offsets: []const u32,
    /// display waits to make the buffers until its last ones are deleted.
    deferred: bool,
    /// Fuzz.gpu_starts when given.
    gpu_start: u32,
};

const Image = struct {
    width: u16,
    height: u16,
    /// Of its pixels after its last draw. Null before its first.
    hash: ?u64 = null,
    /// By y * width + x, the pixels that are the background: a pass cleared
    /// them, and every draw since was clipped away from them.
    background: Pixels = .empty,

    const Pixels = std.StaticBitSet(max_image_width * max_image_height);

    /// The pixels a draw within clip can change are no longer known to be
    /// the background.
    fn drawn(image: *Image, clipped: ?vow.Clip) void {
        const clip = clipped orelse {
            image.background = .empty;
            return;
        };
        const right = @min(@as(u32, clip.x) + clip.width, image.width);
        const bottom = @min(@as(u32, clip.y) + clip.height, image.height);
        for (@min(clip.y, bottom)..bottom) |y| {
            const row = y * image.width;
            image.background.setRangeValue(
                .{ .start = row + @min(clip.x, right), .end = row + right },
                false,
            );
        }
    }
};

const Fuzz = struct {
    server: Server,
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    start: std.Io.Timestamp,
    gpu: ?vow.Gpu = null,
    sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined,
    sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined,
    dmabuf_modifiers: [256]u64 = undefined,
    dmabuf_modifier_count: usize = 0,
    dmabuf_main_device: ?u64 = null,
    ready: bool = false,
    vulkan: bool = false,
    device: ?Device = null,
    windows: std.EnumArray(vow.WindowId, Window) = .initFill(.{}),
    images: std.EnumArray(vow.ImageId, ?Image) = .initFill(null),
    /// Since a frame was last shown.
    restarts: u8 = 0,
    /// Whether the fuzz killed sop since the Gpu started, which makes
    /// sop_exited expected.
    killed_sop: bool = false,
    gpu_starts: u32 = 0,

    const Device = struct {
        /// It exports dma-bufs the server can read.
        dmabufs: bool,
    };

    const ConnectionError = error{ WriteFailed, ReadFailed, EndOfStream };
    const Error = ConnectionError || error{Restart};

    fn connectionExit(fuzz: *Fuzz, err: ConnectionError) noreturn {
        switch (err) {
            error.WriteFailed => if (fuzz.connection.writeSawClose())
                fuzz.closedExit()
            else
                errExit("write to display socket failed with {t}", .{fuzz.connection.writeError()}),
            error.ReadFailed => errExit(
                "read from display socket failed with {t}",
                .{fuzz.connection.streamReader().err.?},
            ),
            error.EndOfStream => fuzz.closedExit(),
        }
    }

    /// A display server sends a protocol error before it closes the
    /// connection, which a write can see first.
    fn closedExit(fuzz: *Fuzz) noreturn {
        while (true) {
            fuzz.handleEvents() catch break;
            fuzz.connection.fillMore() catch break;
        }
        errExit("the display server closed the connection", .{});
    }

    fn createWindows(fuzz: *Fuzz) ConnectionError!void {
        deadline.waitFor("the display server's windows");
        while (!fuzz.ready) try fuzz.pumpWithoutGpu(-1);
        for (window_ids) |id| {
            try fuzz.connection.writeCreateWindow(id, .{ .width = 320, .height = 240 });
            try fuzz.connection.writeShowWindow(id);
        }
        while (for (window_ids) |id| {
            if (fuzz.windows.get(id).handle == null) break true;
        } else false) try fuzz.pumpWithoutGpu(-1);
    }

    fn pumpWithoutGpu(fuzz: *Fuzz, timeout_ms: i32) ConnectionError!void {
        fuzz.pump(timeout_ms) catch |err| switch (err) {
            // with no sop, nothing can fail it
            error.Restart => unreachable,
            else => |e| return e,
        };
    }

    fn run(fuzz: *Fuzz, smith: *std.testing.Smith) anyerror!void {
        fuzz.steps(smith) catch |err| fuzz.connectionExit(err);
    }

    fn steps(fuzz: *Fuzz, smith: *std.testing.Smith) ConnectionError!void {
        const fds = countFds(fuzz.io);
        fuzz.restarts = 0;
        var step: u32 = 0;
        while (!smith.eos()) : (step += 1) {
            var choices: [4 + 3 * window_ids.len + 2 * image_ids.len]Choice = undefined;
            const valid = fuzz.validChoices(&choices);
            const choice = valid[smith.index(valid.len)];
            std.log.info("step {d}: {f}", .{ step, choice });
            fuzz.do(smith, choice) catch |err| try fuzz.recoverFrom(err);
            fuzz.pump(0) catch |err| try fuzz.recoverFrom(err);
        }
        while (true) {
            fuzz.windDown() catch |err| {
                try fuzz.recoverFrom(err);
                continue;
            };
            break;
        }
        // not on an error, whose report it would hide
        const fds_after = countFds(fuzz.io);
        if (fds_after != fds) errExit(
            "the input left the app with {d} fds, from {d}",
            .{ fds_after, fds },
        );
    }

    /// Recovered means a new sop with the windows attached again, and a
    /// frame shown.
    fn recoverFrom(fuzz: *Fuzz, err: Error) ConnectionError!void {
        switch (err) {
            error.Restart => {},
            else => |e| return e,
        }
        var windows: std.EnumSet(vow.WindowId) = .empty;
        for (window_ids) |id| if (fuzz.windows.get(id).attached) windows.insert(id);
        if (windows.count() == 0) windows.insert(.w0);
        while (true) {
            fuzz.stopGpu();
            fuzz.restore(windows) catch |restore_err| switch (restore_err) {
                error.Restart => continue,
                else => |e| return e,
            };
            return;
        }
    }

    fn restore(fuzz: *Fuzz, windows: std.EnumSet(vow.WindowId)) Error!void {
        fuzz.startGpu();
        try fuzz.loadVulkan();
        try fuzz.createDevice();
        var attaching = windows.iterator();
        while (attaching.next()) |id| try fuzz.attach(id);
        var first = windows.iterator();
        const id = first.next().?;
        const start: std.Io.Timestamp = .now(fuzz.io, .awake);
        while (!fuzz.gpu.?.windowReady(id)) {
            try fuzz.pump(20);
            if (start.durationTo(.now(fuzz.io, .awake)).nanoseconds > frame_timeout_ns) {
                errExit("window {t} wasn't ready to draw into after restarting sop", .{id});
            }
        }
        const frame = fuzz.gpu.?.beginFrame(id);
        frame.pass(.{ .clear = background });
        try fuzz.send(id);
        while (fuzz.windows.get(id).in_flight != null) try fuzz.pump(20);
        std.log.info("recovered", .{});
    }

    /// Restarts sop, up to max_restarts in a row, or exits with the error.
    fn fail(fuzz: *Fuzz, recoverable: bool, comptime E: type, err: *const E) error{Restart} {
        if (!recoverable) errExit("vow error: {f}", .{err});
        if (err.message == .sop_exited and !fuzz.killed_sop) {
            errExit("vow error: {f}, though the fuzz didn't kill sop", .{err});
        }
        if (fuzz.restarts == max_restarts) errExit(
            "vow error: {f}, after restarting sop {d} times in a row",
            .{ err, max_restarts },
        );
        fuzz.restarts += 1;
        if (fuzz.killed_sop) {
            std.log.info("vow error: {f}, restarting sop", .{err});
        } else std.log.warn("vow error: {f}, restarting sop", .{err});
        return error.Restart;
    }

    fn anyInFlight(fuzz: *const Fuzz) bool {
        for (window_ids) |id| if (fuzz.windows.get(id).in_flight != null) return true;
        return false;
    }

    fn anyAttached(fuzz: *const Fuzz) bool {
        for (window_ids) |id| if (fuzz.windows.get(id).attached) return true;
        return false;
    }

    fn anyImage(fuzz: *const Fuzz) bool {
        for (image_ids) |id| if (fuzz.images.get(id) != null) return true;
        return false;
    }

    fn validChoices(fuzz: *Fuzz, choices: []Choice) []const Choice {
        var count: usize = 0;
        choices[count] = .wait;
        count += 1;
        if (fuzz.gpu == null) {
            choices[count] = .start_gpu;
            return choices[0 .. count + 1];
        }
        fuzz.gpuChoices(choices, &count);
        choices[count] = .kill_sop;
        return choices[0 .. count + 1];
    }

    fn gpuChoices(fuzz: *Fuzz, choices: []Choice, count: *usize) void {
        // each restart with a frame in flight forgets its feedback, which
        // kill_sop's restarts do, counted towards max_restarts
        if (!fuzz.anyInFlight()) {
            choices[count.*] = .restart_sop;
            count.* += 1;
        }
        if (!fuzz.vulkan) {
            choices[count.*] = .load_vulkan;
            count.* += 1;
            return;
        }
        if (fuzz.device == null) {
            choices[count.*] = .create_device;
            count.* += 1;
            return;
        }
        if (!fuzz.anyAttached() and !fuzz.anyImage()) {
            choices[count.*] = .destroy_device;
            count.* += 1;
        }
        for (window_ids) |id| {
            const window = fuzz.windows.get(id);
            if (!window.attached) {
                choices[count.*] = .{ .attach = id };
                count.* += 1;
                continue;
            }
            choices[count.*] = .{ .resize = id };
            count.* += 1;
            if (window.in_flight == null) {
                choices[count.*] = .{ .detach = id };
                count.* += 1;
                if (fuzz.gpu.?.windowReady(id)) {
                    choices[count.*] = .{ .submit = id };
                    count.* += 1;
                }
            }
        }
        for (image_ids) |id| {
            if (fuzz.images.get(id) == null) {
                choices[count.*] = .{ .create_image = id };
                count.* += 1;
                continue;
            }
            choices[count.*] = .{ .draw_image = id };
            count.* += 1;
            choices[count.*] = .{ .destroy_image = id };
            count.* += 1;
        }
    }

    fn do(fuzz: *Fuzz, smith: *std.testing.Smith, choice: Choice) Error!void {
        switch (choice) {
            .wait => try fuzz.pump(20),
            .start_gpu => fuzz.startGpu(),
            .restart_sop => {
                fuzz.stopGpu();
                fuzz.startGpu();
            },
            // the next request to it fails with sop_exited, and recovers
            .kill_sop => {
                switch (linux.kill(fuzz.gpu.?.impl.sop_pid, .KILL)) {
                    .SUCCESS => {},
                    else => |e| errExit("kill failed, errno {d}", .{@backingInt(e)}),
                }
                fuzz.killed_sop = true;
            },
            .load_vulkan => try fuzz.loadVulkan(),
            .create_device => try fuzz.createDevice(),
            .destroy_device => try fuzz.destroyDevice(),
            .attach => |id| try fuzz.attach(id),
            .detach => |id| try fuzz.detach(id),
            .resize => |id| {
                const width = smith.valueRangeAtMost(u16, 64, 830);
                const height = smith.valueRangeAtMost(u16, 64, 574);
                std.log.info("  to {d}x{d}", .{ width, height });
                {
                    var err: vow.ResizeWindowError = undefined;
                    fuzz.gpu.?.resizeWindow(&err, id, width, height, .{}, .default) catch
                        return fuzz.fail(err.kind == .sop_exited, vow.ResizeWindowError, &err);
                }
                try fuzz.giveWindowImages(id);
            },
            .submit => |id| try fuzz.submit(smith, id),
            .create_image => |id| {
                const width = smith.valueRangeAtMost(u16, 1, max_image_width);
                const height = smith.valueRangeAtMost(u16, 1, max_image_height);
                std.log.info("  at {d}x{d}", .{ width, height });
                {
                    var err: vow.CreateImageError = undefined;
                    fuzz.gpu.?.createImage(&err, id, width, height, .default) catch
                        return fuzz.fail(err.kind == .sop_exited, vow.CreateImageError, &err);
                }
                fuzz.images.set(id, .{ .width = width, .height = height });
            },
            .destroy_image => |id| try fuzz.destroyImage(id),
            .draw_image => |id| try fuzz.drawImage(smith, id),
        }
    }

    fn loadVulkan(fuzz: *Fuzz) error{Restart}!void {
        {
            var err: vow.LoadVulkanError = undefined;
            fuzz.gpu.?.loadVulkan(&err, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.LoadVulkanError, &err);
        }
        fuzz.vulkan = true;
    }

    fn attach(fuzz: *Fuzz, id: vow.WindowId) error{ WriteFailed, Restart }!void {
        const window = fuzz.windows.getPtr(id);
        {
            var err: vow.AttachWindowError = undefined;
            fuzz.gpu.?.attachWindow(&err, id, window.handle.?, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.AttachWindowError, &err);
        }
        window.attached = true;
        const expected: vow.Presenting = if (fuzz.device.?.dmabufs)
            fuzz.server.presenting()
        else
            .shm;
        const presenting = fuzz.gpu.?.presenting(id);
        if (presenting != expected) errExit(
            "{t}: window {t} presents through {t}, not {t}",
            .{ fuzz.server, id, presenting, expected },
        );
        try fuzz.giveWindowImages(id);
    }

    fn detach(fuzz: *Fuzz, id: vow.WindowId) error{Restart}!void {
        {
            var err: vow.DetachWindowError = undefined;
            fuzz.gpu.?.detachWindow(&err, id, .{}, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.DetachWindowError, &err);
        }
        fuzz.forgetRenderer(id);
        fuzz.windows.getPtr(id).attached = false;
    }

    fn destroyImage(fuzz: *Fuzz, id: vow.ImageId) error{Restart}!void {
        fuzz.images.set(id, null);
        {
            var err: vow.DestroyImageError = undefined;
            fuzz.gpu.?.destroyImage(&err, id, .{}, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.DestroyImageError, &err);
        }
    }

    /// Checks that a frame that cleared and drew nothing kept the pixels,
    /// and that pixels a clear left and draws were clipped away from are the
    /// background.
    fn drawImage(fuzz: *Fuzz, smith: *std.testing.Smith, id: vow.ImageId) Error!void {
        const image = &fuzz.images.getPtr(id).*.?;
        const gpu = &fuzz.gpu.?;
        const frame = gpu.beginImageFrame(id);
        const changed = fillFrame(smith, gpu, &frame, fuzz.seconds(), image);
        {
            var err: vow.DrawImageError = undefined;
            gpu.drawImage(&err, id, .{}, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.DrawImageError, &err);
        }
        const start: std.Io.Timestamp = .now(fuzz.io, .awake);
        while (!gpu.imageDrawn(id)) {
            if (gpu.imageFailure(id)) |*failure| {
                return fuzz.fail(failure.kind == .device_lost, vow.FrameError, failure);
            }
            if (start.durationTo(.now(fuzz.io, .awake)).nanoseconds > frame_timeout_ns) {
                printSopWaits(&fuzz.gpu.?, fuzz.io);
                errExit("image {t} was never drawn", .{id});
            }
            try fuzz.pump(20);
        }
        const pixels = gpu.imagePixels(id);
        for (0..pixels.len / 4) |index| {
            if (!image.background.isSet(index)) continue;
            const pixel = pixels[index * 4 ..][0..4];
            if (!std.mem.eql(u8, pixel, &background_pixel)) errExit(
                "image {t}'s pixel at {d},{d} is BGRA {any}, not the background it was cleared to",
                .{ id, index % image.width, index / image.width, pixel.* },
            );
        }
        const hash = std.hash.Wyhash.hash(0, pixels);
        if (!changed) if (image.hash) |last| if (hash != last) errExit(
            "image {t}'s pixels changed in a frame that clears and draws nothing",
            .{id},
        );
        image.hash = hash;
    }

    fn destroyDevice(fuzz: *Fuzz) error{Restart}!void {
        {
            var err: vow.DestroyDeviceError = undefined;
            fuzz.gpu.?.destroyDevice(&err, .default) catch return fuzz.fail(
                err.kind == .sop_exited or err.kind == .timed_out,
                vow.DestroyDeviceError,
                &err,
            );
        }
        fuzz.device = null;
    }

    fn forgetRenderer(fuzz: *Fuzz, id: vow.WindowId) void {
        fuzz.connection.forgetRenderer(id) catch |e| switch (e) {
            // the compositor answers them in commit order, by a shown frame,
            // which resets restarts
            error.ForgottenFeedbacksFull => errExit(
                "the compositor didn't answer window {t}'s last {d} frames' feedbacks",
                .{ id, display.max_forgotten_feedbacks },
            ),
        };
    }

    fn stopGpu(fuzz: *Fuzz) void {
        if (fuzz.killed_sop and fuzz.gpu.?.impl.sop_state != .exited) fuzz.awaitKilledSop();
        for (window_ids) |id| fuzz.forgetRenderer(id);
        fuzz.gpu.?.deinit(.default);
        fuzz.gpu = null;
        fuzz.vulkan = false;
        fuzz.device = null;
        for (window_ids) |id| {
            const window = fuzz.windows.getPtr(id);
            window.attached = false;
            window.in_flight = null;
        }
        fuzz.images = .initFill(null);
    }

    fn submit(fuzz: *Fuzz, smith: *std.testing.Smith, id: vow.WindowId) Error!void {
        const gpu = &fuzz.gpu.?;
        const frame = gpu.beginFrame(id);
        _ = fillFrame(smith, gpu, &frame, fuzz.seconds(), null);
        try fuzz.send(id);
    }

    /// Since the session started.
    fn seconds(fuzz: *const Fuzz) f32 {
        const now: std.Io.Timestamp = .now(fuzz.io, .awake);
        return @as(f32, @floatFromInt(fuzz.start.durationTo(now).nanoseconds)) /
            std.time.ns_per_s;
    }

    fn send(fuzz: *Fuzz, id: vow.WindowId) error{WriteFailed}!void {
        // Wayland: the presentation feedback request has to reach the
        // compositor before sop's commit, so it's written and flushed first
        try fuzz.connection.writePresentationFeedback(id);
        try fuzz.connection.flush();
        fuzz.gpu.?.submit(id, .{});
        fuzz.windows.getPtr(id).in_flight = .now(fuzz.io, .awake);
    }

    fn windDown(fuzz: *Fuzz) Error!void {
        while (fuzz.anyInFlight()) try fuzz.pump(20);
        if (fuzz.gpu == null) return;
        for (window_ids) |id| if (fuzz.windows.get(id).attached) try fuzz.detach(id);
        for (image_ids) |id| if (fuzz.images.get(id) != null) try fuzz.destroyImage(id);
        if (fuzz.device != null) try fuzz.destroyDevice();
        fuzz.stopGpu();
    }

    /// Has vow report the sop the fuzz killed, which deinit would otherwise
    /// find dead and log as an error.
    fn awaitKilledSop(fuzz: *Fuzz) void {
        const gpu = &fuzz.gpu.?;
        const limit_ms = 5000;
        while (true) {
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            switch (std.os.linux.errno(std.os.linux.poll(&fds, fds.len, limit_ms))) {
                .SUCCESS => {},
                .INTR => continue,
                else => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
            }
            if (fds[0].revents == 0) {
                errExit("vow's fd wasn't readable {d} ms after the fuzz killed sop", .{limit_ms});
            }
            var err: vow.DispatchError = undefined;
            gpu.dispatch(&err) catch {
                if (err.kind != .sop_exited) errExit("vow error: {f}", .{err});
                std.log.info("vow error: {f}, stopping sop", .{err});
                return;
            };
        }
    }

    fn pump(fuzz: *Fuzz, timeout_ms: i32) Error!void {
        try fuzz.handleEvents();
        try fuzz.connection.flush();
        var fds = [_]std.os.linux.pollfd{
            .{
                .fd = fuzz.connection.socket().handle,
                .events = std.os.linux.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = if (fuzz.gpu) |*gpu| gpu.fd() else -1,
                .events = std.os.linux.POLL.IN,
                .revents = 0,
            },
        };
        switch (std.os.linux.errno(std.os.linux.poll(&fds, fds.len, timeout_ms))) {
            .SUCCESS => {},
            .INTR => return,
            else => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        if (fds[1].revents != 0) {
            var err: vow.DispatchError = undefined;
            fuzz.gpu.?.dispatch(&err) catch
                return fuzz.fail(err.kind == .sop_exited, vow.DispatchError, &err);
        }
        if (fds[0].revents != 0) try fuzz.connection.fillMore();
        try fuzz.handleEvents();
        const now: std.Io.Timestamp = .now(fuzz.io, .awake);
        for (window_ids) |id| {
            if (fuzz.gpu) |*gpu| if (gpu.frameFailure(id)) |*failure| {
                return fuzz.fail(failure.kind == .device_lost, vow.FrameError, failure);
            };
            if (fuzz.windows.get(id).in_flight) |submitted| {
                if (submitted.durationTo(now).nanoseconds > frame_timeout_ns) {
                    if (!fuzz.gpu.?.frameRendered(id)) {
                        printSopWaits(&fuzz.gpu.?, fuzz.io);
                        errExit("window {t}'s frame was never rendered", .{id});
                    }
                    errExit("window {t}'s frame was rendered but never shown", .{id});
                }
            }
        }
    }

    fn handleEvents(fuzz: *Fuzz) Error!void {
        while (true) {
            const event = blk: {
                var err: display.EventError = undefined;
                break :blk fuzz.connection.handleBufferedEvents(&err) catch {
                    fuzz.logGivenImages();
                    errExit("display error: {f}", .{err});
                };
            } orelse return;
            switch (event) {
                .dmabuf_modifier => |modifier| {
                    if (fuzz.dmabuf_modifier_count == fuzz.dmabuf_modifiers.len) {
                        errExit("more than {d} dma-buf modifiers", .{fuzz.dmabuf_modifiers.len});
                    }
                    fuzz.dmabuf_modifiers[fuzz.dmabuf_modifier_count] = modifier;
                    fuzz.dmabuf_modifier_count += 1;
                },
                .dmabuf_main_device => |device| fuzz.dmabuf_main_device = device,
                // its devices don't ask for it
                .explicit_sync => {},
                .ready => fuzz.ready = true,
                .created => |*created| fuzz.windows.getPtr(created.window).handle = .{
                    .width = created.size.width,
                    .height = created.size.height,
                    .handle = switch (created.handle) {
                        .x11 => |handle| .{ .x11 = handle },
                        .wayland => |surface| .{ .wayland = surface },
                    },
                },
                .close => errExit("a window closed before the test was done", .{}),
                // display's config doesn't ask for pointer events, and the test
                // sends no X11 requests or presents of its own
                .pointer, .x11_reply, .x11_pixmap_idle => unreachable,
                .destroyed => errExit("another X11 client destroyed a window", .{}),
                .x11_error => |*e| errExit("X11 error: {f}", .{e}),
                .resize => {},
                .shown => |id| {
                    const window = fuzz.windows.getPtr(id);
                    // an earlier sop's frame's, which the display module drops
                    if (window.in_flight == null) errExit(
                        "window {t} reported a frame shown with none in flight",
                        .{id},
                    );
                    fuzz.restarts = 0;
                    fuzz.gpu.?.frameShown(id);
                    window.in_flight = null;
                },
                .buffer_released => |*released| if (fuzz.windows.get(released.window).attached) {
                    fuzz.gpu.?.releaseWindowBuffer(released.window, released.index);
                },
                .window_buffers => |*new| {
                    var err: vow.SetWindowBuffersError = undefined;
                    fuzz.gpu.?.setWindowBuffers(&err, new.window, .{ .ids = new.buffers.ids, .explicit_sync = null }, .default) catch
                        return fuzz.fail(
                            err.kind == .sop_exited,
                            vow.SetWindowBuffersError,
                            &err,
                        );
                },
                .window_buffers_refused => |id| {
                    fuzz.logGivenImages();
                    errExit("the compositor refused window {t}'s dma-bufs", .{id});
                },
            }
        }
    }

    fn logGivenImages(fuzz: *const Fuzz) void {
        for (window_ids) |id| {
            const window = fuzz.windows.getPtrConst(id);
            const first = window.given_count -| window.given.len;
            for (first..window.given_count) |index| {
                const given = &window.given[index % window.given.len];
                const count = given.vow_offsets.len;
                std.log.err(
                    "window {t} gave display {d}x{d} shm images{s} in sop start {d} of {d}: " ++
                        "pool size {d}, stride {d}, offsets {any}, vow's offsets now {any}",
                    .{
                        id,
                        given.width,
                        given.height,
                        if (given.deferred) ", which it deferred," else "",
                        given.gpu_start,
                        fuzz.gpu_starts,
                        given.size,
                        given.stride,
                        given.offsets[0..count],
                        given.vow_offsets,
                    },
                );
            }
        }
    }

    fn startGpu(fuzz: *Fuzz) void {
        fuzz.killed_sop = false;
        fuzz.gpu_starts += 1;
        var err: vow.InitError = undefined;
        fuzz.gpu = vow.Gpu.init(&err, .{
            .environ = sop_environ,
            .display = switch (fuzz.connection.*) {
                .x11 => |*x11| .{ .x11 = renderer: {
                    const shm = x11.shm orelse errExit("the X server has no MIT-SHM 1.2", .{});
                    const present = x11.present orelse
                        errExit("the X server has no Present extension", .{});
                    const renderer = connected: {
                        var connect_err: display.ConnectError = undefined;
                        break :connected x11.connectRenderer(
                            &connect_err,
                            &fuzz.display_env.x11,
                        ) catch errExit("display error: {f}", .{connect_err});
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
                    .socket = fuzz.connection.socket().handle,
                    .main_device = fuzz.dmabuf_main_device,
                } },
            },
            .sop_stderr = .inherit,
            .sop_log_level = .info,
            .sop_read_buffer = &fuzz.sop_read_buffer,
            .sop_write_buffer = &fuzz.sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    }

    /// Into every module's small buffer, for its rects draws, after each
    /// createDevice, which starts the buffers over.
    fn writeRects(fuzz: *Fuzz) void {
        inline for (comptime std.meta.tags(std.meta.Tag(vow.BufferId))) |module| {
            const small = fuzz.gpu.?.buffer(@unionInit(vow.BufferId, @tagName(module), .small));
            if (small.len < @sizeOf(@TypeOf(rects))) @compileError("small has no room for rects");
            @memcpy(small[0..@sizeOf(@TypeOf(rects))], std.mem.asBytes(&rects));
        }
    }

    fn createDevice(fuzz: *Fuzz) error{Restart}!void {
        const gpu = &fuzz.gpu.?;
        const device_count = blk: {
            var err: vow.AllocDeviceListError = undefined;
            break :blk gpu.allocDeviceList(&err, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.AllocDeviceListError, &err);
        };
        var best: ?struct { index: u32, rank: u2, dmabufs: bool } = null;
        for (0..device_count) |index| {
            const device = blk: {
                var err: vow.ReadDeviceError = undefined;
                break :blk gpu.readDevice(&err, .default) catch
                    return fuzz.fail(err.kind == .sop_exited, vow.ReadDeviceError, &err);
            };
            if (device.missing != .nothing) continue;
            const rank: u2 = switch (device.type) {
                .discrete_gpu => 3,
                .integrated_gpu => 2,
                else => 1,
            };
            if (best == null or rank > best.?.rank) {
                best = .{
                    .index = @intCast(index),
                    .rank = rank,
                    .dmabufs = device.flags.dma_buf and device.flags.display,
                };
            }
        }
        const picked = best orelse errExit("vow found no GPU it can use", .{});
        {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(
                &err,
                picked.index,
                fuzz.dmabuf_modifiers[0..fuzz.dmabuf_modifier_count],
                .{},
                .default,
            ) catch return fuzz.fail(
                err.kind == .sop_exited or err.kind == .device_lost or err.kind == .timed_out,
                vow.CreateDeviceError,
                &err,
            );
        }
        fuzz.writeRects();
        {
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.DeallocDeviceListError, &err);
        }
        fuzz.device = .{ .dmabufs = picked.dmabufs };
    }

    fn giveWindowImages(fuzz: *Fuzz, id: vow.WindowId) error{ WriteFailed, Restart }!void {
        const new_images = blk: {
            var err: vow.NewWindowImagesError = undefined;
            break :blk fuzz.gpu.?.newWindowImages(&err, id, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.NewWindowImagesError, &err);
        };
        const images = new_images orelse return;
        const window = fuzz.windows.getPtr(id);
        const given: ?*GivenImages = switch (images.memory) {
            .shm => |shm| given: {
                const given = &window.given[window.given_count % window.given.len];
                window.given_count += 1;
                given.* = .{
                    .width = images.width,
                    .height = images.height,
                    .size = shm.size,
                    .stride = shm.stride,
                    .offsets = undefined,
                    .vow_offsets = shm.offsets,
                    .deferred = true,
                    .gpu_start = fuzz.gpu_starts,
                };
                @memcpy(given.offsets[0..shm.offsets.len], shm.offsets);
                break :given given;
            },
            .dmabuf => null,
        };
        const buffers = try fuzz.connection.writeWindowBuffers(id, .{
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
        if (given) |shm_given| shm_given.deferred = false;
        {
            var err: vow.SetWindowBuffersError = undefined;
            fuzz.gpu.?.setWindowBuffers(&err, id, .{ .ids = buffers.ids, .explicit_sync = null }, .default) catch
                return fuzz.fail(err.kind == .sop_exited, vow.SetWindowBuffersError, &err);
        }
    }
};

/// The clips fillFrame made, as it can't read them back from the frame.
const Clips = struct {
    items: [limits.max_clips]vow.Clip = undefined,
    count: u32 = 0,
};

/// A window's or an image's. Returns whether a pass clears or a draw runs,
/// and with image, marks the pixels that are left the background.
fn fillFrame(
    smith: *std.testing.Smith,
    gpu: *vow.Gpu,
    frame: *const vow.Frame,
    angle: f32,
    image: ?*Image,
) bool {
    var changed = false;
    var clips: Clips = .{};
    const upload_count = smith.valueRangeAtMost(u32, 0, limits.max_uploads);
    for (0..upload_count) |_| frame.upload(randomUpload(smith));
    const pass_count = smith.valueRangeAtMost(u32, 0, limits.max_passes);
    var draw_total: u32 = 0;
    for (0..pass_count) |_| {
        const clear = smith.value(bool);
        frame.pass(if (clear) .{ .clear = background } else .load);
        if (clear) {
            changed = true;
            if (image) |i| i.background = .full;
        }
        const draw_count = smith.valueRangeAtMost(u32, 0, limits.max_draws - draw_total);
        draw_total += draw_count;
        for (0..draw_count) |_| {
            const clip = randomClip(smith, frame, &clips);
            randomDraw(smith, gpu, frame, angle, clip);
            changed = true;
            if (image) |i| i.drawn(if (clip == .none) null else clips.items[@backingInt(clip)]);
        }
    }
    return changed;
}

fn randomUpload(smith: *std.testing.Smith) vow.Upload {
    const texture = smith.value(vow.TextureId);
    const config = textureConfig(texture);
    const texel_size = config.format.texelSize();
    const texture_size = @as(u32, config.width) * config.height * texel_size;
    var buffers: [buffer_ids.len]vow.BufferId = undefined;
    var count: usize = 0;
    for (buffer_ids) |buffer| {
        if (bufferSize(buffer) < texture_size) continue;
        buffers[count] = buffer;
        count += 1;
    }
    const buffer = buffers[smith.index(count)];
    return .{
        .buffer = buffer,
        .offset = texel_size *
            smith.valueRangeAtMost(u32, 0, (bufferSize(buffer) - texture_size) / texel_size),
        .texture = texture,
    };
}

fn randomDraw(
    smith: *std.testing.Smith,
    gpu: *vow.Gpu,
    frame: *const vow.Frame,
    angle: f32,
    clip: vow.Clip.Index,
) void {
    const positions = rotate(triangle, angle);
    switch (smith.value(std.meta.Tag(vow.PipelineId))) {
        inline else => |module| {
            const Pipeline = @FieldType(vow.PipelineId, @tagName(module));
            switch (smith.value(Pipeline)) {
                inline else => |pipeline| {
                    const id = @unionInit(vow.PipelineId, @tagName(module), pipeline);
                    frame.draw(id, switch (pipeline) {
                        .solid => .{
                            .push = .{ .colors = colors, .positions = positions },
                            .vertex_count = 3,
                            .clip = clip,
                        },
                        .blended => .{
                            .push = .{ .colors = translucent_colors, .positions = positions },
                            .vertex_count = 3,
                            .clip = clip,
                        },
                        .textured => .{
                            .push = .{
                                .positions = positions,
                                .texture = vow.textureIndex(smith.value(vow.TextureId)),
                                .sampler = vow.samplerIndex(smith.value(vow.SamplerId)),
                            },
                            .vertex_count = 3,
                            .clip = clip,
                        },
                        .rects => .{
                            .push = .{ .rects = gpu.bufferAddress(
                                @unionInit(vow.BufferId, @tagName(module), .small),
                            ) },
                            .vertex_count = 6,
                            .instance_count = smith.valueRangeAtMost(u32, 0, rects.len),
                            .clip = clip,
                        },
                    });
                },
            }
        },
    }
}

/// Null, or any rect, including empty ones and ones past the window's or
/// image's edges.
fn randomClip(smith: *std.testing.Smith, frame: *const vow.Frame, clips: *Clips) vow.Clip.Index {
    if (clips.count != 0 and smith.value(bool)) {
        return @fromBackingInt(@intCast(smith.index(clips.count)));
    }
    if (clips.count == clips.items.len or !smith.value(bool)) return .none;
    const clip: vow.Clip = .{
        .x = smith.valueRangeAtMost(u16, 0, 1000),
        .y = smith.valueRangeAtMost(u16, 0, 700),
        .width = smith.valueRangeAtMost(u16, 0, 1000),
        .height = smith.valueRangeAtMost(u16, 0, 700),
    };
    clips.items[clips.count] = clip;
    clips.count += 1;
    return frame.clip(clip);
}

const buffer_ids = blk: {
    var ids: []const vow.BufferId = &.{};
    for (std.meta.tags(std.meta.Tag(vow.BufferId))) |module| {
        for (std.meta.tags(@FieldType(vow.BufferId, @tagName(module)))) |slot| {
            ids = ids ++ .{@unionInit(vow.BufferId, @tagName(module), slot)};
        }
    }
    break :blk ids[0..ids.len].*;
};

fn textureConfig(id: vow.TextureId) vow_config.TextureConfig {
    switch (id) {
        inline else => |slot| switch (slot) {
            inline else => |s| {
                return comptime fuzz_module.textures[@backingInt(s)];
            },
        },
    }
}

fn bufferSize(id: vow.BufferId) u32 {
    switch (id) {
        inline else => |slot| switch (slot) {
            inline else => |s| {
                return comptime fuzz_module.buffers[@backingInt(s)].size;
            },
        },
    }
}

fn countFds(io: std.Io) u32 {
    var dir = std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true }) catch |e|
        errExit("opening /proc/self/fd failed with {t}", .{e});
    defer dir.close(io);
    var count: u32 = 0;
    var entries = dir.iterate();
    while (entries.next(io) catch |e| errExit("reading /proc/self/fd failed with {t}", .{e})) |_| {
        count += 1;
    }
    return count;
}

fn unorm(value: f32) u8 {
    return @intFromFloat(@round(value * 255));
}

fn rotate(points: [3][2]f32, angle: f32) [3][2]f32 {
    const cos = @cos(angle);
    const sin = @sin(angle);
    var rotated: [3][2]f32 = undefined;
    for (points, &rotated) |p, *r| r.* = .{ cos * p[0] - sin * p[1], sin * p[0] + cos * p[1] };
    return rotated;
}

/// Where each of sop's threads waits, for a draw that never finished: its
/// kernel wait channel, and its syscall, whose last two numbers are its stack
/// pointer and pc, which a parent may read. Then sop's anonymous-inode fds, in
/// which an open sync_file is work still on the GPU.
fn printSopWaits(gpu: *const vow.Gpu, io: std.Io) void {
    var path_buffer: [64]u8 = undefined;
    var file_buffer: [256]u8 = undefined;
    const task_path = std.fmt.bufPrint(
        &path_buffer,
        "/proc/{d}/task",
        .{gpu.impl.sop_pid},
    ) catch unreachable;
    var task_dir = std.Io.Dir.cwd().openDir(io, task_path, .{ .iterate = true }) catch |e|
        errExit("opening {s} failed with {t}", .{ task_path, e });
    defer task_dir.close(io);
    var tasks = task_dir.iterate();
    while (true) {
        const task = tasks.next(io) catch |e|
            errExit("reading {s} failed with {t}", .{ task_path, e }) orelse break;
        const names = [_][]const u8{ "comm", "wchan", "syscall" };
        var fields: [names.len][]const u8 = undefined;
        var buffers: [names.len][256]u8 = undefined;
        for (&fields, &buffers, names) |*field, *buffer, name| {
            var name_buffer: [64]u8 = undefined;
            const file = std.fmt.bufPrint(&name_buffer, "{s}/{s}", .{ task.name, name }) catch
                unreachable;
            field.* = std.mem.trimEnd(u8, task_dir.readFile(io, file, buffer) catch |e|
                errExit("reading {s}/{s} failed with {t}", .{ task_path, file, e }), "\n");
        }
        std.log.err("sop thread {s} ({s}): wchan {s}, syscall {s}", .{
            fields[0],
            task.name,
            fields[1],
            fields[2],
        });
    }

    const fd_path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/fd", .{
        gpu.impl.sop_pid,
    }) catch unreachable;
    var fd_dir = std.Io.Dir.cwd().openDir(io, fd_path, .{ .iterate = true }) catch |e|
        errExit("opening {s} failed with {t}", .{ fd_path, e });
    defer fd_dir.close(io);
    var fds = fd_dir.iterate();
    while (true) {
        const fd = fds.next(io) catch |e|
            errExit("reading {s} failed with {t}", .{ fd_path, e }) orelse break;
        const size = fd_dir.readLink(io, fd.name, &file_buffer) catch |e|
            errExit("reading the link {s}/{s} failed with {t}", .{ fd_path, fd.name, e });
        const target = file_buffer[0..size];
        if (std.mem.startsWith(u8, target, "anon_inode:")) {
            std.log.err("sop fd {s}: {s}", .{ fd.name, target });
        }
    }
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &cleanUp);
}

const std = @import("std");
const display = @import("display").configure(.{ .WindowId = vow.WindowId });
const linux = @import("linux");
const proto = @import("proto");
const test_server = @import("server");
const test_validation = @import("validation");
const vow_config = @import("vow_config");
const deadline = @import("deadline");
