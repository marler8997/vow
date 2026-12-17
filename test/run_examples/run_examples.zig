//! Runs an example app on a display server the test starts, and checks what
//! the app and its sop do in one mode. Takes the example's path, then the
//! mode.

const Mode = enum {
    /// On Xvfb, which has no DRI3: the window shows the app's frames through
    /// MIT-SHM, is resized and closed.
    x11,
    /// As x11, through dma-bufs, on an Xwayland in a headless weston with its
    /// GL renderer, which has DRI3. A device that isn't the X server's GPU,
    /// such as lavapipe, presents through MIT-SHM, which sop says.
    x11_dmabuf,
    /// As x11, with KWin's X11 window manager, which reparents the window
    /// into its frame.
    x11_kwin,
    /// The app shares its Wayland connection with sop, and exits saying so
    /// when weston goes away.
    wayland,
    /// With weston stopped, so no frame shown ends the restarts in a row: the
    /// app restarts sop killed 3 times in a row, then gives up on the 4th.
    sop_killed,
    /// As sop_killed, with each sop killed while it loads Vulkan, before the
    /// app has a device: dlopen's open of a FIFO waits for a writer that
    /// never comes.
    sop_killed_loading,
    /// The app reports sop's crash, with sop's stack, and restarts it.
    sop_crash,
    /// As sop_crash, for a SIGABRT, which a driver's assert raises.
    sop_abort,
    /// sop sets its own signal actions and mask: none blocked, only its own
    /// ignored, and its crash and stack handlers in place, even when the app
    /// has every signal blocked and every standard one but SIGCHLD ignored.
    sop_signals,
    /// On sway, with its pixman renderer: the window shows the app's frames
    /// through wl_shm, is tiled to fill the output, a resize, and closed.
    sway,
    /// As sway, through dma-bufs, on sway's GLES2 renderer. A device that
    /// isn't sway's GPU, such as lavapipe, presents through wl_shm, which sop
    /// says.
    sway_dmabuf,
    /// On KWin on OpenGL: the window shows the app's frames through wl_shm,
    /// paced by frame callbacks, and KWin scripts resize and close it.
    kwin,
    /// As kwin, with KWin rendering with QPainter.
    kwin_qpainter,
    /// On headless GNOME Shell: the window shows the app's frames through
    /// dma-bufs, or through wl_shm from a device that isn't GNOME's GPU, and
    /// GNOME's JavaScript resizes and closes it.
    gnome,
    /// As x11_dmabuf, on GNOME Shell's Xwayland, whose window manager
    /// reparents the window into its frame.
    gnome_x11,
    /// On the test's fake compositor, which does what weston won't: it holds
    /// a frame's buffer in each of the window's buffers, so the next frame
    /// waits for one to be released, then resizes and closes the window.
    wayland_fake,
    /// On the fake compositor, which holds a frame's feedback while sop is
    /// killed and answers it once the app restarted sop, and checks the app
    /// doesn't take that for the new sop's frame.
    wayland_fake_restart,
    /// On the fake compositor, naming a render node as its main device and
    /// advertising Intel's and NVIDIA's common modifiers, which fails every
    /// dma-buf buffer, as KWin's QPainter renderer can: the app restarts sop without modifiers,
    /// which then presents through wl_shm. It runs the example once per
    /// render node, until one is the example's GPU.
    wayland_fake_refused,
    /// On the fake compositor, naming a render node as its main device, making
    /// the dma-buf buffers, and taking linux-drm-syncobj-v1 timelines: it
    /// holds the release points until a frame has come in each buffer and the
    /// next waits for one, then signals them, and resizes the window. It runs
    /// the example
    /// once per render node, until one is the example's GPU.
    wayland_fake_explicit_sync,
    /// triangle --two-windows on Xvfb: each window presents frames.
    x11_two_windows,
    /// On Xvfb, kills sop over and over: each new sop presents, and the app
    /// holds the same fds and file mappings as before the first kill.
    x11_restarts,
    /// triangle --two-windows on weston: sop attaches both windows.
    wayland_two_windows,
    /// On Xvfb, with the test layer in sop: once frames show, a frame's
    /// submit fails with VK_ERROR_DEVICE_LOST, and the app restarts sop, which
    /// shows frames again.
    layer_device_lost,
    /// As layer_device_lost, with sop held in vkAllocateMemory while it
    /// resizes the window, so the app's resizeWindow times out.
    layer_timed_out,
    /// As layer_device_lost, with a frame's GPU work stalled, so the app's
    /// render deadline passes.
    layer_render_deadline,
};

/// What a dma-buf mode's windows present through.
const Presenting = enum { shm, dmabufs, explicit_sync };

/// The examples, whose frames the x11 modes tell from the display server's
/// own pixels.
/// c_triangle is the triangle in C.  modules draws the triangle over a
/// backdrop from another module.
const Name = enum { triangle, c_triangle, video, modules };

const Example = struct {
    pid: std.os.linux.pid_t,
    pidfd: std.os.linux.fd_t,
    sop: Sop = undefined,
};

const Sop = struct {
    pid: std.os.linux.pid_t,
    pidfd: std.os.linux.fd_t,
};

/// The example's stdout and stderr.
var log: std.os.linux.fd_t = -1;
var server: test_server.Server = undefined;
var server_running = false;
/// For the server's state on a failure.
var parent_environ: std.process.Environ = undefined;
/// For the fake compositor's modes, the runtime directory of its socket,
/// instead of the server's.
var fake_dir: ?temp_dir.TempDir = null;

