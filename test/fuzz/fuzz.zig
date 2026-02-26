const background = [4]f32{ 0.2, 0.2, 0.2, 1 };
const triangle = [3][2]f32{ .{ -0.5, 0.5 }, .{ 0.5, 0.5 }, .{ 0, -0.5 } };
const colors = [3][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } };
const translucent_colors = [3][4]f32{ .{ 1, 1, 0, 0.5 }, .{ 0, 1, 1, 0.5 }, .{ 1, 0, 1, 0.5 } };
/// What every module's small buffer starts with, for its rects draws.
const rects = [vow.config.max_rects]vow.config.Rect{
    .{ .min = .{ -0.9, -0.9 }, .max = .{ -0.1, -0.1 }, .color = colors[0] },
    .{ .min = .{ 0.1, -0.9 }, .max = .{ 0.9, -0.1 }, .color = colors[1] },
    .{ .min = .{ -0.9, 0.1 }, .max = .{ -0.1, 0.9 }, .color = colors[2] },
    .{ .min = .{ -0.5, -0.5 }, .max = .{ 0.5, 0.5 }, .color = translucent_colors[0] },
};
const frame_timeout_ns = 3 * std.time.ns_per_s;

/// A new sop fixes sop exiting and a lost device, but one that keeps
/// failing would restart forever.
const max_restarts = 3;

const WindowId = vow.config.WindowId;
const window_ids = std.enums.values(WindowId);
const ImageId = vow.config.ImageId;
const image_ids = std.enums.values(ImageId);
const max_image_width = 160;
const max_image_height = 120;

/// background as an image's BGRA pixels.
const background_pixel = [4]u8{
    unorm(background[2]),
    unorm(background[1]),
    unorm(background[0]),
    unorm(background[3]),
};

/// The display servers the fuzz script starts, each at the address in its
/// environment variable: an X display, or a Wayland socket in XDG_RUNTIME_DIR.
const Server = enum {
    x11_shm,
    x11_dmabuf,
    wayland_shm,
    wayland_dmabuf,

    fn variable(server: Server) [:0]const u8 {
        return switch (server) {
            .x11_shm => "VOW_FUZZ_X11_SHM",
            .x11_dmabuf => "VOW_FUZZ_X11_DMABUF",
            .wayland_shm => "VOW_FUZZ_WAYLAND_SHM",
            .wayland_dmabuf => "VOW_FUZZ_WAYLAND_DMABUF",
        };
    }

    /// The path the server is there to fuzz.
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
    display_env: display.Environment,
    read_buffer: [display.read_buffer_size]u8,
    write_buffer: [display.write_buffer_size]u8,
    stream_reader: std.Io.net.Stream.Reader,
    stream_writer: std.Io.net.Stream.Writer,
    connection: display.Connection,
    fuzz: Fuzz,

    /// Connects to the server at its variable's address, which the fuzz script
    /// sets, and creates the windows.
    fn connect(
        session: *Session,
        err: *display.ConnectError,
        server: Server,
        io: std.Io,
        environ: std.process.Environ,
    ) error{ Error, WriteFailed, ReadFailed, EndOfStream }!void {
        const address = environ.getPosix(server.variable()) orelse
            errExit("no {s}, which the fuzz script sets", .{server.variable()});
        session.display_env = switch (server) {
            .x11_shm, .x11_dmabuf => .{ .x11 = .{
                .display = .{ .DISPLAY = address },
                .auth = .init(environ),
            } },
            .wayland_shm, .wayland_dmabuf => .{ .wayland = .{
                .WAYLAND_DISPLAY = address,
                .XDG_RUNTIME_DIR = environ.getPosix("XDG_RUNTIME_DIR"),
            } },
        };
        session.connection = try display.connect(
            err,
            &session.display_env,
            io,
            &session.stream_reader,
            &session.read_buffer,
            &session.stream_writer,
            &session.write_buffer,
        );
        errdefer session.connection.close();
        session.fuzz = .{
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
};

test "fuzz" {
    const io = std.testing.io;
    const environ = std.testing.environ;
    var sessions: Sessions = .{};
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
    if (environ.getPosix("VOW_FUZZ_PROBE")) |path| {
        return probe(io, environ, path, sessions.enabled[0..sessions.enabled_count]);
    }
    for (sessions.enabled[0..sessions.enabled_count]) |server| {
        const session = &sessions.all[@backingInt(server)];
        var err: display.ConnectError = undefined;
        session.connect(&err, server, io, environ) catch |e| switch (e) {
            error.Error => errExit("{t}: {f}", .{ server, err }),
            else => |connection_err| session.fuzz.connectionExit(connection_err),
        };
    }
    defer for (sessions.enabled[0..sessions.enabled_count]) |server| {
        sessions.all[@backingInt(server)].connection.close();
    };
    try std.testing.fuzz(&sessions, runSession, .{ .corpus = &corpus });
}

/// Each input picks the server it runs on first.
fn runSession(sessions: *Sessions, smith: *std.testing.Smith) anyerror!void {
    const server = sessions.enabled[smith.index(sessions.enabled_count)];
    std.log.info("server {t}", .{server});
    try sessions.all[@backingInt(server)].fuzz.run(smith);
}

/// Writes a line to path for each server: "SERVER ok" if a window on it
/// presents through the path it's there to fuzz, or SERVER and what went
/// wrong.
fn probe(
    io: std.Io,
    environ: std.process.Environ,
    path: [:0]const u8,
    probed: []const Server,
) !void {
    var buffer: [1024]u8 = undefined;
    var results: std.Io.Writer = .fixed(&buffer);
    for (probed) |server| {
        try results.print("{t} ", .{server});
        var session: Session = undefined;
        var err: display.ConnectError = undefined;
        session.connect(&err, server, io, environ) catch |e| {
            switch (e) {
                error.Error => try results.print("can't connect: {f}\n", .{err}),
                else => try results.print("lost its connection: {t}\n", .{e}),
            }
            continue;
        };
        defer session.connection.close();
        const fuzz = &session.fuzz;
        fuzz.startGpu();
        defer fuzz.stopGpu();
        const presenting = attach: {
            fuzz.loadVulkan() catch break :attach null;
            fuzz.createDevice() catch break :attach null;
            fuzz.attach(.w0) catch |e| switch (e) {
                error.WriteFailed => {
                    try results.print("lost its connection: {t}\n", .{e});
                    continue;
                },
                error.Restart => break :attach null,
            };
            break :attach fuzz.gpu.?.presenting(.w0);
        } orelse {
            try results.writeAll("failed in sop, as logged above\n");
            continue;
        };
        if (presenting == server.presenting()) {
            try results.writeAll("ok\n");
        } else {
            try results.print(
                "presents through {t}, not {t}\n",
                .{ presenting, server.presenting() },
            );
        }
    }
    const fd = switch (linux.open(
        .cwd,
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
        0o644,
    )) {
        .fd => |fd| fd,
        .errno => |e| errExit("open {s} failed, errno {d}", .{ path, e }),
    };
    if (linux.writeAll(fd, results.buffered())) |incomplete| {
        errExit("write {s} failed, errno {d}", .{ path, incomplete.errno });
    }
    const close_errno = linux.close(.{}, fd);
    if (close_errno != .SUCCESS) errExit("close {s} failed, errno {d}", .{ path, close_errno });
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
    attach: WindowId,
    detach: WindowId,
    resize: WindowId,
    submit: WindowId,
    create_image: ImageId,
    destroy_image: ImageId,
    draw_image: ImageId,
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

    /// The pixels a draw can change are no longer known to be the
    /// background.
    fn drawn(image: *Image, draw: *const vow.Draw) void {
        const clipped: ?vow.Clip = switch (draw.*) {
            inline else => |*module_draw| switch (module_draw.*) {
                inline else => |*pipeline_draw| pipeline_draw.clip,
            },
        };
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
    connection: *display.Connection,
    display_env: *const display.Environment,
    io: std.Io,
    start: std.Io.Timestamp,
    gpu: ?vow.Gpu = null,
    sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined,
    sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined,
    dmabuf_modifiers: [256]u64 = undefined,
    dmabuf_modifier_count: usize = 0,
    ready: bool = false,
    vulkan: bool = false,
    device: bool = false,
    windows: std.EnumArray(WindowId, Window) = .initFill(.{}),
    images: std.EnumArray(ImageId, ?Image) = .initFill(null),
    pixels: [max_image_width * max_image_height * 4]u8 = undefined,
    /// Since a frame was last shown.
    restarts: u8 = 0,

    const ConnectionError = error{ WriteFailed, ReadFailed, EndOfStream };
    const Error = ConnectionError || error{Restart};

    fn connectionExit(fuzz: *Fuzz, err: ConnectionError) noreturn {
        switch (err) {
            error.WriteFailed => errExit(
                "write to display socket failed with {t}",
                .{fuzz.connection.writeError()},
            ),
            error.ReadFailed => errExit(
                "read from display socket failed with {t}",
                .{fuzz.connection.streamReader().err.?},
            ),
            error.EndOfStream => errExit("the display server closed the connection", .{}),
        }
    }

    fn createWindows(fuzz: *Fuzz) ConnectionError!void {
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
        defer {
            const fds_after = countFds(fuzz.io);
            if (fds_after != fds) errExit(
                "the input left the app with {d} fds, from {d}",
                .{ fds_after, fds },
            );
        }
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
            return;
        }
    }

    /// Recovered means a new sop with the windows attached again, and a
    /// frame shown.
    fn recoverFrom(fuzz: *Fuzz, err: Error) ConnectionError!void {
        switch (err) {
            error.Restart => {},
            else => |e| return e,
        }
        var windows: std.EnumSet(WindowId) = .empty;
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

    fn restore(fuzz: *Fuzz, windows: std.EnumSet(WindowId)) Error!void {
        fuzz.startGpu();
        try fuzz.loadVulkan();
        try fuzz.createDevice();
        fuzz.device = true;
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
        switch (id) {
            inline else => |comptime_id| {
                const frame = fuzz.gpu.?.frame(comptime_id);
                frame.upload_count = 0;
                frame.pass_count = 1;
                frame.passes[0] = .{
                    .clear = background,
                    .draw_count = 0,
                    .draws = undefined,
                };
            },
        }
        try fuzz.send(id);
        while (fuzz.windows.get(id).in_flight != null) try fuzz.pump(20);
        std.log.warn("recovered", .{});
    }

    /// Restarts sop, up to max_restarts in a row, or exits with the error.
    fn fail(fuzz: *Fuzz, recoverable: bool, comptime E: type, err: *const E) error{Restart} {
        if (!recoverable) errExit("vow error: {f}", .{err});
        if (fuzz.restarts == max_restarts) errExit(
            "vow error: {f}, after restarting sop {d} times in a row",
            .{ err, max_restarts },
        );
        fuzz.restarts += 1;
        std.log.warn("vow error: {f}, restarting sop", .{err});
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
        // a frame in flight's .shown would reach the next sop's frame
        if (!fuzz.anyInFlight()) {
            choices[count.*] = .restart_sop;
            count.* += 1;
        }
        if (!fuzz.vulkan) {
            choices[count.*] = .load_vulkan;
            count.* += 1;
            return;
        }
        if (!fuzz.device) {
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
                const pidfd = fuzz.gpu.?.sop;
                switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(pidfd, .KILL, null, 0))) {
                    .SUCCESS => {},
                    else => |e| errExit("pidfd_send_signal failed, errno {d}", .{@backingInt(e)}),
                }
            },
            .load_vulkan => try fuzz.loadVulkan(),
            .create_device => {
                try fuzz.createDevice();
                fuzz.device = true;
            },
            .destroy_device => try fuzz.destroyDevice(),
            .attach => |id| try fuzz.attach(id),
            .detach => |id| try fuzz.detach(id),
            .resize => |id| {
                const width = smith.valueRangeAtMost(u16, 64, 830);
                const height = smith.valueRangeAtMost(u16, 64, 574);
                std.log.info("  to {d}x{d}", .{ width, height });
                var err: vow.ResizeWindowError = undefined;
                fuzz.gpu.?.resizeWindow(&err, id, width, height) catch
                    return fuzz.fail(err.kind == .sop_exited, vow.ResizeWindowError, &err);
                try fuzz.giveWindowImages(id);
            },
            .submit => |id| try fuzz.submit(smith, id),
            .create_image => |id| {
                const width = smith.valueRangeAtMost(u16, 1, max_image_width);
                const height = smith.valueRangeAtMost(u16, 1, max_image_height);
                std.log.info("  at {d}x{d}", .{ width, height });
                var err: vow.CreateImageError = undefined;
                fuzz.gpu.?.createImage(&err, id, width, height) catch
                    return fuzz.fail(err.kind == .sop_exited, vow.CreateImageError, &err);
                fuzz.images.set(id, .{ .width = width, .height = height });
            },
            .destroy_image => |id| try fuzz.destroyImage(id),
            .draw_image => |id| try fuzz.drawImage(smith, id),
        }
    }

    fn loadVulkan(fuzz: *Fuzz) error{Restart}!void {
        var err: vow.LoadVulkanError = undefined;
        fuzz.gpu.?.loadVulkan(&err) catch
            return fuzz.fail(err.kind == .sop_exited, vow.LoadVulkanError, &err);
        fuzz.vulkan = true;
    }

    fn attach(fuzz: *Fuzz, id: WindowId) error{ WriteFailed, Restart }!void {
        const window = fuzz.windows.getPtr(id);
        var err: vow.AttachWindowError = undefined;
        fuzz.gpu.?.attachWindow(&err, id, window.handle.?) catch
            return fuzz.fail(err.kind == .sop_exited, vow.AttachWindowError, &err);
        window.attached = true;
        try fuzz.giveWindowImages(id);
    }

    fn detach(fuzz: *Fuzz, id: WindowId) error{Restart}!void {
        var err: vow.DetachWindowError = undefined;
        fuzz.gpu.?.detachWindow(&err, id) catch
            return fuzz.fail(err.kind == .sop_exited, vow.DetachWindowError, &err);
        fuzz.connection.forgetWindowImages(id);
        fuzz.windows.getPtr(id).attached = false;
    }

    fn destroyImage(fuzz: *Fuzz, id: ImageId) error{Restart}!void {
        fuzz.images.set(id, null);
        var err: vow.DestroyImageError = undefined;
        fuzz.gpu.?.destroyImage(&err, id) catch
            return fuzz.fail(err.kind == .sop_exited, vow.DestroyImageError, &err);
    }

    /// Checks that a frame that cleared and drew nothing kept the pixels,
    /// and that pixels a clear left and draws were clipped away from are the
    /// background.
    fn drawImage(fuzz: *Fuzz, smith: *std.testing.Smith, id: ImageId) error{Restart}!void {
        const image = &fuzz.images.getPtr(id).*.?;
        const gpu = &fuzz.gpu.?;
        var changed = false;
        switch (id) {
            inline else => |comptime_id| {
                const frame = gpu.imageFrame(comptime_id);
                fillFrame(vow.ImageFrame(comptime_id), smith, gpu, frame, fuzz.seconds());
                for (frame.passes[0..frame.pass_count]) |*pass| {
                    if (pass.clear != null) {
                        changed = true;
                        image.background = .full;
                    }
                    for (pass.draws[0..pass.draw_count]) |*draw| {
                        changed = true;
                        image.drawn(draw);
                    }
                }
            },
        }
        const pixels = fuzz.pixels[0 .. @as(usize, image.width) * image.height * 4];
        {
            var err: vow.DrawImageError = undefined;
            gpu.drawImage(&err, id, pixels) catch return fuzz.fail(
                err.kind == .sop_exited or err.kind == .device_lost,
                vow.DrawImageError,
                &err,
            );
        }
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
        var err: vow.DestroyDeviceError = undefined;
        fuzz.gpu.?.destroyDevice(&err) catch
            return fuzz.fail(err.kind == .sop_exited, vow.DestroyDeviceError, &err);
        fuzz.device = false;
    }

    fn stopGpu(fuzz: *Fuzz) void {
        for (window_ids) |id| fuzz.connection.forgetWindowImages(id);
        fuzz.gpu.?.deinit();
        fuzz.gpu = null;
        fuzz.vulkan = false;
        fuzz.device = false;
        for (window_ids) |id| {
            const window = fuzz.windows.getPtr(id);
            window.attached = false;
            window.in_flight = null;
        }
        fuzz.images = .initFill(null);
    }

    fn submit(fuzz: *Fuzz, smith: *std.testing.Smith, id: WindowId) Error!void {
        const gpu = &fuzz.gpu.?;
        switch (id) {
            inline else => |comptime_id| fillFrame(
                vow.Frame(comptime_id),
                smith,
                gpu,
                gpu.frame(comptime_id),
                fuzz.seconds(),
            ),
        }
        try fuzz.send(id);
    }

    /// Since the session started.
    fn seconds(fuzz: *const Fuzz) f32 {
        const now: std.Io.Timestamp = .now(fuzz.io, .awake);
        return @as(f32, @floatFromInt(fuzz.start.durationTo(now).nanoseconds)) /
            std.time.ns_per_s;
    }

    fn send(fuzz: *Fuzz, id: WindowId) error{WriteFailed}!void {
        // Wayland: the presentation feedback request has to reach the
        // compositor before sop's commit, so it's written and flushed first
        try fuzz.connection.writePresentationFeedback(id);
        try fuzz.connection.flush();
        fuzz.gpu.?.submit(id);
        fuzz.windows.getPtr(id).in_flight = .now(fuzz.io, .awake);
    }

    fn windDown(fuzz: *Fuzz) Error!void {
        while (fuzz.anyInFlight()) try fuzz.pump(20);
        if (fuzz.gpu == null) return;
        for (window_ids) |id| if (fuzz.windows.get(id).attached) try fuzz.detach(id);
        for (image_ids) |id| if (fuzz.images.get(id) != null) try fuzz.destroyImage(id);
        if (fuzz.device) try fuzz.destroyDevice();
        fuzz.stopGpu();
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
            if (fuzz.gpu) |*gpu| if (gpu.frameFailure(id)) |failure| {
                return fuzz.fail(failure.kind == .device_lost, vow.FrameError, failure);
            };
            if (fuzz.windows.get(id).in_flight) |submitted| {
                if (submitted.durationTo(now).nanoseconds > frame_timeout_ns) {
                    if (!fuzz.gpu.?.frameRendered(id)) errExit(
                        "window {t}'s frame was never rendered",
                        .{id},
                    );
                    errExit("window {t}'s frame was rendered but never shown", .{id});
                }
            }
        }
    }

    fn handleEvents(fuzz: *Fuzz) Error!void {
        while (true) {
            const event = blk: {
                var err: display.EventError = undefined;
                break :blk fuzz.connection.handleBufferedEvents(&err) catch
                    errExit("display error: {f}", .{err});
            } orelse return;
            switch (event) {
                .dmabuf_modifier => |modifier| {
                    if (fuzz.dmabuf_modifier_count == fuzz.dmabuf_modifiers.len) {
                        errExit("more than {d} dma-buf modifiers", .{fuzz.dmabuf_modifiers.len});
                    }
                    fuzz.dmabuf_modifiers[fuzz.dmabuf_modifier_count] = modifier;
                    fuzz.dmabuf_modifier_count += 1;
                },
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
                .x11_error => |*e| errExit("X11 error: {f}", .{e}),
                .resize => {},
                .shown => |id| {
                    const window = fuzz.windows.getPtr(id);
                    if (window.in_flight != null) {
                        fuzz.restarts = 0;
                        fuzz.gpu.?.frameShown(id);
                        window.in_flight = null;
                    }
                },
                .buffer_released => |*released| if (fuzz.windows.get(released.window).attached) {
                    fuzz.gpu.?.releaseWindowBuffer(released.window, released.index);
                },
                .window_buffers => |*new| {
                    var err: vow.SetWindowBuffersError = undefined;
                    fuzz.gpu.?.setWindowBuffers(&err, new.window, new.buffers) catch
                        return fuzz.fail(
                            err.kind == .sop_exited,
                            vow.SetWindowBuffersError,
                            &err,
                        );
                },
            }
        }
    }

    fn startGpu(fuzz: *Fuzz) void {
        var err: vow.InitError = undefined;
        fuzz.gpu = vow.Gpu.init(&err, .{
            .environ = std.testing.environ,
            .display = switch (fuzz.connection.*) {
                .x11 => |*x11| .{ .x11 = renderer: {
                    const shm = x11.shm orelse errExit("the X server has no MIT-SHM 1.2", .{});
                    const present = x11.present orelse
                        errExit("the X server has no Present extension", .{});
                    var connect_err: display.ConnectError = undefined;
                    const renderer = x11.connectRenderer(&connect_err, &fuzz.display_env.x11) catch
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
                .wayland => .{ .wayland = .{ .socket = fuzz.connection.socket().handle } },
            },
            .sop_stderr = .inherit,
            .sop_read_buffer = &fuzz.sop_read_buffer,
            .sop_write_buffer = &fuzz.sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
        fuzz.writeRects();
    }

    /// Into every module's small buffer, for its rects draws.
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
            break :blk gpu.allocDeviceList(&err) catch
                return fuzz.fail(err.kind == .sop_exited, vow.AllocDeviceListError, &err);
        };
        var best: ?struct { index: u32, rank: u2 } = null;
        for (0..device_count) |index| {
            const device = blk: {
                var err: vow.ReadDeviceError = undefined;
                break :blk gpu.readDevice(&err) catch
                    return fuzz.fail(err.kind == .sop_exited, vow.ReadDeviceError, &err);
            };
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
        const picked = best orelse errExit("vow found no GPU it can use", .{});
        {
            var err: vow.CreateDeviceError = undefined;
            gpu.createDevice(
                &err,
                picked.index,
                fuzz.dmabuf_modifiers[0..fuzz.dmabuf_modifier_count],
            ) catch return fuzz.fail(
                err.kind == .sop_exited or err.kind == .device_lost,
                vow.CreateDeviceError,
                &err,
            );
        }
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err) catch
            return fuzz.fail(err.kind == .sop_exited, vow.DeallocDeviceListError, &err);
    }

    fn giveWindowImages(fuzz: *Fuzz, id: WindowId) error{ WriteFailed, Restart }!void {
        const new_images = blk: {
            var err: vow.NewWindowImagesError = undefined;
            break :blk fuzz.gpu.?.newWindowImages(&err, id) catch
                return fuzz.fail(err.kind == .sop_exited, vow.NewWindowImagesError, &err);
        };
        const images = new_images orelse return;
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
                } },
            },
        }) orelse return;
        var err: vow.SetWindowBuffersError = undefined;
        fuzz.gpu.?.setWindowBuffers(&err, id, buffers) catch
            return fuzz.fail(err.kind == .sop_exited, vow.SetWindowBuffersError, &err);
    }
};