pub fn main(init: std.process.Init.Minimal) void {
    parent_environ = init.environ;
    var args = init.args.iterate();
    _ = args.next();
    const path = args.next() orelse errExit("missing the example's path", .{});
    const mode_name = args.next() orelse errExit("missing the mode", .{});
    const mode = std.meta.stringToEnum(Mode, mode_name) orelse
        errExit("unknown mode '{s}'", .{mode_name});
    // whether a dma-buf mode's GPU can give the display server dma-bufs. The
    // mode then expects them unless sop says the display server named another
    // GPU, or the display server advertises less; a regression to less fails.
    const gpu: Presenting = switch (mode) {
        .x11_dmabuf, .sway_dmabuf, .kwin, .kwin_qpainter, .gnome, .gnome_x11 => gpu: {
            const arg = args.next() orelse errExit("missing what the GPU presents through", .{});
            const gpu = std.meta.stringToEnum(Presenting, arg) orelse
                errExit("'{s}' isn't shm or dmabufs", .{arg});
            if (gpu == .explicit_sync) errExit("explicit sync comes from the display server", .{});
            break :gpu gpu;
        },
        else => .shm,
    };
    const layer_dir: ?[]const u8 = switch (mode) {
        .layer_device_lost, .layer_timed_out, .layer_render_deadline => args.next() orelse
            errExit("missing the test layer's directory", .{}),
        else => null,
    };
    const server_options: test_server.StartOptions = switch (mode) {
        .kwin, .kwin_qpainter => .{
            .libwayland_server_1_22 = args.next() orelse
                errExit("missing the directory with libwayland-server 1.22", .{}),
        },
        else => .{},
    };
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    const name = std.meta.stringToEnum(Name, std.fs.path.basename(path)) orelse
        errExit("unknown example '{s}'", .{path});
    deadline.start(.{
        .seconds = 60,
        .on_expire = cleanUp,
        // vow kills sop with a frame stalled
        .gpu_alone = mode == .layer_render_deadline,
    });
    var threaded: std.Io.Threaded = .init(.failing, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer threaded.deinit();
    log = switch (linux.memfdCreate("example log", .{})) {
        .fd => |fd| fd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
    switch (mode) {
        .wayland_fake,
        .wayland_fake_restart,
        .wayland_fake_refused,
        .wayland_fake_explicit_sync,
        => fake_dir = .create(),
        .x11,
        .x11_dmabuf,
        .x11_kwin,
        .wayland,
        .sop_killed,
        .sop_killed_loading,
        .sop_crash,
        .sop_abort,
        .sop_signals,
        .sway,
        .sway_dmabuf,
        .kwin,
        .kwin_qpainter,
        .gnome,
        .gnome_x11,
        .x11_two_windows,
        .wayland_two_windows,
        .x11_restarts,
        .layer_device_lost,
        .layer_timed_out,
        .layer_render_deadline,
        => {
            server.start(switch (mode) {
                .x11,
                .x11_two_windows,
                .x11_restarts,
                .layer_device_lost,
                .layer_timed_out,
                .layer_render_deadline,
                => .xvfb,
                .x11_dmabuf => .xwayland,
                .x11_kwin => .kwin_x11,
                .sway => .sway_pixman,
                .sway_dmabuf => .sway_gles2,
                .kwin => .kwin_opengl,
                .kwin_qpainter => .kwin_qpainter,
                .gnome => .gnome,
                .gnome_x11 => .gnome_x11,
                else => .weston_pixman,
            }, init.environ, server_options);
            server_running = true;
        },
    }
    switch (mode) {
        .x11 => x11Mode(path, name, .{ .dmabuf = false }, threaded.io(), init.environ),
        .x11_dmabuf => x11Mode(path, name, .{ .dmabuf = gpu == .dmabufs }, threaded.io(), init.environ),
        .x11_kwin => x11Mode(path, name, .{ .dmabuf = false }, threaded.io(), init.environ),
        .wayland => wayland(path, init.environ),
        .sway => swayMode(path, name, .shm, init.environ),
        .sway_dmabuf => swayMode(path, name, gpu, init.environ),
        .kwin, .kwin_qpainter => kwinMode(path, gpu, init.environ),
        .gnome => gnomeMode(path, gpu, init.environ),
        .gnome_x11 => x11Mode(path, name, .{ .dmabuf = gpu == .dmabufs }, threaded.io(), init.environ),
        .sop_killed => sopKilled(path, init.environ),
        .sop_killed_loading => sopKilledLoading(path, init.environ),
        .sop_crash => sopCrash(path, init.environ, .SEGV, "Segmentation fault at address"),
        .sop_abort => sopCrash(path, init.environ, .ABRT, "sop got SIGABRT here:"),
        .sop_signals => sopSignals(path, init.environ),
        .wayland_fake => waylandFake(path, name, init.environ),
        .wayland_fake_restart => waylandFakeRestart(path, init.environ),
        .wayland_fake_refused => waylandFakeRefused(path, name, init.environ),
        .wayland_fake_explicit_sync => waylandFakeExplicitSync(path, init.environ),
        .x11_two_windows => x11TwoWindows(path, threaded.io(), init.environ),
        .wayland_two_windows => waylandTwoWindows(path, init.environ),
        .x11_restarts => x11Restarts(path, name, threaded.io(), init.environ),
        .layer_device_lost => layerMode(path, name, .device_lost, layer_dir.?, threaded.io(), init.environ),
        .layer_timed_out => layerMode(path, name, .timed_out, layer_dir.?, threaded.io(), init.environ),
        .layer_render_deadline => layerMode(path, name, .render_deadline, layer_dir.?, threaded.io(), init.environ),
    }
    if (server_running) server.stop();
    if (fake_dir) |*dir| dir.remove();
}

fn x11Mode(
    path: [:0]const u8,
    name: Name,
    options: struct { dmabuf: bool },
    io: std.Io,
    parent: std.process.Environ,
) void {
    // before the example, to see its window's CreateNotify
    var watcher: Watcher = undefined;
    watcher.connect(io, parent);
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    const presenting = if (options.dmabuf and !onOtherGpu()) "dma-bufs" else "MIT-SHM";
    var expected: [64]u8 = undefined;
    expectLog(std.fmt.bufPrint(&expected, "presenting through {s}\n", .{presenting}) catch
        unreachable);
    watcher.awaitMapped(&example);
    awaitFrame(&watcher, &example, name, "the example's frame in the window");
    if (name == .triangle or name == .c_triangle or name == .modules) {
        const center = watcher.pixel(.center) orelse
            errExit("the window's center isn't on the screen", .{});
        const background: u24 = if (name == .modules) backdrop_color else triangle_background;
        if (center == background) errExit("no triangle at the window's center", .{});
    }
    // The app draws the next frame when the last one is shown, so a stall
    // stops them, and the deadline ends the test. A rate would fail a slow
    // CPU renderer, such as CI's lavapipe under the other tests' load.
    watcher.awaitPresents();
    watcher.resize(800, 600);
    deadline.waitFor("sop to resize the window to 800x600");
    while (!logHas("info(sop): resized window main to 800x600")) {
        if (exited(example.pidfd)) errExit("the example exited before the resize", .{});
        sleepMs(5);
    }
    awaitFrame(&watcher, &example, name, "the example's resized frame in the window");
    watcher.close();
    switch (reapExample(&example)) {
        .exited => |code| if (code != 0) errExit("the example exited with {d}", .{code}),
        else => |exit| errExit("the example ended with {any}", .{exit}),
    }
    awaitSopExit(&example.sop);
    watcher.disconnect();
}

const vk_error_device_lost = -4;

/// Once the example shows frames, makes its sop fail through the test layer,
/// and checks the example restarts sop for it, and shows frames again.
fn layerMode(
    path: [:0]const u8,
    name: Name,
    failure: enum { device_lost, timed_out, render_deadline },
    layer_dir: []const u8,
    io: std.Io,
    parent: std.process.Environ,
) void {
    var control: layer_control.Control = .listen(printLogs);
    var watcher: Watcher = undefined;
    watcher.connect(io, parent);
    var example = startExample(path, control.environ(parent, layer_dir), &.{});
    awaitCreated(&example);
    watcher.awaitMapped(&example);
    awaitFrame(&watcher, &example, name, "the example's frame in the window");
    watcher.awaitPresents();
    // sop loaded Vulkan, so its layer connected
    control.accept();
    const restarting = switch (failure) {
        .device_lost => restarting: {
            control.failNext("vkQueueSubmit", vk_error_device_lost);
            break :restarting "failed with error_device_lost";
        },
        .timed_out => restarting: {
            control.hangNext("vkAllocateMemory", .{});
            watcher.resize(800, 600);
            break :restarting "without replying";
        },
        .render_deadline => restarting: {
            control.stallNextSubmit();
            break :restarting "the GPU didn't finish a frame in time, restarting sop";
        },
    };
    awaitRestarted(&example, 2);
    var lines = std.mem.splitScalar(u8, readLog(), '\n');
    while (lines.next()) |line| {
        if (std.mem.endsWith(u8, line, ", restarting sop") and
            std.mem.indexOf(u8, line, restarting) != null) break;
    } else errExit("the example didn't log restarting sop for '{s}'", .{restarting});
    watcher.awaitPresents();
    watcher.close();
    switch (reapExample(&example)) {
        .exited => |code| if (code != 0) errExit("the example exited with {d}", .{code}),
        else => |exit| errExit("the example ended with {any}", .{exit}),
    }
    awaitSopExit(&example.sop);
    watcher.disconnect();
}

/// More than the examples' max_restarts, which a shown frame resets.
const restart_count = 5;

fn x11Restarts(path: [:0]const u8, name: Name, io: std.Io, parent: std.process.Environ) void {
    var watcher: Watcher = undefined;
    watcher.connect(io, parent);
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    watcher.awaitMapped(&example);
    awaitFrame(&watcher, &example, name, "the example's frame in the window");
    watcher.awaitPresents();
    before_restarts.take(example.pid);
    for (2..2 + restart_count) |attached| {
        signal(example.sop.pidfd, .KILL, "sop");
        awaitRestarted(&example, attached);
        watcher.awaitPresents();
    }
    after_restarts.take(example.pid);
    after_restarts.expectSame(&before_restarts);
    watcher.close();
    switch (reapExample(&example)) {
        .exited => |code| if (code != 0) errExit("the example exited with {d}", .{code}),
        else => |exit| errExit("the example ended with {any}", .{exit}),
    }
    awaitSopExit(&example.sop);
    watcher.disconnect();
}

/// The example's fds, by what they point to, and its file mappings, by path,
/// permissions and size, sorted.
const Resources = struct {
    text: [64 * 1024]u8,
    lines: [1024][]const u8,
    count: usize,
    size: usize,

    fn take(r: *Resources, pid: std.os.linux.pid_t) void {
        r.count = 0;
        r.size = 0;
        for (0..1024) |fd| {
            var path_buffer: [64]u8 = undefined;
            var buffer: [256]u8 = undefined;
            switch (linux.readlink(.cwd, procPath(&path_buffer, "/proc/{d}/fd/{d}", .{
                pid,
                fd,
            }), &buffer)) {
                .target => |target| r.add("fd {s}", .{withoutInode(target)}),
                .errno => |e| switch (e) {
                    .NOENT => {},
                    else => errExit("readlink of the example's fd {d} failed, errno {d}", .{
                        fd,
                        @backingInt(e),
                    }),
                },
            }
        }
        const maps = readProc(&maps_buffer, "/proc/{d}/maps", .{pid}) orelse
            errExit("the example exited before its mappings were read", .{});
        var lines = std.mem.splitScalar(u8, maps, '\n');
        while (lines.next()) |line| {
            // start-end perms offset dev inode path
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const range = fields.next().?;
            const perms = fields.next().?;
            for (0..3) |_| _ = fields.next().?;
            const mapped = fields.rest();
            if (mapped.len == 0 or mapped[0] == '[') continue;
            const dash = std.mem.indexOfScalar(u8, range, '-').?;
            const start = std.fmt.parseInt(u64, range[0..dash], 16) catch unreachable;
            const end = std.fmt.parseInt(u64, range[dash + 1 ..], 16) catch unreachable;
            r.add("map {s} {s} {d} bytes", .{ mapped, perms, end - start });
        }
        std.mem.sort([]const u8, r.lines[0..r.count], {}, lessThan);
    }

    fn add(r: *Resources, comptime format: []const u8, args: anytype) void {
        if (r.count == r.lines.len) errExit(
            "the example has over {d} fds and file mappings",
            .{r.lines.len},
        );
        const line = std.fmt.bufPrint(r.text[r.size..], format, args) catch
            errExit("the example's fds and file mappings are over {d} bytes", .{r.text.len});
        r.lines[r.count] = line;
        r.count += 1;
        r.size += line.len;
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    fn expectSame(after: *const Resources, before: *const Resources) void {
        const same = after.count == before.count and for (after.lines[0..after.count], before.lines[0..before.count]) |a, b| {
            if (!std.mem.eql(u8, a, b)) break false;
        } else true;
        if (same) return;
        std.debug.print("the example's fds and file mappings before the first kill:\n", .{});
        for (before.lines[0..before.count]) |line| std.debug.print("  {s}\n", .{line});
        std.debug.print("after {d} restarts:\n", .{restart_count});
        for (after.lines[0..after.count]) |line| std.debug.print("  {s}\n", .{line});
        errExit("the example's fds or file mappings changed over sop's restarts", .{});
    }
};

var before_restarts: Resources = undefined;
var after_restarts: Resources = undefined;
var maps_buffer: [1 << 20]u8 = undefined;

/// "socket:[123]" without its inode, which a restart changes.
fn withoutInode(target: []const u8) []const u8 {
    const open = std.mem.indexOf(u8, target, ":[") orelse return target;
    const inside = target[open + 2 .. target.len - 1];
    for (inside) |c| if (!std.ascii.isDigit(c)) return target;
    return target[0..open];
}

const triangle_background = 0x333333;
const backdrop_color = 0x336699;

/// For too few frames in a second: where each thread waits, then any error
/// sop logs in the next 6 s, since NVIDIA's driver fails a frame the GPU
/// doesn't finish within 5.
/// How many frames a mode waits for, to show the example keeps drawing.
const frame_count = 10;

/// Waits for frame_count more of the frames the server counts, and fails if
/// the example exits first.
fn awaitFrames(
    example: *const Example,
    what: [*:0]const u8,
    count_frames: *const fn () usize,
) void {
    deadline.waitFor(what);
    const before = count_frames();
    while (count_frames() - before < frame_count) {
        if (exited(example.pidfd)) errExit("the example exited while it drew frames", .{});
        sleepMs(20);
    }
}

fn swayPresented() usize {
    return server.logCount(".presented(");
}

fn gnomePresented() usize {
    return server.logEventCount("wp_presentation_feedback", "presented");
}

/// Frame callbacks, or presentation feedback where KWin offers it, as 6 does.
fn kwinShown() usize {
    return server.logEventCount("wl_callback", "done") +
        server.logEventCount("wp_presentation_feedback", "presented");
}

/// Waits for the window to show the example's frame, by its pixel at the
/// bottom-right corner.
fn awaitFrame(watcher: *Watcher, example: *const Example, name: Name, what: [*:0]const u8) void {
    deadline.waitFor(what);
    while (true) {
        if (watcher.pixel(.corner)) |rgb| if (frameShown(name, rgb, 0)) break;
        if (exited(example.pidfd)) errExit("the example exited before its frame showed", .{});
        sleepMs(5);
    }
}

/// Whether the pixel is the example's: the triangle's background, the
/// backdrop's color, or a gray of the video's ramp, which isn't black or the
/// server's own background.
fn frameShown(name: Name, rgb: u24, server_background: u24) bool {
    const r: u8 = @truncate(rgb >> 16);
    const g: u8 = @truncate(rgb >> 8);
    const b: u8 = @truncate(rgb);
    return switch (name) {
        .triangle, .c_triangle => rgb == triangle_background,
        .modules => rgb == backdrop_color,
        .video => r == g and g == b and rgb != 0 and rgb != server_background,
    };
}

/// The test's own X11 connection, which sees the example's window the way a
/// window manager can: its creation, map and size, its presents, and its
/// pixels. With no window manager, the window is the root's only child; a
/// window manager reparents it into its frame, among its own windows.
const Watcher = struct {
    stream_reader: std.Io.net.Stream.Reader,
    stream_writer: std.Io.net.Stream.Writer,
    read_buffer: [4096]u8,
    write_buffer: [1024]u8,
    io: std.Io,
    sink: x11.RequestSink,
    source: x11.Source,
    root: x11.Window,
    present_opcode: u8,
    /// The Present event id the watcher selects the window's presents with.
    present_eid: u32,
    wm_protocols: x11.Atom,
    wm_delete_window: x11.Atom,
    window_manager: bool,
    window: ?Window,
    /// With two_windows, the example's second.
    second: ?Window,
    two_windows: bool,
    complete_count: u32,

    const Window = struct {
        id: x11.Window,
        /// From GetGeometry once it's mapped, then its ConfigureNotify events.
        width: u16,
        height: u16,
        completes: u32,
    };

    fn connect(w: *Watcher, io: std.Io, parent: std.process.Environ) void {
        const env = server.environment(parent);
        w.io = io;
        w.window_manager = switch (server.kind) {
            .xvfb, .xwayland => false,
            .kwin_x11, .gnome_x11 => true,
            else => unreachable,
        };
        w.window = null;
        w.second = null;
        w.two_windows = false;
        w.complete_count = 0;
        w.stream_reader, _ = x11.draft.connect(
            io,
            env.x11.display,
            env.x11.auth,
            &w.read_buffer,
        ) catch |e| errExit("connect to the X server failed with {t}", .{e});
        const reader = &w.stream_reader.interface;
        const setup = x11.readSetupSuccess(reader) catch |e| w.readFailed(e);
        w.present_eid = @backingInt(setup.resource_id_base);
        var setup_source: x11.Source = .initFinishSetup(reader, &setup);
        var setup_reader: x11.SetupReader = .init(&setup);
        w.root = while (setup_reader.next(&setup_source) catch |e| w.readFailed(e)) |item| {
            switch (item) {
                .screen => |screen| break screen.header.root,
                .vendor, .format, .depth, .visual => {},
            }
        } else errExit("the X server has no screen", .{});
        setup_reader.discardRemaining(&setup_source) catch |e| w.readFailed(e);
        w.stream_writer = w.stream_reader.stream.writer(io, &w.write_buffer);
        w.sink = .{ .writer = &w.stream_writer.interface };
        w.source = .initAfterSetup(reader);

        w.sink.ChangeWindowAttributes(w.root, .{
            .event_mask = .{ .SubstructureNotify = 1 },
        }) catch w.writeFailed();
        w.sink.QueryExtension(x11.present.name) catch w.writeFailed();
        const present, _ = w.source.readReplyFull(w.awaitReply(), .QueryExtension) catch |e|
            w.readFailed(e);
        if (present.present != .yes) errExit("the X server has no Present extension", .{});
        w.present_opcode = present.opcode_base;
        x11.present.queryVersion(&w.sink, w.present_opcode, 1, 0) catch w.writeFailed();
        _ = w.awaitReply();
        w.source.discardRemaining() catch |e| w.readFailed(e);
        w.wm_protocols = w.internAtom(.initComptime("WM_PROTOCOLS"));
        w.wm_delete_window = w.internAtom(.initComptime("WM_DELETE_WINDOW"));
        if (w.window_manager) w.awaitWindowManager();
    }

    /// Waits for the window manager to manage the screen, which it says with
    /// _NET_SUPPORTING_WM_CHECK on the root.
    fn awaitWindowManager(w: *Watcher) void {
        const check = w.internAtom(.initComptime("_NET_SUPPORTING_WM_CHECK"));
        deadline.waitFor("the window manager to manage the screen");
        while (true) {
            w.sink.GetProperty(w.root, .{
                .property = check,
                .type = .WINDOW,
                .offset = 0,
                .len = 1,
                .delete = false,
            }) catch w.writeFailed();
            const property, _ = w.source.readReplyHeader(w.awaitReply(), .GetProperty) catch |e|
                w.readFailed(e);
            w.source.discardRemaining() catch |e| w.readFailed(e);
            if (property.value_size_in_format_units != 0) break;
            server.checkRunning();
            sleepMs(5);
        }
        // the example's window is the only one it reparents
        if (w.window) |window| {
            errExit("the window manager reparented window {f} before the example started", .{
                window.id,
            });
        }
    }

    fn disconnect(w: *Watcher) void {
        x11.disconnect(w.io, w.stream_reader.stream);
    }

    fn internAtom(w: *Watcher, name: x11.Slice(u16, [*]const u8)) x11.Atom {
        w.sink.InternAtom(.{ .only_if_exists = false, .name = name }) catch w.writeFailed();
        const atom, _ = w.source.readReplyFull(w.awaitReply(), .InternAtom) catch |e|
            w.readFailed(e);
        return atom.atom;
    }

    /// Waits for the window to be mapped, then selects its presents.
    fn awaitMapped(w: *Watcher, example: *const Example) void {
        deadline.waitFor("the example's window to be mapped");
        while (w.window == null) {
            if (exited(example.pidfd)) errExit(
                "the example exited before creating its window",
                .{},
            );
            w.pump(5);
        }
        const id = w.window.?.id;
        // a window manager's frame gets its ConfigureNotify events instead of the root
        w.sink.ChangeWindowAttributes(id, .{ .event_mask = .{ .StructureNotify = 1 } }) catch
            w.writeFailed();
        while (true) {
            w.sink.GetWindowAttributes(id) catch w.writeFailed();
            const reply = w.awaitReply();
            const attributes, _ = w.source.readReplyFull(reply, .GetWindowAttributes) catch |e|
                w.readFailed(e);
            if (attributes.map_state == .viewable) break;
            if (exited(example.pidfd)) errExit("the example exited before mapping its window", .{});
            w.pump(5);
        }
        w.sink.GetGeometry(id.drawable()) catch w.writeFailed();
        const geometry, _ = w.source.readReplyFull(w.awaitReply(), .GetGeometry) catch |e|
            w.readFailed(e);
        w.window.?.width = geometry.width;
        w.window.?.height = geometry.height;
        x11.present.selectInput(
            &w.sink,
            w.present_opcode,
            w.present_eid,
            id,
            .{ .complete_notify = true },
        ) catch w.writeFailed();
        w.flush();
    }

    /// Selects the second window's presents, once it's created.
    fn awaitSecond(w: *Watcher, example: *const Example) void {
        deadline.waitFor("the example's second window");
        while (w.second == null) {
            if (exited(example.pidfd)) errExit("the example exited before its second window", .{});
            w.pump(5);
        }
        x11.present.selectInput(
            &w.sink,
            w.present_opcode,
            w.present_eid + 1,
            w.second.?.id,
            .{ .complete_notify = true },
        ) catch w.writeFailed();
        w.flush();
    }

    /// The presents into the window shown in one second.
    /// Waits for frame_count more presents to complete.
    fn awaitPresents(w: *Watcher) void {
        deadline.waitFor("the example to keep presenting");
        const start = w.complete_count;
        while (w.complete_count - start < frame_count) w.pump(-1);
    }

    /// The window's pixel as 0xRRGGBB, or null while part of the window is
    /// off the screen, or outside a window manager's frame that's yet to fit
    /// it, which GetImage can't read.
    fn pixel(w: *Watcher, at: enum { corner, center }) ?u24 {
        const window = w.window.?;
        w.sink.GetImage(.{
            .format = .z_pixmap,
            .drawable = window.id.drawable(),
            .x = @intCast(switch (at) {
                .corner => window.width - 1,
                .center => window.width / 2,
            }),
            .y = @intCast(switch (at) {
                .corner => window.height - 1,
                .center => window.height / 2,
            }),
            .width = 1,
            .height = 1,
            .plane_mask = 0xffffffff,
        }) catch w.writeFailed();
        const reply = w.awaitResult(.{ .match_error = true }) orelse return null;
        _ = w.source.readReplyHeader(reply, .GetImage) catch |e| w.readFailed(e);
        const size = w.source.replyRemainingSize();
        // depth 24's pixels have 32 bits
        if (size != 4) errExit("GetImage of one pixel gave {d} bytes", .{size});
        var bytes: [4]u8 = undefined;
        w.source.readReply(&bytes) catch |e| w.readFailed(e);
        return @truncate(std.mem.readInt(u32, &bytes, .little));
    }

    /// The way a window manager resizes it. It goes to the screen's top-left,
    /// since a window manager may have placed it where the new size runs off
    /// the screen, whose pixels GetImage can't read.
    fn resize(w: *Watcher, width: u16, height: u16) void {
        w.sink.ConfigureWindow(w.window.?.id, .{
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
        }) catch w.writeFailed();
        w.flush();
    }

    /// Asks the app to close the window with WM_DELETE_WINDOW, the way a
    /// window manager does, and waits for the X server to have sent it.
    fn close(w: *Watcher) void {
        const window = w.window.?.id;
        const data: [5]u32 = .{ @backingInt(w.wm_delete_window), 0, 0, 0, 0 };
        const event: x11.servermsg.ClientMessage = .{
            .kind = .ClientMessage,
            .format = 32,
            .sequence = 0,
            .window = window,
            .type = w.wm_protocols,
            .data = @bitCast(data),
        };
        w.sink.SendEvent(.{
            .propagate = false,
            .destination = window,
            .event_mask = .{},
            .event = std.mem.asBytes(&event),
        }) catch w.writeFailed();
        w.sink.GetInputFocus() catch w.writeFailed();
        _ = w.awaitReply();
        w.source.discardRemaining() catch |e| w.readFailed(e);
    }

    fn flush(w: *Watcher) void {
        w.stream_writer.interface.flush() catch w.writeFailed();
    }

    /// Handles events until the reply to the last request, whose header it
    /// returns.
    fn awaitReply(w: *Watcher) x11.servermsg.Reply {
        return w.awaitResult(.{ .match_error = false }).?;
    }

    /// As awaitReply, or null for a Match error to the last request, which
    /// the options allow.
    fn awaitResult(w: *Watcher, options: struct { match_error: bool }) ?x11.servermsg.Reply {
        w.flush();
        while (true) {
            const kind = w.source.readKind() catch |e| w.readFailed(e);
            if (kind == .Error and options.match_error) {
                const err = w.source.read2(.Error) catch |e| w.readFailed(e);
                if (err.code == .match and err.sequence == w.sink.sequence) return null;
                errExit("X11 error: {f}", .{err});
            }
            if (kind != .Reply) {
                w.handle(kind);
                continue;
            }
            const reply = w.source.read2(.Reply) catch |e| w.readFailed(e);
            if (reply.sequence != w.sink.sequence) errExit(
                "an X11 reply to request {d}, expected {d}",
                .{ reply.sequence, w.sink.sequence },
            );
            return reply;
        }
    }

    /// Waits up to timeout_ms for the X server, then handles what it sent.
    fn pump(w: *Watcher, timeout_ms: i32) void {
        var fds = [_]std.os.linux.pollfd{.{
            .fd = w.stream_reader.stream.socket.handle,
            .events = std.os.linux.POLL.IN,
            .revents = 0,
        }};
        switch (linux.poll(&fds, timeout_ms)) {
            .ready => |ready| if (ready == 0) return,
            .errno => |e| errExit("poll of the X11 socket failed, errno {d}", .{@backingInt(e)}),
        }
        const reader = &w.stream_reader.interface;
        reader.fillMore() catch |e| w.readFailed(e);
        while (reader.bufferedLen() > 0) {
            w.handle(w.source.readKind() catch |e| w.readFailed(e));
        }
    }

    fn handle(w: *Watcher, kind: x11.ServerMsgKind) void {
        switch (kind) {
            .CreateNotify => {
                const event = w.source.read2(.CreateNotify) catch |e| w.readFailed(e);
                // a window manager's own windows, or the app's, which it reparents
                if (w.window_manager) return;
                w.found(event.window, "created");
            },
            .ReparentNotify => {
                const event = w.source.read2(.ReparentNotify) catch |e| w.readFailed(e);
                if (!w.window_manager) errExit("an X11 ReparentNotify with no window manager", .{});
                // into its frame, or back to the root as it closes
                if (event.parent != w.root) w.found(event.window, "reparented");
            },
            .MapNotify => {
                const event = w.source.read2(.MapNotify) catch |e| w.readFailed(e);
                w.otherWindow(event.window, "MapNotify");
            },
            .UnmapNotify => {
                const event = w.source.read2(.UnmapNotify) catch |e| w.readFailed(e);
                w.otherWindow(event.window, "UnmapNotify");
            },
            .DestroyNotify => {
                const event = w.source.read2(.DestroyNotify) catch |e| w.readFailed(e);
                w.otherWindow(event.window, "DestroyNotify");
            },
            .ConfigureNotify => {
                const event = w.source.read2(.ConfigureNotify) catch |e| w.readFailed(e);
                for ([_]*?Window{ &w.window, &w.second }) |maybe| if (maybe.*) |*window| {
                    if (window.id != event.window) continue;
                    window.width = event.width;
                    window.height = event.height;
                    return;
                };
                w.otherWindow(event.window, "ConfigureNotify");
            },
            .MappingNotify => w.source.discardRemaining() catch |e| w.readFailed(e),
            .ClientMessage => {
                const event = w.source.read2(.ClientMessage) catch |e| w.readFailed(e);
                // clients' requests to the window manager, sent to the root
                if (!w.window_manager) errExit("an X11 ClientMessage with no window manager, " ++
                    "type atom {d}", .{@backingInt(event.type)});
            },
            .GenericEvent => {
                const event = w.source.read2(.GenericEvent) catch |e| w.readFailed(e);
                if (!event.isPresentCompleteNotify(w.present_opcode)) errExit(
                    "an unexpected X11 generic event {}",
                    .{event},
                );
                const complete = w.source.read3Full(.present_CompleteNotify) catch |e|
                    w.readFailed(e);
                w.expectWindow(complete.window, "Present CompleteNotify").completes += 1;
                w.complete_count += 1;
            },
            .Error => {
                const err = w.source.read2(.Error) catch |e| w.readFailed(e);
                errExit("X11 error: {f}", .{err});
            },
            else => errExit("an unexpected X11 {t}", .{kind}),
        }
    }

    /// The example's window, which is the only one the X server has with no
    /// window manager.
    fn found(w: *Watcher, id: x11.Window, how: []const u8) void {
        const slot = if (w.window) |window| slot: {
            if (window.id == id) return;
            if (!w.two_windows) errExit(
                "a second window {f} {s}, after {f}",
                .{ id, how, window.id },
            );
            if (w.second) |second| {
                if (second.id == id) return;
                errExit("a third window {f} {s}", .{ id, how });
            }
            break :slot &w.second;
        } else &w.window;
        slot.* = .{ .id = id, .width = 0, .height = 0, .completes = 0 };
    }

    /// Ignores a window manager's windows, and the example's own events but
    /// its size.
    fn otherWindow(w: *const Watcher, id: x11.Window, event: []const u8) void {
        if (w.window_manager) return;
        if (w.window) |window| if (window.id == id) return;
        if (w.second) |second| if (second.id == id) return;
        errExit("an X11 {s} for window {f}, which isn't the example's", .{ event, id });
    }

    fn expectWindow(w: *Watcher, id: x11.Window, event: []const u8) *Window {
        if (w.window) |*window| if (window.id == id) return window;
        if (w.second) |*second| if (second.id == id) return second;
        errExit("an X11 {s} for window {f}, which isn't the example's", .{ event, id });
    }

    fn readFailed(w: *const Watcher, e: error{ ReadFailed, EndOfStream, Protocol }) noreturn {
        switch (e) {
            error.ReadFailed => errExit("reading from the X server failed with {t}", .{
                w.stream_reader.err.?,
            }),
            error.EndOfStream => errExit("the X server closed the connection", .{}),
            // zigx logs how
            error.Protocol => errExit("the X server broke the protocol", .{}),
        }
    }

    fn writeFailed(w: *const Watcher) noreturn {
        errExit("writing to the X server failed with {t}", .{w.stream_writer.err.?});
    }
};

fn swayMode(
    path: [:0]const u8,
    name: Name,
    gpu: Presenting,
    parent: std.process.Environ,
) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    _ = expectWaylandPresenting(gpu);
    checkShared(&example);
    deadline.waitFor("sway to tile the window to its output's 1280x720");
    while (!logHas("info(sop): resized window main to 1280x720")) {
        if (exited(example.pidfd)) errExit("the example exited before sway resized it", .{});
        sleepMs(5);
    }
    // the window fills the output, so its corner is the output's
    deadline.waitFor("the example's frame in the window");
    while (!frameShown(name, swayPixel(parent, 1279, 719), sway_background)) {
        if (exited(example.pidfd)) errExit("the example exited before its frame showed", .{});
        sleepMs(5);
    }
    if (name == .triangle and swayPixel(parent, 640, 360) == triangle_background) errExit(
        "no triangle at the window's center",
        .{},
    );
    // As on X11. sway logs each presentation feedback's answer.
    awaitFrames(&example, "the example to keep presenting", &swayPresented);
    server.swayCommand("kill");
    expectExit(&example);
}

const sway_background = 0x3f3f3f;

/// Expects the example's window, once attached, to present through the most
/// the GPU and the Wayland server both take, and returns it.
fn expectWaylandPresenting(gpu: Presenting) Presenting {
    const presenting: Presenting = switch (gpu) {
        .shm => .shm,
        .dmabufs => presenting: {
            const compositor = probeCompositor();
            const main_device = compositor.main_device orelse break :presenting .shm;
            if (onOtherGpu()) break :presenting .shm;
            if (!compositor.syncobj or !syncobjTimelines(main_device)) break :presenting .dmabufs;
            break :presenting .explicit_sync;
        },
        .explicit_sync => unreachable,
    };
    expectLog(switch (presenting) {
        .shm => "presenting through wl_shm\n",
        .dmabufs => "presenting through dma-bufs\n",
        .explicit_sync => "presenting through dma-bufs with explicit sync\n",
    });
    return presenting;
}

/// Whether sop said the example's GPU isn't the one the display server named,
/// which only a machine of more than one render node can have.
fn onOtherGpu() bool {
    if (!logHas("isn't the GPU the display server said it uses")) return false;
    var count: usize = 0;
    for (render_minor_start..render_minor_end) |minor| {
        if (renderNode(@intCast(minor)) != null) count += 1;
    }
    if (count < 2) errExit(
        "sop said the example's GPU isn't the display server's, on a machine of {d} render nodes",
        .{count},
    );
    return true;
}

/// Whether the render node of the GPU whose DRM device the main device is has
/// syncobj timelines, which sop needs for explicit sync.
fn syncobjTimelines(main_device: u64) bool {
    const device = DevT.decode(main_device);
    const major = device.major;
    const minor = device.minor;
    const gpu = sysfsDevice(major, minor);
    const render_minor = for (render_minor_start..render_minor_end) |render_minor| {
        if (renderNode(@intCast(render_minor)) == null) continue;
        const node = sysfsDevice(major, @intCast(render_minor));
        if (node.dev == gpu.dev and node.ino == gpu.ino) break render_minor;
    } else errExit("the main device {d}:{d}'s GPU has no render node", .{ major, minor });
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/dev/dri/renderD{d}", .{render_minor}, 0) catch
        unreachable;
    const fd = switch (linux.open(.cwd, path, .{ .ACCMODE = .RDWR }, 0)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    defer linux.close(.flush_unreachable, fd);
    var cap: extern struct { capability: u64, value: u64 } = .{ .capability = 0x14, .value = 0 };
    return switch (drmIoctl(fd, 0x0c, @TypeOf(cap), &cap)) {
        .SUCCESS => cap.value != 0,
        // a kernel before Linux 5.2, which doesn't know DRM_CAP_SYNCOBJ_TIMELINE
        .INVAL => false,
        else => |e| errExit("DRM_IOCTL_GET_CAP on {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
}

fn drmIoctl(fd: std.os.linux.fd_t, comptime nr: u8, comptime T: type, arg: *T) std.os.linux.E {
    const request = std.os.linux.IOCTL.IOWR('d', nr, T);
    while (true) {
        const errno = std.os.linux.errno(std.os.linux.ioctl(fd, request, @intFromPtr(arg)));
        if (errno != .INTR) return errno;
    }
}

const DrmTimelineArray = extern struct {
    handles: u64,
    points: u64,
    count_handles: u32,
    flags: u32,
};

/// A device number, as linux-dmabuf's main_device encodes it.
const DevT = struct {
    major: u32,
    minor: u32,

    fn decode(dev: u64) DevT {
        return .{
            .major = @intCast(((dev >> 8) & 0xfff) | ((dev >> 32) & 0xfffff000)),
            .minor = @intCast((dev & 0xff) | ((dev >> 12) & 0xffffff00)),
        };
    }
};

/// The sysfs device of DRM node major:minor, which its GPU's nodes share.
fn sysfsDevice(major: u32, minor: u32) struct { dev: u64, ino: u64 } {
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/sys/dev/char/{d}:{d}/device", .{
        major,
        minor,
    }, 0) catch unreachable;
    var statx: std.os.linux.Statx = undefined;
    while (true) switch (std.os.linux.errno(std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        path,
        0,
        .{ .INO = true },
        &statx,
    ))) {
        .SUCCESS => break,
        .INTR => continue,
        else => |e| errExit("statx of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    return .{ .dev = @as(u64, statx.dev_major) << 32 | statx.dev_minor, .ino = statx.ino };
}

/// What the Wayland server advertises that decides how sop presents.
const Compositor = struct {
    /// linux-dmabuf's, from version 4, unless 0.
    main_device: ?u64,
    /// wp_linux_drm_syncobj_manager_v1.
    syncobj: bool,
};

/// Reads the Wayland server's globals, and linux-dmabuf's main device, as a
/// client of the test's own, apart from the display package the example
/// reads them with.
fn probeCompositor() Compositor {
    var client: Client = .connect();
    defer linux.close(.socket, client.socket);
    client.send(1, wl_display_get_registry, &.{probe_registry});
    client.send(1, wl_display_sync, &.{probe_globals_done});
    var dmabuf: ?struct { name: u32, version: u32 } = null;
    var syncobj = false;
    while (client.next(probe_globals_done)) |event| {
        if (event.sender != probe_registry) continue;
        const interface = Client.string(event.args[4..]);
        const version = Fake.argU32(event.args, 8 + std.mem.alignForward(usize, interface.len + 1, 4));
        if (std.mem.eql(u8, interface, "zwp_linux_dmabuf_v1")) {
            dmabuf = .{ .name = Fake.argU32(event.args, 0), .version = version };
        }
        if (std.mem.eql(u8, interface, "wp_linux_drm_syncobj_manager_v1")) syncobj = true;
    }
    const found = dmabuf orelse return .{ .main_device = null, .syncobj = syncobj };
    if (found.version < 4) return .{ .main_device = null, .syncobj = syncobj };
    client.bind(found.name, "zwp_linux_dmabuf_v1", 4, probe_dmabuf);
    client.send(probe_dmabuf, zwp_linux_dmabuf_v1_get_default_feedback, &.{probe_feedback});
    client.send(1, wl_display_sync, &.{probe_feedback_done});
    var main_device: ?u64 = null;
    while (client.next(probe_feedback_done)) |event| {
        if (event.sender != probe_feedback or event.opcode != zwp_linux_dmabuf_feedback_v1_main_device) {
            continue;
        }
        const size = Fake.argU32(event.args, 0);
        if (size != @sizeOf(u64)) errExit("a main device of {d} bytes", .{size});
        main_device = std.mem.readInt(u64, event.args[4..][0..8], .little);
    }
    const device = main_device orelse errExit("linux-dmabuf's feedback had no main device", .{});
    // none, as sop takes it: KWin 5.27's virtual backend names device 0
    return .{ .main_device = if (device == 0) null else device, .syncobj = syncobj };
}

const probe_registry = 2;
const probe_globals_done = 3;
const probe_dmabuf = 4;
const probe_feedback = 5;
const probe_feedback_done = 6;

/// A Wayland connection to the server, for probeCompositor.
const Client = struct {
    socket: std.os.linux.fd_t,
    buffer: [8192]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    const Event = struct { sender: u32, opcode: u16, args: []const u8 };

    fn connect() Client {
        const socket = switch (linux.socket(.unix_stream, .{})) {
            .fd => |fd| fd,
            .errno => |e| errExit("socket failed, errno {d}", .{@backingInt(e)}),
        };
        var path: [temp_dir.path_size + 64]u8 = undefined;
        const address = linux.UnixAddress.init(std.fmt.bufPrint(&path, "{s}/{s}", .{
            server.runtime_dir.slice(),
            server.waylandDisplay(),
        }) catch unreachable) orelse errExit("the socket path is too long", .{});
        switch (linux.connect(.unix, socket, &address)) {
            .SUCCESS => {},
            else => |e| errExit("connect to the Wayland server failed, errno {d}", .{@backingInt(e)}),
        }
        return .{ .socket = socket };
    }

    fn send(client: *Client, object: u32, opcode: u16, args: []const u32) void {
        sendMessage(client.socket, object, opcode, std.mem.sliceAsBytes(args));
    }

    fn bind(client: *Client, name: u32, interface: []const u8, version: u32, id: u32) void {
        var args: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&args);
        writer.writeInt(u32, name, .little) catch unreachable;
        writer.writeInt(u32, @intCast(interface.len + 1), .little) catch unreachable;
        writer.writeAll(interface) catch unreachable;
        writer.splatByteAll(0, std.mem.alignForward(usize, interface.len + 1, 4) - interface.len) catch
            unreachable;
        writer.writeInt(u32, version, .little) catch unreachable;
        writer.writeInt(u32, id, .little) catch unreachable;
        sendMessage(client.socket, probe_registry, wl_registry_bind, writer.buffered());
    }

    /// The next event, or null at the callback's done. Its arguments are
    /// valid until the next call.
    fn next(client: *Client, callback: u32) ?Event {
        while (client.end - client.start < 8) client.fill();
        const sender = std.mem.readInt(u32, client.buffer[client.start..][0..4], .little);
        const word = std.mem.readInt(u32, client.buffer[client.start + 4 ..][0..4], .little);
        const size = word >> 16;
        if (size < 8 or size % 4 != 0) errExit("a Wayland event of {d} bytes", .{size});
        while (client.end - client.start < size) client.fill();
        const args = client.buffer[client.start + 8 .. client.start + size];
        client.start += size;
        const opcode: u16 = @truncate(word);
        if (sender == 1 and opcode == wl_display_error) errExit(
            "the Wayland server sent the probe error {d} on object {d}: {s}",
            .{ Fake.argU32(args, 4), Fake.argU32(args, 0), string(args[8..]) },
        );
        if (sender == callback) return null;
        return .{ .sender = sender, .opcode = opcode, .args = args };
    }

    /// Closes the fds that come, such as linux-dmabuf's format table.
    fn fill(client: *Client) void {
        std.mem.copyForwards(u8, &client.buffer, client.buffer[client.start..client.end]);
        client.end -= client.start;
        client.start = 0;
        if (client.end == client.buffer.len) errExit("a Wayland event over {d} bytes", .{
            client.buffer.len,
        });
        var fds: [4]std.os.linux.fd_t = undefined;
        const received = switch (linux.recvWithFds(client.socket, client.buffer[client.end..], &fds, 0)) {
            .received => |received| received,
            .errno => |e| errExit("recvmsg from the Wayland server failed, errno {d}", .{@backingInt(e)}),
        };
        if (received.fds_truncated) errExit(
            "the Wayland server sent over {d} fds at once",
            .{fds.len},
        );
        for (fds[0..received.fds_count]) |fd| linux.close(.memfd, fd);
        if (received.size == 0) errExit("the Wayland server closed the probe's connection", .{});
        client.end += received.size;
    }

    /// A string argument's text, without its NUL.
    fn string(args: []const u8) []const u8 {
        const size = Fake.argU32(args, 0);
        if (size == 0 or 4 + size > args.len) errExit("a string of {d} bytes in {d}", .{
            size,
            args.len,
        });
        return args[4..][0 .. size - 1];
    }
};

fn gnomeMode(path: [:0]const u8, gpu: Presenting, parent: std.process.Environ) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    _ = expectWaylandPresenting(gpu);
    checkShared(&example);
    // As on X11. GNOME Shell logs each presentation feedback's answer.
    awaitFrames(&example, "the example to keep presenting", &gnomePresented);
    server.gnomeEval(parent,
        \\global.get_window_actors().forEach(a =>
        \\    a.meta_window.move_resize_frame(false, 0, 0, 800, 600))
    );
    deadline.waitFor("sop to resize the window to 800x600");
    while (!logHas("info(sop): resized window main to 800x600")) {
        if (exited(example.pidfd)) errExit("the example exited before the resize", .{});
        sleepMs(5);
    }
    server.gnomeEval(parent,
        \\global.get_window_actors().forEach(a =>
        \\    a.meta_window.delete(global.get_current_time()))
    );
    expectExit(&example);
}

fn kwinMode(path: [:0]const u8, gpu: Presenting, parent: std.process.Environ) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    const presenting = expectWaylandPresenting(gpu);
    checkShared(&example);
    // As on X11. KWin logs each frame callback's answer.
    awaitFrames(&example, "the example to keep showing frames", &kwinShown);
    // KWin's QPainter renderer can fail dma-bufs of modifiers it advertised
    if (presenting != .shm and logHas("dma-bufs, so sop restarts without them")) {
        expectLog("presenting through wl_shm\n");
    }
    server.kwinScript(parent, kwin_windows ++
        \\for (const c of windows)
        \\    c.frameGeometry = {x: 0, y: 0, width: 800, height: 600};
    );
    deadline.waitFor("sop to resize the window to 800x600");
    while (!logHas("info(sop): resized window main to 800x600")) {
        if (exited(example.pidfd)) errExit("the example exited before the resize", .{});
        sleepMs(5);
    }
    server.kwinScript(parent, kwin_windows ++ "for (const c of windows) c.closeWindow();");
    expectExit(&example);
}

/// KWin 6 renamed clientList to windowList.
const kwin_windows = "const windows = (workspace.windowList || workspace.clientList).call(workspace);\n";

/// The output's pixel as 0xRRGGBB, which grim reads from sway.
fn swayPixel(parent: std.process.Environ, x: u16, y: u16) u24 {
    var geometry: [32:0]u8 = undefined;
    var dir_variable: [temp_dir.path_size + 32:0]u8 = undefined;
    var display_variable: [64:0]u8 = undefined;
    const env = [_:null]?[*:0]const u8{
        (std.fmt.bufPrintSentinel(&dir_variable, "XDG_RUNTIME_DIR={s}", .{
            server.runtime_dir.slice(),
        }, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&display_variable, "WAYLAND_DISPLAY={s}", .{
            server.waylandDisplay(),
        }, 0) catch unreachable).ptr,
        null,
    };
    const argv = [_:null]?[*:0]const u8{
        "grim",
        "-g",
        (std.fmt.bufPrintSentinel(&geometry, "{d},{d} 1x1", .{ x, y }, 0) catch unreachable).ptr,
        "-t",
        "ppm",
        "-",
    };
    const output = switch (linux.memfdCreate("grim output", .{})) {
        .fd => |fd| fd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.memfd, output);
    const path = parent.getPosix("PATH") orelse errExit("no PATH to find grim in", .{});
    const grim = switch (linux.clone(.fork_pidfd, .{ .exit_signal = .CHLD })) {
        .child => execTool(output, path, &argv, &env),
        .parent => |parent_of| parent_of,
        .parent_errno => |e| errExit("clone failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.pidfd, grim.pidfd);
    deadline.waitFor("grim to read a pixel");
    switch (linux.waitid(grim.pidfd, .reap)) {
        .exit => |exit| switch (exit) {
            .exited => |code| if (code != 0) errExit("grim exited with {d}", .{code}),
            else => errExit("grim ended with {any}", .{exit}),
        },
        .errno => |e| errExit("waitid on grim failed, errno {d}", .{@backingInt(e)}),
    }
    var buffer: [64]u8 = undefined;
    const ppm = switch (linux.preadAll(output, &buffer, 0)) {
        .full => errExit("grim's one pixel is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |fail| errExit("read of grim's output failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
    // a binary PPM ends with its pixels, 3 bytes each
    if (!std.mem.startsWith(u8, ppm, "P6\n") or ppm.len < 6) errExit(
        "grim wrote '{s}', not a PPM",
        .{ppm},
    );
    return std.mem.readInt(u24, ppm[ppm.len - 3 ..][0..3], .big);
}

/// In the forked child: only syscalls. Runs a tool with its stdout in output
/// and its stderr in the example's log.
fn execTool(
    output: std.os.linux.fd_t,
    path_list: []const u8,
    argv: [*:null]const ?[*:0]const u8,
    env: [*:null]const ?[*:0]const u8,
) noreturn {
    for ([_][2]std.os.linux.fd_t{ .{ output, 1 }, .{ log, 2 } }) |pair| {
        const e = linux.dup2(pair[0], pair[1]);
        if (e != .SUCCESS) childExit("dup2", e);
    }
    childExit("execve", linux.execve(
        .search,
        .{ .file = argv[0].?, .path_list = path_list },
        argv,
        env,
    ));
}

fn wayland(path: [:0]const u8, parent: std.process.Environ) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    checkShared(&example);
    // headless weston has no input to close the window with
    server_running = false;
    server.stop();
    _ = reapExample(&example);
    awaitSopExit(&example.sop);
    expectLog("the display server closed the connection");
}

fn x11TwoWindows(path: [:0]const u8, io: std.Io, parent: std.process.Environ) void {
    var watcher: Watcher = undefined;
    watcher.connect(io, parent);
    watcher.two_windows = true;
    var example = startExampleWithArgs(path, parent, &.{}, &.{"--two-windows"});
    awaitCreated(&example);
    awaitSecondAttached(&example);
    watcher.awaitMapped(&example);
    watcher.awaitSecond(&example);
    deadline.waitFor("both windows to keep presenting");
    const first_start = watcher.window.?.completes;
    const second_start = watcher.second.?.completes;
    while (watcher.window.?.completes - first_start < frame_count or
        watcher.second.?.completes - second_start < frame_count) watcher.pump(-1);
    watcher.close();
    switch (reapExample(&example)) {
        .exited => |code| if (code != 0) errExit("the example exited with {d}", .{code}),
        else => |exit| errExit("the example ended with {any}", .{exit}),
    }
    awaitSopExit(&example.sop);
    watcher.disconnect();
}

fn waylandTwoWindows(path: [:0]const u8, parent: std.process.Environ) void {
    var example = startExampleWithArgs(path, parent, &.{}, &.{"--two-windows"});
    awaitCreated(&example);
    awaitSecondAttached(&example);
    // headless weston has no input to close the windows with
    server_running = false;
    server.stop();
    _ = reapExample(&example);
    awaitSopExit(&example.sop);
    expectLog("the display server closed the connection");
}

fn awaitSecondAttached(example: *const Example) void {
    deadline.waitFor("sop to attach the second window");
    while (!logHas("info(sop): attached window second ")) {
        if (exited(example.pidfd)) errExit("the example exited before its second window", .{});
        sleepMs(5);
    }
}

fn sopKilled(path: [:0]const u8, parent: std.process.Environ) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    signalWeston(.STOP);
    for (2..5) |attached| {
        signal(example.sop.pidfd, .KILL, "sop");
        awaitRestarted(&example, attached);
    }
    expectLog("sop was killed by signal 9, restarting sop");
    signal(example.sop.pidfd, .KILL, "sop");
    awaitGaveUp(&example);
    signalWeston(.CONT);
    expectDialogExit(&example);
}

fn sopKilledLoading(path: [:0]const u8, parent: std.process.Environ) void {
    var lib: temp_dir.TempDir = .create();
    var fifo: [temp_dir.path_size + 32:0]u8 = undefined;
    switch (std.os.linux.errno(std.os.linux.mknodat(
        std.os.linux.AT.FDCWD,
        std.fmt.bufPrintSentinel(&fifo, "{s}/libvulkan.so.1", .{lib.slice()}, 0) catch
            unreachable,
        std.os.linux.S.IFIFO | 0o600,
        0,
    ))) {
        .SUCCESS => {},
        else => |e| errExit("mknodat of the FIFO failed, errno {d}", .{@backingInt(e)}),
    }
    var variable: [temp_dir.path_size + 32:0]u8 = undefined;
    var example = startExample(path, parent, &.{
        (std.fmt.bufPrintSentinel(&variable, "LD_LIBRARY_PATH={s}", .{lib.slice()}, 0) catch
            unreachable).ptr,
    });
    var killed: ?std.os.linux.pid_t = null;
    for (0..4) |_| {
        deadline.waitFor("sop to load Vulkan");
        const sop = while (true) {
            if (exited(example.pidfd)) errExit("the example exited while sop loaded Vulkan", .{});
            if (findSop(&example, killed)) |sop| {
                var buffer: [64]u8 = undefined;
                if (readProc(&buffer, "/proc/{d}/wchan", .{sop.pid})) |wchan| {
                    if (std.mem.eql(u8, wchan, "wait_for_partner")) break sop;
                }
                linux.close(.pidfd, sop.pidfd);
            }
            sleepMs(5);
        };
        signal(sop.pidfd, .KILL, "sop");
        linux.close(.pidfd, sop.pidfd);
        killed = sop.pid;
    }
    awaitGaveUp(&example);
    expectDialogExit(&example);
    lib.remove();
}

/// sop waits in std.os.linux.poll, which makes ppoll on aarch64, since it has
/// no poll syscall.
const poll_syscall: std.os.linux.SYS = if (@hasField(std.os.linux.SYS, "poll")) .poll else .ppoll;
/// poll_syscall as /proc/<pid>/syscall starts with it.
const poll_number = std.fmt.comptimePrint("{d}", .{@backingInt(poll_syscall)});

/// trace_header: what sop prints before its stack.
fn sopCrash(
    path: [:0]const u8,
    parent: std.process.Environ,
    sig: std.os.linux.SIG,
    trace_header: []const u8,
) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    // stopped, weston shows no frames, so the app asks for none and sop stays
    // in its own code, which its trace unwinds, instead of the driver's
    signalWeston(.STOP);
    // waiting for the app: while the driver makes the device, it can have its
    // own SIGSEGV handler in place
    deadline.waitFor("sop to wait for the app");
    // by its syscall, not its wchan, which names whichever of the kernel's
    // poll functions it wasn't built to inline: poll_schedule_timeout on
    // some kernels, do_sys_poll on others
    while (true) {
        if (exited(example.sop.pidfd)) errExit("sop exited before it waited for the app", .{});
        var buffer: [256]u8 = undefined;
        const syscall = readProc(&buffer, "/proc/{d}/syscall", .{example.sop.pid}) orelse
            errExit("sop exited before it waited for the app", .{});
        // "running" when sop isn't blocked, which doesn't match
        if (std.mem.eql(u8, std.mem.sliceTo(syscall, ' '), poll_number)) break;
        sleepMs(5);
    }
    // no core dump, which holds the GBs the driver maps, and which some
    // systems copy elsewhere, slowly
    const no_core: std.os.linux.rlimit = .{ .cur = 0, .max = 0 };
    switch (std.os.linux.errno(std.os.linux.prlimit(example.sop.pid, .CORE, &no_core, null))) {
        .SUCCESS => {},
        else => |e| errExit("prlimit of sop's core dump size failed, errno {d}", .{@backingInt(e)}),
    }
    // to its main thread, since one to the process can go to a driver's
    switch (std.os.linux.errno(std.os.linux.tgkill(example.sop.pid, example.sop.pid, sig))) {
        .SUCCESS => {},
        else => |e| errExit("tgkill of sop failed, errno {d}", .{@backingInt(e)}),
    }
    awaitRestarted(&example, 2);
    signal(example.pidfd, .TERM, "the example");
    _ = reapExample(&example);
    // sop prints the trace, then dies of SIGABRT
    for ([_][]const u8{
        "sop was killed by signal 6",
        "restarting sop",
        trace_header,
        "in libcMain (sop)",
        "in _start (sop)",
    }) |expected| expectLog(expected);
    signalWeston(.CONT);
}

fn sopSignals(path: [:0]const u8, parent: std.process.Environ) void {
    // the clone in startExample copies this thread's mask and the process's
    // actions; SIGCHLD stays, since vow waits for sop
    const all = std.os.linux.sigfillset();
    var old_mask: std.os.linux.sigset_t = undefined;
    switch (std.os.linux.errno(std.os.linux.sigprocmask(
        std.os.linux.SIG.BLOCK,
        &all,
        &old_mask,
    ))) {
        .SUCCESS => {},
        else => |e| errExit("sigprocmask failed, errno {d}", .{@backingInt(e)}),
    }
    const ignore: std.os.linux.Sigaction = .{
        .handler = .{ .handler = std.os.linux.SIG.IGN },
        .mask = std.os.linux.sigemptyset(),
        .flags = 0,
    };
    const signals = comptime std.enums.values(std.os.linux.SIG);
    var old_actions: [signals.len]std.os.linux.Sigaction = undefined;
    for (signals, &old_actions) |sig, *old| {
        if (sig == .KILL or sig == .STOP or sig == .CHLD) continue;
        switch (std.os.linux.errno(std.os.linux.sigaction(sig, &ignore, old))) {
            .SUCCESS => {},
            else => |e| errExit("sigaction of signal {d} failed, errno {d}", .{
                @backingInt(sig),
                @backingInt(e),
            }),
        }
    }
    var example = startExample(path, parent, &.{});
    for (signals, &old_actions) |sig, *old| {
        if (sig == .KILL or sig == .STOP or sig == .CHLD) continue;
        switch (std.os.linux.errno(std.os.linux.sigaction(sig, old, null))) {
            .SUCCESS => {},
            else => |e| errExit("sigaction to restore signal {d} failed, errno {d}", .{
                @backingInt(sig),
                @backingInt(e),
            }),
        }
    }
    switch (std.os.linux.errno(std.os.linux.sigprocmask(
        std.os.linux.SIG.SETMASK,
        &old_mask,
        null,
    ))) {
        .SUCCESS => {},
        else => |e| errExit("sigprocmask to restore failed, errno {d}", .{@backingInt(e)}),
    }
    awaitCreated(&example);
    var buffer: [4096]u8 = undefined;
    const status = readProc(&buffer, "/proc/{d}/status", .{example.sop.pid}) orelse
        errExit("sop exited", .{});
    const blocked = statusMask(status, "SigBlk:");
    if (blocked != 0) errExit("sop has signals 0x{x} blocked", .{blocked});
    const ignored = statusMask(status, "SigIgn:");
    const want_ignored = signalMask(&.{ .HUP, .INT, .QUIT, .PIPE, .TERM, .TSTP });
    if (ignored != want_ignored) errExit("sop ignores signals 0x{x}, not 0x{x}", .{
        ignored,
        want_ignored,
    });
    const caught = statusMask(status, "SigCgt:");
    const want_caught = signalMask(&.{ .ILL, .ABRT, .BUS, .FPE, .SEGV, proto.stack_signal });
    if (caught & want_caught != want_caught) errExit(
        "sop catches signals 0x{x}, not all of 0x{x}",
        .{ caught, want_caught },
    );
    signal(example.pidfd, .KILL, "the example");
    _ = reapExample(&example);
}

/// A signal mask line of /proc/<pid>/status, such as SigBlk.
fn statusMask(status: []const u8, comptime name: []const u8) u64 {
    const start = std.mem.indexOf(u8, status, "\n" ++ name ++ "\t") orelse
        errExit("/proc's status has no {s}", .{name});
    const hex_start = start + name.len + 2;
    const hex_end = std.mem.indexOfScalarPos(u8, status, hex_start, '\n') orelse status.len;
    return std.fmt.parseInt(u64, status[hex_start..hex_end], 16) catch
        errExit("/proc's status has {s} {s}", .{ name, status[hex_start..hex_end] });
}

fn signalMask(signals: []const std.os.linux.SIG) u64 {
    var mask: u64 = 0;
    for (signals) |sig| mask |= @as(u64, 1) << @intCast(@backingInt(sig) - 1);
    return mask;
}

fn waylandFake(path: [:0]const u8, name: Name, parent: std.process.Environ) void {
    var fake: Fake = .listen(.{});
    var example = startExample(path, parent, &.{});
    fake.accept();
    fake.handleUntil(.wl_surface, wl_surface_commit);
    fake.configure(1000, 700, 1);
    const first = fake.frame();
    fake.checkFrame(name, first);
    fake.frameEachBuffer(first, name);
    fake.present();
    // the app asks for the next frame's feedback before it wakes sop
    fake.handleUntil(.wp_presentation, wp_presentation_feedback);
    awaitCreated(&example);
    checkShared(&example);
    fake.send(first, wl_buffer_release, &.{});
    const next = fake.frame();
    if (next != first) errExit("the frame after one in each buffer came in buffer {d}, " ++
        "not the released {d}", .{ next, first });
    fake.configure(800, 600, 2);
    fake.send(fake.find(.xdg_toplevel), xdg_toplevel_close, &.{});
    fake.awaitHangUp();
    expectExit(&example);
    expectLog("info(sop): resized window main to 800x600");
}

fn waylandFakeRestart(path: [:0]const u8, parent: std.process.Environ) void {
    var fake: Fake = .listen(.{});
    var example = startExample(path, parent, &.{});
    fake.accept();
    fake.handleUntil(.wl_surface, wl_surface_commit);
    fake.configure(1000, 700, 1);
    _ = fake.frame();
    fake.present();
    _ = fake.frame();
    const held = fake.feedbacks.pop();
    awaitCreated(&example);
    signal(example.sop.pidfd, .KILL, "sop");
    awaitRestarted(&example, 2);
    // the new sop's first frame
    _ = fake.frame();
    fake.presented(held);
    const ping_serial = 7;
    fake.send(fake.find(.xdg_wm_base), xdg_wm_base_ping, &.{ping_serial});
    const asked = fake.feedbacks.count;
    const pong = fake.handleUntilArgs(.xdg_wm_base, xdg_wm_base_pong);
    if (fake.feedbacks.count != asked) errExit(
        "the app drew a frame when the killed sop's frame's feedback was answered",
        .{},
    );
    const serial = Fake.argU32(pong, 0);
    if (serial != ping_serial) errExit("the app ponged serial {d}, not {d}", .{
        serial,
        ping_serial,
    });
    fake.present();
    _ = fake.frame();
    fake.send(fake.find(.xdg_toplevel), xdg_toplevel_close, &.{});
    fake.awaitHangUp();
    expectExit(&example);
    const attached = std.mem.count(u8, readLog(), "info(sop): attached window main ");
    if (attached != 2) errExit("sop attached the window {d} times, not 2", .{attached});
}

fn waylandFakeRefused(path: [:0]const u8, name: Name, parent: std.process.Environ) void {
    for (render_minor_start..render_minor_end) |minor| {
        const device = renderNode(@intCast(minor)) orelse continue;
        var fake: Fake = .listen(.{ .dmabuf = .{ .main_device = device, .make = false } });
        defer fake.deinit();
        var example = startExample(path, parent, &.{});
        fake.accept();
        fake.handleUntil(.wl_surface, wl_surface_commit);
        fake.configure(1000, 700, 1);
        fake.checkFrame(name, fake.frame());
        const refused = fake.refused != 0;
        if (refused) {
            expectLog("dma-bufs, so sop restarts without them");
            fake.present();
            fake.checkFrame(name, fake.frame());
        }
        fake.send(fake.find(.xdg_toplevel), xdg_toplevel_close, &.{});
        fake.awaitHangUp();
        expectExit(&example);
        if (refused) return;
    }
    errExit(
        "sop gave the fake compositor no dma-bufs with any render node as its main device, " ++
            "of its {d} modifiers",
        .{Fake.fake_modifiers.len},
    );
}

fn waylandFakeExplicitSync(path: [:0]const u8, parent: std.process.Environ) void {
    for (render_minor_start..render_minor_end) |minor| {
        const device = renderNode(@intCast(minor)) orelse continue;
        var fake: Fake = .listen(.{ .dmabuf = .{ .main_device = device, .make = true } });
        defer fake.deinit();
        fake.hold_releases = true;
        var example = startExample(path, parent, &.{});
        fake.accept();
        fake.handleUntil(.wl_surface, wl_surface_commit);
        fake.configure(1000, 700, 1);
        const first = fake.frame();
        // a wl_shm frame, from a GPU that isn't the node's
        if (!Fake.isMade(first)) {
            fake.send(fake.find(.xdg_toplevel), xdg_toplevel_close, &.{});
            fake.awaitHangUp();
            expectExit(&example);
            continue;
        }
        expectLog("presenting through dma-bufs with explicit sync\n");
        fake.frameEachBuffer(first, null);
        fake.present();
        // the app asks for the next frame's feedback before it wakes sop,
        // whose frame then waits for a buffer's release point
        fake.handleUntil(.wp_presentation, wp_presentation_feedback);
        fake.signalHeld();
        const next = fake.frame();
        if (next != first) errExit("the frame after one in each buffer came in buffer {d}, " ++
            "not {d}, whose release point was signaled first", .{ next, first });
        fake.present();
        const made_before_resize = fake.made_total;
        fake.configure(800, 600, 2);
        var resized = fake.frame();
        if (!Fake.isMade(resized)) errExit(
            "the frame after the resize came in a wl_shm buffer",
            .{},
        );
        // a frame the app drew before it took the configure
        if (fake.made_serials[resized - Fake.server_id_start] < made_before_resize) {
            fake.present();
            resized = fake.frame();
            if (!Fake.isMade(resized)) {
                errExit("the frame after the resize came in a wl_shm buffer", .{});
            }
        }
        if (fake.made_serials[resized - Fake.server_id_start] < made_before_resize) errExit(
            "the frame after the resize came in buffer {d}, made before the resize",
            .{resized},
        );
        fake.present();
        fake.send(fake.find(.xdg_toplevel), xdg_toplevel_close, &.{});
        fake.awaitHangUp();
        expectExit(&example);
        expectLog("info(sop): resized window main to 800x600");
        return;
    }
    errExit(
        "sop gave the fake compositor no dma-bufs with any render node as its main device, " ++
            "of its {d} modifiers",
        .{Fake.fake_modifiers.len},
    );
}

const render_minor_start = 128;
const render_minor_end = 256;

/// /dev/dri/renderD<minor>'s device number, encoded as linux-dmabuf's
/// main_device, or null without it.
fn renderNode(minor: u8) ?u64 {
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/dev/dri/renderD{d}", .{minor}, 0) catch
        unreachable;
    var statx: std.os.linux.Statx = undefined;
    while (true) switch (std.os.linux.errno(std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        path,
        0,
        .{ .TYPE = true },
        &statx,
    ))) {
        .SUCCESS => break,
        .INTR => continue,
        .NOENT => return null,
        else => |e| errExit("statx of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    const major: u64 = statx.rdev_major;
    const node_minor: u64 = statx.rdev_minor;
    return (major & 0xfffff000) << 32 | (major & 0xfff) << 8 |
        (node_minor & 0xffffff00) << 12 | (node_minor & 0xff);
}

fn expectExit(example: *Example) void {
    switch (reapExample(example)) {
        .exited => |code| if (code != 0) errExit("the example exited with {d}", .{code}),
        else => |exit| errExit("the example ended with {any}", .{exit}),
    }
    awaitSopExit(&example.sop);
}

const wl_display_sync = 0;
const wl_display_get_registry = 1;
const wl_display_delete_id = 1;
const wl_display_error = 0;
const wl_registry_bind = 0;
const wl_registry_global = 0;
const wl_callback_done = 0;
const wl_compositor_create_surface = 0;
const wl_shm_create_pool = 0;
const wl_shm_pool_create_buffer = 0;
const wl_shm_format_xrgb8888 = 1;
const wl_shm_pool_destroy = 1;
const wl_buffer_destroy = 0;
const wl_buffer_release = 0;
const wl_surface_attach = 1;
const wl_surface_commit = 6;
const xdg_wm_base_get_xdg_surface = 2;
const xdg_wm_base_pong = 3;
const xdg_wm_base_ping = 0;
const xdg_surface_get_toplevel = 1;
const xdg_surface_ack_configure = 4;
const xdg_surface_configure = 0;
const xdg_toplevel_configure = 0;
const xdg_toplevel_close = 1;
const wp_presentation_feedback = 1;
const wp_presentation_feedback_presented = 1;
const zwp_linux_dmabuf_v1_modifier = 1;
const zwp_linux_dmabuf_v1_create_params = 1;
const zwp_linux_dmabuf_v1_get_default_feedback = 2;
const zwp_linux_dmabuf_feedback_v1_done = 0;
const zwp_linux_dmabuf_feedback_v1_main_device = 2;
const zwp_linux_buffer_params_v1_destroy = 0;
const zwp_linux_buffer_params_v1_add = 1;
const zwp_linux_buffer_params_v1_create = 2;
const zwp_linux_buffer_params_v1_created = 0;
const zwp_linux_buffer_params_v1_failed = 1;
const wp_linux_drm_syncobj_manager_v1_get_surface = 1;
const wp_linux_drm_syncobj_manager_v1_import_timeline = 2;
const wp_linux_drm_syncobj_surface_v1_destroy = 0;
const wp_linux_drm_syncobj_surface_v1_set_acquire_point = 1;
const wp_linux_drm_syncobj_surface_v1_set_release_point = 2;
const wp_linux_drm_syncobj_timeline_v1_destroy = 0;
const drm_format_xrgb8888 = 0x34325258;

/// A scripted Wayland compositor for one client, the example and its sop, for
/// what headless weston won't do. It has wl_shm and no dma-bufs, maps the
/// pools to read the frames' pixels, and ignores the requests it doesn't
/// model.
const Fake = struct {
    listener: std.os.linux.fd_t,
    connection: std.os.linux.fd_t = -1,
    buffer: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    /// By object id.
    objects: [max_objects]?Interface = @splat(null),
    /// The buffer the next commit shows.
    attached: ?u32 = null,
    /// The buffers of the commits frame hasn't taken yet.
    commits: Queue = .{},
    /// The presentation feedbacks not answered yet.
    feedbacks: Queue = .{},
    /// Received, for the create_pool requests they came with.
    fds: [8]std.os.linux.fd_t = undefined,
    fd_count: usize = 0,
    /// By the pool's object id, its index in mappings.
    pools: [max_objects]?u8 = @splat(null),
    /// By object id.
    buffers: [max_objects]?Buffer = @splat(null),
    mappings: [8]?Mapping = @splat(null),
    options: Options,
    /// The dma-buf buffers it failed.
    refused: u32 = 0,
    /// Whether each buffer it made, by its id from server_id_start, isn't
    /// destroyed yet.
    made: [64]bool = @splat(false),
    /// The made ids used so far.
    made_count: u32 = 0,
    /// By id from server_id_start: how many buffers it made before the one
    /// that has the id.
    made_serials: [64]u32 = undefined,
    made_total: u32 = 0,
    /// With linux-drm-syncobj-v1, the DRM device the timelines are on.
    drm: std.os.linux.fd_t = -1,
    /// By timeline object id, its syncobj handle on drm.
    timelines: [max_objects]?u32 = @splat(null),
    /// The points the next commit's buffer takes.
    acquire_point: ?Point = null,
    release_point: ?Point = null,
    /// The release point of the buffer the surface shows, which a commit of
    /// another buffer signals.
    shown_release: ?Point = null,
    /// Whether a commit holds the release point of the buffer it replaces,
    /// in held, rather than signaling it.
    hold_releases: bool = false,
    held: [4]Point = undefined,
    held_count: usize = 0,

    const max_objects = 1024;
    /// libwayland-server's first id for objects the compositor makes.
    const server_id_start = 0xff000000;

    const Options = struct {
        /// Advertises linux-dmabuf.
        dmabuf: ?Dmabuf = null,

        const Dmabuf = struct {
            /// The main device, and with it fake_modifiers.
            main_device: u64,
            /// Makes every buffer, and takes linux-drm-syncobj-v1
            /// timelines, which it opens main_device for. Otherwise fails
            /// every buffer.
            make: bool,
        };
    };

    const Point = struct { handle: u32, point: u64 };

    /// Linear, then Intel's X, Y and 4 tiling, then NVIDIA's block-linear
    /// layouts from Turing on, of each block height.
    const fake_modifiers = [_]u64{
        0,
        0x0100000000000001,
        0x0100000000000002,
        0x0100000000000009,
        0x0300000000606010,
        0x0300000000606011,
        0x0300000000606012,
        0x0300000000606013,
        0x0300000000606014,
        0x0300000000606015,
    };

    /// A pool's memory, which its buffers keep mapped once it's destroyed.
    const Mapping = struct {
        memory: []align(std.heap.page_size_min) const u8,
        /// The pool, while it isn't destroyed, and its buffers.
        users: u32,
    };

    const Buffer = struct {
        mapping: u8,
        offset: u32,
        width: u32,
        height: u32,
        stride: u32,
    };

    const Interface = enum {
        wl_display,
        wl_registry,
        wl_compositor,
        xdg_wm_base,
        wl_shm,
        wp_presentation,
        wl_surface,
        xdg_surface,
        xdg_toplevel,
        wl_shm_pool,
        wl_buffer,
        wp_presentation_feedback,
        zwp_linux_dmabuf_v1,
        zwp_linux_dmabuf_feedback_v1,
        zwp_linux_buffer_params_v1,
        wp_linux_drm_syncobj_manager_v1,
        wp_linux_drm_syncobj_surface_v1,
        wp_linux_drm_syncobj_timeline_v1,
    };

    /// By global name, from 1. linux-dmabuf only with Options.dmabuf, and
    /// linux-drm-syncobj-v1 only when it makes the buffers.
    const globals = [_]Interface{
        .wl_compositor,
        .xdg_wm_base,
        .wl_shm,
        .wp_presentation,
        .zwp_linux_dmabuf_v1,
        .wp_linux_drm_syncobj_manager_v1,
    };

    fn globalCount(fake: *const Fake) usize {
        const dmabuf = fake.options.dmabuf orelse return globals.len - 2;
        return if (dmabuf.make) globals.len else globals.len - 1;
    }

    fn isMade(buffer: u32) bool {
        return buffer >= server_id_start;
    }

    const Queue = struct {
        ids: [8]u32 = undefined,
        count: usize = 0,

        fn push(queue: *Queue, id: u32) void {
            if (queue.count == queue.ids.len) errExit("over {d} queued", .{queue.ids.len});
            queue.ids[queue.count] = id;
            queue.count += 1;
        }

        fn pop(queue: *Queue) u32 {
            if (queue.count == 0) errExit("popped an empty queue", .{});
            const id = queue.ids[0];
            std.mem.copyForwards(u32, queue.ids[0 .. queue.count - 1], queue.ids[1..queue.count]);
            queue.count -= 1;
            return id;
        }
    };

    fn listen(options: Options) Fake {
        const listener = switch (linux.socket(.unix_stream, .{})) {
            .fd => |fd| fd,
            .errno => |e| errExit("socket failed, errno {d}", .{@backingInt(e)}),
        };
        var path: [temp_dir.path_size + test_server.socket_name.len + 2]u8 = undefined;
        const address = linux.UnixAddress.init(std.fmt.bufPrint(&path, "{s}/{s}", .{
            fake_dir.?.slice(),
            test_server.socket_name,
        }) catch unreachable) orelse errExit("the socket path is too long", .{});
        switch (linux.bind(.unix, listener, &address)) {
            .SUCCESS => {},
            else => |e| errExit("bind of the fake compositor's socket failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        switch (linux.listen(listener, 1)) {
            .SUCCESS => {},
            else => |e| errExit("listen failed, errno {d}", .{@backingInt(e)}),
        }
        var fake: Fake = .{ .listener = listener, .options = options };
        fake.objects[1] = .wl_display;
        if (options.dmabuf) |dmabuf| if (dmabuf.make) {
            const device = DevT.decode(dmabuf.main_device);
            var path_buffer: ["/dev/char/4294967295:4294967295".len + 1]u8 = undefined;
            const device_path = std.fmt.bufPrintSentinel(&path_buffer, "/dev/char/{d}:{d}", .{
                device.major,
                device.minor,
            }, 0) catch unreachable;
            fake.drm = switch (linux.open(.cwd, device_path, .{ .ACCMODE = .RDWR }, 0)) {
                .fd => |fd| fd,
                .errno => |e| errExit("open of {s} failed, errno {d}", .{ device_path, @backingInt(e) }),
            };
        };
        return fake;
    }

    /// Closes the DRM device, whose syncobjs go with it.
    fn deinit(fake: *Fake) void {
        if (fake.drm != -1) linux.close(.flush_unreachable, fake.drm);
    }

    /// Signals the release points commits held, and holds no more.
    fn signalHeld(fake: *Fake) void {
        for (fake.held[0..fake.held_count]) |point| fake.signal(point);
        fake.held_count = 0;
        fake.hold_releases = false;
    }

    fn signal(fake: *const Fake, point: Point) void {
        var array: DrmTimelineArray = .{
            .handles = @intFromPtr(&point.handle),
            .points = @intFromPtr(&point.point),
            .count_handles = 1,
            .flags = 0,
        };
        switch (drmIoctl(fake.drm, 0xcd, DrmTimelineArray, &array)) {
            .SUCCESS => {},
            else => |e| errExit("DRM_IOCTL_SYNCOBJ_TIMELINE_SIGNAL failed, errno {d}", .{@backingInt(e)}),
        }
    }

    /// Waits for a frame's acquire point, as a compositor does before it
    /// shows the buffer.
    fn awaitAcquire(fake: *const Fake, point: Point) void {
        deadline.waitFor("a frame's acquire point");
        var wait: extern struct {
            handles: u64,
            points: u64,
            timeout_nsec: i64,
            count_handles: u32,
            flags: u32,
            first_signaled: u32,
            pad: u32,
        } = .{
            .handles = @intFromPtr(&point.handle),
            .points = @intFromPtr(&point.point),
            .timeout_nsec = std.math.maxInt(i64),
            .count_handles = 1,
            // DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT, for a point sop signals
            // once the frame is rendered
            .flags = 1 << 1,
            .first_signaled = 0,
            .pad = 0,
        };
        switch (drmIoctl(fake.drm, 0xca, @TypeOf(wait), &wait)) {
            .SUCCESS => {},
            else => |e| errExit("DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT failed, errno {d}", .{@backingInt(e)}),
        }
    }

    fn importTimeline(fake: *Fake, args: []const u8) void {
        const id = fake.newObject(.wp_linux_drm_syncobj_timeline_v1, args, 0);
        const fd = fake.takeFd("an import_timeline");
        defer linux.close(.flush_unreachable, fd);
        var syncobj: extern struct { handle: u32, flags: u32, fd: i32, pad: u32, point: u64 } = .{
            .handle = 0,
            .flags = 0,
            .fd = fd,
            .pad = 0,
            .point = 0,
        };
        switch (drmIoctl(fake.drm, 0xc2, @TypeOf(syncobj), &syncobj)) {
            .SUCCESS => {},
            else => |e| errExit("DRM_IOCTL_SYNCOBJ_FD_TO_HANDLE failed, errno {d}", .{@backingInt(e)}),
        }
        fake.timelines[id] = syncobj.handle;
    }

    fn pointArg(fake: *const Fake, args: []const u8) Point {
        const timeline = argU32(args, 0);
        return .{
            .handle = (if (timeline < max_objects) fake.timelines[timeline] else null) orelse
                errExit("a point on {d}, which isn't a timeline", .{timeline}),
            .point = @as(u64, argU32(args, 4)) << 32 | argU32(args, 8),
        };
    }

    /// With explicit sync, waits for the commit's acquire point, then
    /// signals or holds the release point of the buffer it replaces.
    fn commitSync(fake: *Fake, buffer: u32) void {
        const commit_release = fake.release_point;
        if (fake.acquire_point) |acquire| fake.awaitAcquire(acquire);
        fake.acquire_point = null;
        fake.release_point = null;
        if (fake.drm == -1 or !isMade(buffer)) return;
        if (commit_release == null) errExit(
            "a commit of buffer {d} with no release point",
            .{buffer},
        );
        if (fake.shown_release) |shown| {
            if (!fake.hold_releases) {
                fake.signal(shown);
            } else {
                if (fake.held_count == fake.held.len) errExit("over {d} release points held", .{
                    fake.held.len,
                });
                fake.held[fake.held_count] = shown;
                fake.held_count += 1;
            }
        }
        fake.shown_release = commit_release;
    }

    fn accept(fake: *Fake) void {
        deadline.waitFor("the example to connect to the fake compositor");
        fake.connection = switch (linux.accept(fake.listener, .{})) {
            .fd => |fd| fd,
            .errno => |e| errExit("accept failed, errno {d}", .{@backingInt(e)}),
        };
        linux.close(.socket, fake.listener);
        // for the next mode run's listen
        var path: [temp_dir.path_size + test_server.socket_name.len + 2:0]u8 = undefined;
        switch (linux.unlink(.cwd, std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{
            fake_dir.?.slice(),
            test_server.socket_name,
        }, 0) catch unreachable, 0)) {
            .SUCCESS => {},
            else => |e| errExit("unlink of the fake compositor's socket failed, errno {d}", .{
                @backingInt(e),
            }),
        }
    }

    /// Waits for the client to close the connection, as it exits.
    fn awaitHangUp(fake: *Fake) void {
        deadline.waitFor("the example to close its Wayland connection");
        while (true) {
            fake.start = 0;
            fake.end = 0;
            if (fake.receive() == 0) break;
        }
        linux.close(.socket, fake.connection);
        // of requests it read without handling
        for (fake.fds[0..fake.fd_count]) |fd| linux.close(.memfd, fd);
    }

    /// Configures the window and waits for the client to ack it.
    fn configure(fake: *Fake, width: i32, height: i32, serial: u32) void {
        // with no states
        fake.send(fake.find(.xdg_toplevel), xdg_toplevel_configure, &.{
            @bitCast(width),
            @bitCast(height),
            0,
        });
        fake.send(fake.find(.xdg_surface), xdg_surface_configure, &.{serial});
        const acked = argU32(fake.handleUntilArgs(.xdg_surface, xdg_surface_ack_configure), 0);
        if (acked != serial) errExit("the app acked serial {d}, not {d}", .{ acked, serial });
    }

    /// Waits for a commit of a frame in a buffer, and returns the buffer.
    fn frame(fake: *Fake) u32 {
        deadline.waitFor("a frame from the example");
        while (fake.commits.count == 0) fake.handleUntil(.wl_surface, wl_surface_commit);
        return fake.commits.pop();
    }

    /// Answers the oldest feedback.
    fn present(fake: *Fake) void {
        fake.presented(fake.feedbacks.pop());
    }

    /// At time 0, with no refresh, sequence 0 and no flags, then the
    /// feedback's destruction.
    fn presented(fake: *Fake, feedback: u32) void {
        const zeros: [7]u32 = @splat(0);
        fake.send(feedback, wp_presentation_feedback_presented, &zeros);
        fake.deleted(feedback);
    }

    /// After the first frame, presents each frame until one has come in each
    /// of the app's buffers, which have to be different ones, since the fake
    /// releases none. With a name, checks each frame's pixels.
    fn frameEachBuffer(fake: *Fake, first: u32, name: ?Name) void {
        var used: [64]u32 = undefined;
        const count = fake.bufferCount();
        if (count > used.len) errExit("the app made {d} buffers, over {d}", .{ count, used.len });
        used[0] = first;
        for (1..count) |index| {
            fake.present();
            const buffer = fake.frame();
            if (name) |n| fake.checkFrame(n, buffer);
            if (std.mem.indexOfScalar(u32, used[0..index], buffer) != null) errExit(
                "frame {d} came in buffer {d}, which wasn't released",
                .{ index + 1, buffer },
            );
            used[index] = buffer;
        }
    }

    /// The app's live wl_buffers.
    fn bufferCount(fake: *const Fake) usize {
        var count: usize = std.mem.count(bool, fake.made[0..fake.made_count], &.{true});
        for (fake.buffers) |buffer| count += @intFromBool(buffer != null);
        return count;
    }

    fn interfaceOf(fake: *const Fake, id: u32) ?Interface {
        if (id < max_objects) return fake.objects[id];
        if (isMade(id) and id - server_id_start < fake.made_count and fake.made[id - server_id_start]) {
            return .wl_buffer;
        }
        return null;
    }

    fn find(fake: *const Fake, interface: Interface) u32 {
        for (fake.objects, 0..) |object, id| {
            if (object == interface) return @intCast(id);
        }
        errExit("the app has no {t}", .{interface});
    }

    fn handleUntil(fake: *Fake, interface: Interface, opcode: u16) void {
        _ = fake.handleUntilArgs(interface, opcode);
    }

    /// Handles requests until the interface's opcode, whose arguments it
    /// returns, valid until the next read.
    fn handleUntilArgs(fake: *Fake, interface: Interface, opcode: u16) []const u8 {
        while (true) {
            const request = fake.read();
            fake.handle(request);
            if (request.interface == interface and request.opcode == opcode) return request.args;
        }
    }

    const Request = struct {
        sender: u32,
        interface: Interface,
        opcode: u16,
        args: []const u8,
    };

    fn handle(fake: *Fake, request: Request) void {
        const args = request.args;
        switch (request.interface) {
            .wl_display => switch (request.opcode) {
                wl_display_get_registry => {
                    const registry = fake.newObject(.wl_registry, args, 0);
                    for (globals[0..fake.globalCount()], 1..) |global, name| {
                        fake.sendGlobal(registry, @intCast(name), global);
                    }
                },
                wl_display_sync => {
                    const callback = argU32(args, 0);
                    fake.send(callback, wl_callback_done, &.{0});
                    fake.deleted(callback);
                },
                else => {},
            },
            .wl_registry => if (request.opcode == wl_registry_bind) {
                const name = argU32(args, 0);
                if (name == 0 or name > fake.globalCount()) errExit(
                    "a bind of global {d}",
                    .{name},
                );
                const size = argU32(args, 4);
                const version = argU32(args, 8 + std.mem.alignForward(u32, size, 4));
                const id = fake.newObject(globals[name - 1], args, 8 + std.mem.alignForward(u32, size, 4) + 4);
                // from version 4, the feedback object has the formats
                if (globals[name - 1] == .zwp_linux_dmabuf_v1 and version < 4) {
                    for (fake_modifiers) |modifier| fake.send(id, zwp_linux_dmabuf_v1_modifier, &.{
                        drm_format_xrgb8888,
                        @truncate(modifier >> 32),
                        @truncate(modifier),
                    });
                }
            },
            .wl_compositor => if (request.opcode == wl_compositor_create_surface) {
                _ = fake.newObject(.wl_surface, args, 0);
            },
            .xdg_wm_base => if (request.opcode == xdg_wm_base_get_xdg_surface) {
                _ = fake.newObject(.xdg_surface, args, 0);
            },
            .xdg_surface => if (request.opcode == xdg_surface_get_toplevel) {
                _ = fake.newObject(.xdg_toplevel, args, 0);
            },
            .wl_shm => if (request.opcode == wl_shm_create_pool) fake.createPool(args),
            .wl_shm_pool => switch (request.opcode) {
                wl_shm_pool_create_buffer => fake.createBuffer(request.sender, args),
                wl_shm_pool_destroy => {
                    fake.release(fake.pools[request.sender].?);
                    fake.pools[request.sender] = null;
                    fake.destroy(request.sender);
                },
                else => {},
            },
            .wl_buffer => if (request.opcode == wl_buffer_destroy) {
                // which libwayland-server sends no delete_id for
                if (isMade(request.sender)) {
                    fake.made[request.sender - server_id_start] = false;
                    return;
                }
                fake.release(fake.buffers[request.sender].?.mapping);
                fake.buffers[request.sender] = null;
                fake.destroy(request.sender);
            },
            .wp_presentation => if (request.opcode == wp_presentation_feedback) {
                fake.feedbacks.push(fake.newObject(.wp_presentation_feedback, args, 4));
            },
            .wl_surface => switch (request.opcode) {
                wl_surface_attach => fake.attached = argU32(args, 0),
                wl_surface_commit => if (fake.attached) |buffer| {
                    fake.commitSync(buffer);
                    fake.commits.push(buffer);
                    fake.attached = null;
                },
                else => {},
            },
            .zwp_linux_dmabuf_v1 => switch (request.opcode) {
                zwp_linux_dmabuf_v1_create_params => {
                    _ = fake.newObject(.zwp_linux_buffer_params_v1, args, 0);
                },
                zwp_linux_dmabuf_v1_get_default_feedback => {
                    const feedback = fake.newObject(.zwp_linux_dmabuf_feedback_v1, args, 0);
                    var device: [3]u32 = undefined;
                    device[0] = @sizeOf(u64);
                    std.mem.writeInt(u64, std.mem.asBytes(device[1..3]), fake.options.dmabuf.?.main_device, .little);
                    fake.send(feedback, zwp_linux_dmabuf_feedback_v1_main_device, &device);
                    fake.send(feedback, zwp_linux_dmabuf_feedback_v1_done, &.{});
                },
                else => {},
            },
            .zwp_linux_buffer_params_v1 => switch (request.opcode) {
                zwp_linux_buffer_params_v1_destroy => fake.destroy(request.sender),
                zwp_linux_buffer_params_v1_add => linux.close(.flush_unreachable, fake.takeFd("an add")),
                zwp_linux_buffer_params_v1_create => if (fake.options.dmabuf.?.make) {
                    // a freed id first, as libwayland-server reuses them
                    const index = std.mem.indexOfScalar(bool, fake.made[0..fake.made_count], false) orelse new: {
                        if (fake.made_count == fake.made.len) errExit(
                            "over {d} dma-buf buffers at once",
                            .{fake.made.len},
                        );
                        fake.made_count += 1;
                        break :new fake.made_count - 1;
                    };
                    fake.made[index] = true;
                    fake.made_serials[index] = fake.made_total;
                    fake.made_total += 1;
                    const buffer: u32 = @intCast(server_id_start + index);
                    fake.send(request.sender, zwp_linux_buffer_params_v1_created, &.{buffer});
                } else {
                    fake.refused += 1;
                    fake.send(request.sender, zwp_linux_buffer_params_v1_failed, &.{});
                },
                else => errExit("buffer params request {d}, not add, create or destroy", .{
                    request.opcode,
                }),
            },
            .wp_linux_drm_syncobj_manager_v1 => switch (request.opcode) {
                wp_linux_drm_syncobj_manager_v1_get_surface => {
                    _ = fake.newObject(.wp_linux_drm_syncobj_surface_v1, args, 0);
                },
                wp_linux_drm_syncobj_manager_v1_import_timeline => fake.importTimeline(args),
                else => {},
            },
            .wp_linux_drm_syncobj_surface_v1 => switch (request.opcode) {
                wp_linux_drm_syncobj_surface_v1_destroy => fake.destroy(request.sender),
                wp_linux_drm_syncobj_surface_v1_set_acquire_point => fake.acquire_point = fake.pointArg(args),
                wp_linux_drm_syncobj_surface_v1_set_release_point => fake.release_point = fake.pointArg(args),
                else => errExit("syncobj surface request {d}", .{request.opcode}),
            },
            .wp_linux_drm_syncobj_timeline_v1 => if (request.opcode == wp_linux_drm_syncobj_timeline_v1_destroy) {
                fake.destroy(request.sender);
            },
            .xdg_toplevel, .wp_presentation_feedback, .zwp_linux_dmabuf_feedback_v1 => {},
        }
    }

    /// The oldest fd received.
    fn takeFd(fake: *Fake, request: []const u8) std.os.linux.fd_t {
        if (fake.fd_count == 0) errExit("{s} came with no fd", .{request});
        const fd = fake.fds[0];
        fake.fd_count -= 1;
        std.mem.copyForwards(std.os.linux.fd_t, fake.fds[0..fake.fd_count], fake.fds[1 .. fake.fd_count + 1]);
        return fd;
    }

    fn createPool(fake: *Fake, args: []const u8) void {
        const pool = fake.newObject(.wl_shm_pool, args, 0);
        const size = argU32(args, 4);
        const fd = fake.takeFd("a create_pool");
        defer linux.close(.memfd, fd);
        const slot = for (fake.mappings, 0..) |mapping, index| {
            if (mapping == null) break index;
        } else errExit("over {d} pools mapped at once", .{fake.mappings.len});
        fake.mappings[slot] = .{
            .memory = switch (linux.mmap(.shared_read, fd, size)) {
                .mapped => |mapped| mapped,
                .errno => |e| errExit("mmap of a {d}-byte pool failed, errno {d}", .{
                    size,
                    @backingInt(e),
                }),
            },
            .users = 1,
        };
        fake.pools[pool] = @intCast(slot);
    }

    /// Refuses a buffer past its pool's end, as libwayland-server does.
    fn createBuffer(fake: *Fake, pool: u32, args: []const u8) void {
        const id = fake.newObject(.wl_buffer, args, 0);
        const mapping = fake.pools[pool].?;
        const buffer: Buffer = .{
            .mapping = mapping,
            .offset = argU32(args, 4),
            .width = argU32(args, 8),
            .height = argU32(args, 12),
            .stride = argU32(args, 16),
        };
        const format = argU32(args, 20);
        if (format != wl_shm_format_xrgb8888) errExit("a buffer of wl_shm format {d}", .{format});
        const pool_size = fake.mappings[mapping].?.memory.len;
        if (buffer.stride < buffer.width * 4 or
            buffer.offset + @as(u64, buffer.stride) * buffer.height > pool_size)
        {
            errExit("a {d}x{d} buffer at offset {d} with stride {d} in a {d}-byte pool", .{
                buffer.width,
                buffer.height,
                buffer.offset,
                buffer.stride,
                pool_size,
            });
        }
        fake.mappings[mapping].?.users += 1;
        fake.buffers[id] = buffer;
    }

    fn release(fake: *Fake, mapping: u8) void {
        const users = &fake.mappings[mapping].?.users;
        users.* -= 1;
        if (users.* != 0) return;
        linux.munmap(fake.mappings[mapping].?.memory);
        fake.mappings[mapping] = null;
    }

    /// Errors unless the buffer holds the example's frame, by its pixel at
    /// the bottom-right corner, and for a triangle or modules, at the center.
    fn checkFrame(fake: *const Fake, name: Name, id: u32) void {
        const buffer = fake.buffers[id] orelse errExit("a frame in buffer {d}, which isn't one", .{id});
        const corner = fake.pixel(&buffer, buffer.width - 1, buffer.height - 1);
        const r: u8 = @truncate(corner >> 16);
        const g: u8 = @truncate(corner >> 8);
        const b: u8 = @truncate(corner);
        const background: ?u24 = switch (name) {
            .triangle, .c_triangle => triangle_background,
            .modules => backdrop_color,
            // a gray of the ramp, which can be black
            .video => if (r == g and g == b) null else errExit(
                "the video's frame's corner is 0x{x:0>6}, not gray",
                .{corner},
            ),
        };
        const expected = background orelse return;
        if (corner != expected) errExit("the frame's corner is 0x{x:0>6}, not 0x{x:0>6}", .{
            corner,
            expected,
        });
        if (fake.pixel(&buffer, buffer.width / 2, buffer.height / 2) == expected) errExit(
            "the frame has nothing drawn at its center",
            .{},
        );
    }

    /// As 0xRRGGBB, from wl_shm's little-endian xrgb8888.
    fn pixel(fake: *const Fake, buffer: *const Buffer, x: u32, y: u32) u24 {
        const memory = fake.mappings[buffer.mapping].?.memory;
        const bytes = memory[buffer.offset + y * buffer.stride + x * 4 ..][0..3];
        return @as(u24, bytes[2]) << 16 | @as(u24, bytes[1]) << 8 | bytes[0];
    }

    fn newObject(fake: *Fake, interface: Interface, args: []const u8, offset: usize) u32 {
        const id = argU32(args, offset);
        if (id >= max_objects) errExit("the app made object {d}, over {d}", .{ id, max_objects });
        fake.objects[id] = interface;
        return id;
    }

    fn destroy(fake: *Fake, id: u32) void {
        fake.objects[id] = null;
        fake.deleted(id);
    }

    fn deleted(fake: *Fake, id: u32) void {
        fake.send(1, wl_display_delete_id, &.{id});
    }

    fn argU32(args: []const u8, offset: usize) u32 {
        if (offset + 4 > args.len) errExit("a request's {d} bytes of arguments end before {d}", .{
            args.len,
            offset + 4,
        });
        return std.mem.readInt(u32, args[offset..][0..4], .little);
    }

    fn read(fake: *Fake) Request {
        while (fake.end - fake.start < 8) fake.fill();
        const sender = std.mem.readInt(u32, fake.buffer[fake.start..][0..4], .little);
        const word = std.mem.readInt(u32, fake.buffer[fake.start + 4 ..][0..4], .little);
        const size = word >> 16;
        if (size < 8 or size % 4 != 0) errExit("a Wayland request of {d} bytes", .{size});
        while (fake.end - fake.start < size) fake.fill();
        const message = fake.buffer[fake.start..][0..size];
        fake.start += size;
        const interface = fake.interfaceOf(sender) orelse
            errExit("a request on unknown object {d}", .{sender});
        return .{
            .sender = sender,
            .interface = interface,
            .opcode = @truncate(word),
            .args = message[8..],
        };
    }

    /// Moves what's left to the buffer's start, which invalidates the last
    /// request's arguments, then reads more.
    fn fill(fake: *Fake) void {
        std.mem.copyForwards(u8, &fake.buffer, fake.buffer[fake.start..fake.end]);
        fake.end -= fake.start;
        fake.start = 0;
        if (fake.end == fake.buffer.len) errExit("a Wayland request over {d} bytes", .{
            fake.buffer.len,
        });
        if (fake.receive() == 0) errExit("the example closed its Wayland connection", .{});
    }

    fn receive(fake: *Fake) usize {
        const fds = fake.fds[fake.fd_count..];
        if (fds.len == 0) errExit("over {d} fds received for pools", .{fake.fds.len});
        const received = switch (linux.recvWithFds(fake.connection, fake.buffer[fake.end..], fds, 0)) {
            .received => |received| received,
            .errno => |e| errExit("recvmsg from the example failed, errno {d}", .{@backingInt(e)}),
        };
        if (received.fds_truncated) errExit("the example sent over {d} fds at once", .{fds.len});
        fake.fd_count += received.fds_count;
        fake.end += received.size;
        return received.size;
    }

    fn sendGlobal(fake: *Fake, registry: u32, name: u32, interface: Interface) void {
        var args: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&args);
        const text = @tagName(interface);
        const size: u32 = @intCast(text.len + 1);
        writer.writeInt(u32, name, .little) catch unreachable;
        writer.writeInt(u32, size, .little) catch unreachable;
        writer.writeAll(text) catch unreachable;
        writer.splatByteAll(0, std.mem.alignForward(u32, size, 4) - text.len) catch unreachable;
        writer.writeInt(u32, switch (interface) {
            .zwp_linux_dmabuf_v1 => 4,
            else => 1,
        }, .little) catch unreachable;
        fake.sendBytes(registry, wl_registry_global, writer.buffered());
    }

    fn send(fake: *Fake, object: u32, opcode: u16, args: []const u32) void {
        fake.sendBytes(object, opcode, std.mem.sliceAsBytes(args));
    }

    fn sendBytes(fake: *Fake, object: u32, opcode: u16, args: []const u8) void {
        sendMessage(fake.connection, object, opcode, args);
    }
};

fn sendMessage(socket: std.os.linux.fd_t, object: u32, opcode: u16, args: []const u8) void {
    var message: [8 + 64]u8 = undefined;
    const size: u32 = @intCast(8 + args.len);
    std.mem.writeInt(u32, message[0..4], object, .little);
    std.mem.writeInt(u32, message[4..8], size << 16 | opcode, .little);
    @memcpy(message[8..size], args);
    var sent: usize = 0;
    while (sent < size) {
        sent += switch (linux.send(socket, message[sent..size], 0)) {
            .size => |n| n,
            .errno => |e| errExit("send of a Wayland message failed, errno {d}", .{@backingInt(e)}),
        };
    }
}

const wayland_display_variable = "WAYLAND_DISPLAY=" ++ test_server.socket_name;

/// With the environment of parent, less any display server's, and the test's
/// server's and extra's variables.
fn startExample(
    path: [:0]const u8,
    parent: std.process.Environ,
    extra: []const [*:0]const u8,
) Example {
    return startExampleWithArgs(path, parent, extra, &.{});
}

fn startExampleWithArgs(
    path: [:0]const u8,
    parent: std.process.Environ,
    extra: []const [*:0]const u8,
    args: []const [*:0]const u8,
) Example {
    const max_variables = 512;
    var env: [max_variables:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    var dir_variable: [temp_dir.path_size + 32:0]u8 = undefined;
    var display_variable: [32:0]u8 = undefined;
    var auth_variable: [std.os.linux.PATH_MAX + 16:0]u8 = undefined;
    const own = [_]?[*:0]const u8{
        (std.fmt.bufPrintSentinel(&dir_variable, "XDG_RUNTIME_DIR={s}", .{
            if (fake_dir) |*dir| dir.slice() else server.runtime_dir.slice(),
        }, 0) catch unreachable).ptr,
        if (fake_dir != null) wayland_display_variable else switch (server.kind) {
            .xvfb, .xwayland, .kwin_x11, .gnome_x11 => (std.fmt.bufPrintSentinel(
                &display_variable,
                "DISPLAY={s}",
                .{server.x11_display[0..server.x11_display_size]},
                0,
            ) catch unreachable).ptr,
            .weston_pixman,
            .weston_gl,
            .sway_pixman,
            .sway_gles2,
            .kwin_opengl,
            .kwin_qpainter,
            .gnome,
            => (std.fmt.bufPrintSentinel(&display_variable, "WAYLAND_DISPLAY={s}", .{
                server.waylandDisplay(),
            }, 0) catch unreachable).ptr,
        },
        if (fake_dir == null and server.kind == .gnome_x11)
            (std.fmt.bufPrintSentinel(&auth_variable, "XAUTHORITY={s}", .{
                server.xauthority[0..server.xauthority_size],
            }, 0) catch unreachable).ptr
        else
            null,
    };
    entries: for (parent.block.slice) |maybe_entry| {
        const entry = std.mem.span(maybe_entry.?);
        for ([_][]const u8{
            "DISPLAY=",
            "WAYLAND_DISPLAY=",
            "XDG_SESSION_TYPE=",
            "XAUTHORITY=",
        }) |name| {
            if (std.mem.startsWith(u8, entry, name)) continue :entries;
        }
        for (extra) |variable| {
            const span = std.mem.span(variable);
            const name = span[0 .. std.mem.indexOfScalar(u8, span, '=').? + 1];
            if (std.mem.startsWith(u8, entry, name)) continue :entries;
        }
        if (std.mem.startsWith(u8, entry, "XDG_RUNTIME_DIR=")) continue :entries;
        if (count == max_variables - own.len - extra.len) errExit(
            "over {d} environment variables",
            .{count},
        );
        env[count] = entry.ptr;
        count += 1;
    }
    for (own) |maybe_variable| {
        env[count] = maybe_variable orelse continue;
        count += 1;
    }
    for (extra) |variable| {
        env[count] = variable;
        count += 1;
    }
    var argv: [4:null]?[*:0]const u8 = @splat(null);
    if (args.len >= argv.len) errExit("{d} arguments for the example", .{args.len});
    argv[0] = path.ptr;
    for (args, argv[1..][0..args.len]) |arg, *slot| slot.* = arg;
    return switch (linux.clone(.fork_pidfd, .{ .exit_signal = .CHLD })) {
        .child => execExample(path, &argv, &env),
        .parent => |parent_of| .{ .pid = parent_of.pid, .pidfd = parent_of.pidfd },
        .parent_errno => |e| errExit("clone failed, errno {d}", .{@backingInt(e)}),
    };
}

/// In the forked child: only syscalls.
fn execExample(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    env: [*:null]const ?[*:0]const u8,
) noreturn {
    const pr_set_pdeathsig = 1;
    switch (std.os.linux.errno(std.os.linux.prctl(
        pr_set_pdeathsig,
        @backingInt(std.os.linux.SIG.KILL),
        0,
        0,
        0,
    ))) {
        .SUCCESS => {},
        else => |e| childExit("prctl", e),
    }
    for ([_]std.os.linux.fd_t{ 1, 2 }) |target_fd| {
        const e = linux.dup2(log, target_fd);
        if (e != .SUCCESS) childExit("dup2", e);
    }
    childExit("execve", linux.execve(.path, .{ .dir_fd = .cwd, .path = path }, argv, env));
}

fn childExit(call: []const u8, errno: std.os.linux.E) noreturn {
    var buffer: [128]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "the example's {s} failed, errno {d}\n", .{
        call,
        @backingInt(errno),
    }) catch unreachable;
    _ = std.os.linux.write(log, message.ptr, message.len);
    std.os.linux.exit(127);
}

/// Waits for sop to attach the window, and sets example.sop.
fn awaitCreated(example: *Example) void {
    deadline.waitFor("the window to be created");
    while (!logHas("info(sop): attached window main ")) {
        if (exited(example.pidfd)) errExit("the example exited before creating its window", .{});
        sleepMs(5);
    }
    example.sop = findSop(example, null) orelse errExit("the example has no sop process", .{});
    var path_buffer: [64]u8 = undefined;
    var buffer: [64]u8 = undefined;
    const exe = switch (linux.readlink(.cwd, procPath(&path_buffer, "/proc/{d}/exe", .{
        example.sop.pid,
    }), &buffer)) {
        .target => |target| target,
        .errno => |e| errExit("readlink of sop's exe failed, errno {d}", .{@backingInt(e)}),
    };
    if (!std.mem.eql(u8, exe, "/memfd:sop (deleted)")) errExit(
        "sop runs {s}, not its memfd",
        .{exe},
    );
    deadline.waitFor("sop to pick a Vulkan device");
    while (!logHas("info(sop): using ")) {
        if (exited(example.sop.pidfd)) errExit("sop exited", .{});
        sleepMs(5);
    }
}

/// Waits for the example to attach the window again, the attached'th time,
/// with a new sop, and sets example.sop.
fn awaitRestarted(example: *Example, attached: usize) void {
    deadline.waitFor("the example to restart sop");
    while (std.mem.count(u8, readLog(), "info(sop): attached window main ") < attached) {
        if (exited(example.pidfd)) errExit("the example exited instead of restarting sop", .{});
        sleepMs(5);
    }
    const old = example.sop;
    example.sop = findSop(example, old.pid) orelse errExit("no sop process after a restart", .{});
    linux.close(.pidfd, old.pidfd);
}

/// The example's child, other than skip, or null for none.
fn findSop(example: *const Example, skip: ?std.os.linux.pid_t) ?Sop {
    var buffer: [256]u8 = undefined;
    // vow starts sop from the thread the app calls it on, the main one
    const children = readProc(&buffer, "/proc/{d}/task/{d}/children", .{
        example.pid,
        example.pid,
    }) orelse errExit("the example exited", .{});
    var pids = std.mem.tokenizeScalar(u8, children, ' ');
    while (pids.next()) |text| {
        const pid = std.fmt.parseInt(std.os.linux.pid_t, text, 10) catch
            errExit("the example's children are '{s}'", .{children});
        if (pid == skip) continue;
        return .{
            .pid = pid,
            .pidfd = switch (linux.pidfdOpen(pid)) {
                .fd => |fd| fd,
                .errno => |e| switch (e) {
                    // reaped since
                    .SRCH => continue,
                    else => errExit("pidfd_open of sop failed, errno {d}", .{@backingInt(e)}),
                },
            },
        };
    }
    return null;
}

/// Checks sop's display fd is the example's own Wayland connection: the same
/// socket has the same inode in both.
fn checkShared(example: *const Example) void {
    var path_buffer: [64]u8 = undefined;
    var socket_buffer: [64]u8 = undefined;
    const socket = switch (linux.readlink(.cwd, procPath(&path_buffer, "/proc/{d}/fd/{d}", .{
        example.sop.pid,
        proto.fds.display,
    }), &socket_buffer)) {
        .target => |target| target,
        .errno => |e| errExit("readlink of sop's display fd failed, errno {d}", .{
            @backingInt(e),
        }),
    };
    for (0..256) |fd| {
        var buffer: [64]u8 = undefined;
        switch (linux.readlink(.cwd, procPath(&path_buffer, "/proc/{d}/fd/{d}", .{
            example.pid,
            fd,
        }), &buffer)) {
            .target => |target| if (std.mem.eql(u8, target, socket)) return,
            .errno => |e| switch (e) {
                .NOENT => {},
                else => errExit("readlink of the example's fd {d} failed, errno {d}", .{
                    fd,
                    @backingInt(e),
                }),
            },
        }
    }
    errExit("sop's display fd is {s}, which isn't one of the example's fds", .{socket});
}

fn awaitGaveUp(example: *const Example) void {
    deadline.waitFor("the example to give up on sop");
    while (!logHas("sop was killed by signal 9, after restarting sop 3 times in a row")) {
        if (exited(example.pidfd)) errExit("the example exited without giving up on sop", .{});
        sleepMs(5);
    }
}

/// The example shows its error in a dialog, which headless weston has no
/// input to close, so the test stops weston, and the example exits with an
/// error once the dialog's connection ends.
fn expectDialogExit(example: *Example) void {
    server_running = false;
    server.stop();
    switch (reapExample(example)) {
        .exited => |code| if (code == 0) errExit("exited with 0 after its error", .{}),
        else => |exit| errExit("the example ended with {any}", .{exit}),
    }
}

fn reapExample(example: *Example) linux.ProcessExit {
    deadline.waitFor("the example to exit");
    return switch (linux.waitid(example.pidfd, .reap)) {
        .exit => |exit| exit,
        .errno => |e| errExit("waitid on the example failed, errno {d}", .{@backingInt(e)}),
    };
}

fn awaitSopExit(sop: *const Sop) void {
    deadline.waitFor("sop to exit");
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = sop.pidfd, .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    switch (linux.poll(&fds, -1)) {
        .ready => {},
        .errno => |e| errExit("poll of sop's pidfd failed, errno {d}", .{@backingInt(e)}),
    }
}

fn exited(pidfd: std.os.linux.fd_t) bool {
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = pidfd, .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    return switch (linux.poll(&fds, 0)) {
        .ready => |ready| ready != 0,
        .errno => |e| errExit("poll of a pidfd failed, errno {d}", .{@backingInt(e)}),
    };
}

fn signal(pidfd: std.os.linux.fd_t, sig: std.os.linux.SIG, what: []const u8) void {
    switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(pidfd, sig, null, 0))) {
        .SUCCESS => {},
        else => |e| errExit("pidfd_send_signal to {s} failed, errno {d}", .{
            what,
            @backingInt(e),
        }),
    }
}

fn signalWeston(sig: std.os.linux.SIG) void {
    switch (linux.kill(server.pids[0].?, sig)) {
        .SUCCESS => {},
        else => |e| errExit("kill of weston failed, errno {d}", .{@backingInt(e)}),
    }
}

fn expectLog(expected: []const u8) void {
    if (!logHas(expected)) errExit("the example's log has no '{s}'", .{expected});
}

fn logHas(text: []const u8) bool {
    return std.mem.indexOf(u8, readLog(), text) != null;
}

var log_buffer: [1 << 20]u8 = undefined;

fn readLog() []const u8 {
    return switch (linux.preadAll(log, &log_buffer, 0)) {
        .full => errExit("the example logged over {d} bytes", .{log_buffer.len}),
        .eof => |size| log_buffer[0..size],
        .fail => |fail| errExit("read of the example's log failed, errno {d}", .{
            @backingInt(fail.errno),
        }),
    };
}

/// Null if the process exited.
fn readProc(buffer: []u8, comptime format: []const u8, args: anytype) ?[]const u8 {
    var path_buffer: [64]u8 = undefined;
    const path = procPath(&path_buffer, format, args);
    const fd = switch (linux.open(.cwd, path, .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| switch (e) {
            .NOENT, .SRCH => return null,
            else => errExit("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
        },
    };
    defer linux.close(.flush_unreachable, fd);
    return switch (linux.preadAll(fd, buffer, 0)) {
        .full => errExit("{s} is over {d} bytes", .{ path, buffer.len }),
        .eof => |size| std.mem.trimEnd(u8, buffer[0..size], "\n "),
        .fail => |fail| switch (fail.errno) {
            .SRCH => null,
            else => errExit("read of {s} failed, errno {d}", .{ path, @backingInt(fail.errno) }),
        },
    };
}

fn procPath(buffer: *[64]u8, comptime format: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, format, args, 0) catch unreachable;
}

fn sleepMs(ms: u32) void {
    const time: std.os.linux.timespec = .{
        .sec = ms / 1000,
        .nsec = @as(isize, ms % 1000) * 1_000_000,
    };
    switch (std.os.linux.errno(std.os.linux.nanosleep(&time, null))) {
        .SUCCESS, .INTR => {},
        else => |e| errExit("nanosleep failed, errno {d}", .{@backingInt(e)}),
    }
}

fn printLogs() void {
    std.debug.print("the example's log:\n", .{});
    var buffer: [4096]u8 = undefined;
    var offset: u63 = 0;
    while (log != -1) {
        const size = switch (linux.preadAll(log, &buffer, offset)) {
            .full => buffer.len,
            .eof => |size| size,
            .fail => |fail| {
                std.debug.print("read of the example's log failed, errno {d}\n", .{
                    @backingInt(fail.errno),
                });
                break;
            },
        };
        std.debug.print("{s}", .{buffer[0..size]});
        if (size < buffer.len) break;
        offset += buffer.len;
    }
    if (server_running) {
        server.printLog();
        server.printState(parent_environ);
    }
}

/// On a failure: prints the logs, and stops the server and its desktop
/// session, whose processes would outlive the test.
fn cleanUp() void {
    printLogs();
    if (server_running) {
        server_running = false;
        server.stop();
    }
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &cleanUp);
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
const temp_dir = @import("temp_dir");
const test_server = @import("server");
const proto = @import("proto");
const x11 = @import("x11");
const layer_control = @import("layer_control");