/// A window's or an image's.
fn fillFrame(
    comptime Frame: type,
    smith: *std.testing.Smith,
    gpu: *vow.Gpu,
    frame: *Frame,
    angle: f32,
) void {
    frame.upload_count = smith.valueRangeAtMost(u32, 0, frame.uploads.len);
    for (frame.uploads[0..frame.upload_count]) |*upload| upload.* = randomUpload(smith);
    frame.pass_count = smith.valueRangeAtMost(u32, 0, frame.passes.len);
    for (frame.passes[0..frame.pass_count]) |*pass| {
        pass.clear = if (smith.value(bool)) background else null;
        pass.draw_count = smith.valueRangeAtMost(u32, 0, pass.draws.len);
        for (pass.draws[0..pass.draw_count]) |*draw| draw.* = randomDraw(smith, gpu, angle);
    }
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

fn randomDraw(smith: *std.testing.Smith, gpu: *vow.Gpu, angle: f32) vow.Draw {
    const positions = rotate(triangle, angle);
    switch (smith.value(std.meta.Tag(vow.Draw))) {
        inline else => |module| {
            const Pipeline = @FieldType(vow.Draw, @tagName(module));
            const pipeline = smith.value(std.meta.Tag(Pipeline));
            return @unionInit(vow.Draw, @tagName(module), switch (pipeline) {
                .solid => .{ .solid = .{
                    .push = .{ .colors = colors, .positions = positions },
                    .vertex_count = 3,
                    .clip = randomClip(smith),
                } },
                .blended => .{ .blended = .{
                    .push = .{ .colors = translucent_colors, .positions = positions },
                    .vertex_count = 3,
                    .clip = randomClip(smith),
                } },
                .textured => .{ .textured = .{
                    .push = .{
                        .positions = positions,
                        .texture = randomTextureIndex(smith),
                        .sampler = randomSamplerIndex(smith),
                    },
                    .vertex_count = 3,
                    .clip = randomClip(smith),
                } },
                .rects => .{ .rects = .{
                    .push = .{ .rects = gpu.bufferAddress(
                        @unionInit(vow.BufferId, @tagName(module), .small),
                    ) },
                    .vertex_count = 6,
                    .instance_count = smith.valueRangeAtMost(u32, 0, rects.len),
                    .clip = randomClip(smith),
                } },
            });
        },
    }
}

/// Null, or any rect, including empty ones and ones past the window's or
/// image's edges.
fn randomClip(smith: *std.testing.Smith) ?vow.Clip {
    if (!smith.value(bool)) return null;
    return .{
        .x = smith.valueRangeAtMost(u16, 0, 1000),
        .y = smith.valueRangeAtMost(u16, 0, 700),
        .width = smith.valueRangeAtMost(u16, 0, 1000),
        .height = smith.valueRangeAtMost(u16, 0, 700),
    };
}

fn randomTextureIndex(smith: *std.testing.Smith) u32 {
    return switch (smith.value(vow.TextureId)) {
        inline else => |slot, module| switch (slot) {
            inline else => |s| vow.textureIndex(@unionInit(vow.TextureId, @tagName(module), s)),
        },
    };
}

fn randomSamplerIndex(smith: *std.testing.Smith) u32 {
    return switch (smith.value(vow.SamplerId)) {
        inline else => |slot, module| switch (slot) {
            inline else => |s| vow.samplerIndex(@unionInit(vow.SamplerId, @tagName(module), s)),
        },
    };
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

fn moduleConfig(comptime name: []const u8) @TypeOf(vow.config.modules[0]) {
    for (vow.config.modules) |module| {
        if (std.mem.eql(u8, module.name, name)) return module;
    }
    unreachable;
}

fn textureConfig(id: vow.TextureId) @TypeOf(vow.config.modules[0].textures[0]) {
    switch (id) {
        inline else => |slot, module| switch (slot) {
            inline else => |s| {
                return comptime moduleConfig(@tagName(module)).textures[@backingInt(s)];
            },
        },
    }
}

fn bufferSize(id: vow.BufferId) u32 {
    switch (id) {
        inline else => |slot, module| switch (slot) {
            inline else => |s| {
                return comptime moduleConfig(@tagName(module)).buffers[@backingInt(s)].size;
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

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const display = @import("display").configure(.{ .WindowId = WindowId });
const vow = @import("vow");
const linux = @import("linux");
