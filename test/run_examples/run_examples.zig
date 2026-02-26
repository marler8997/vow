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
    /// the first two frames' buffers, so the third waits for one to be
    /// released, then resizes and closes the window.
    wayland_fake,
    /// On the fake compositor, which holds a frame's feedback while sop is
    /// killed and answers it once the app restarted sop, and checks the app
    /// doesn't take that for the new sop's frame.
    wayland_fake_restart,
};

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
/// For the fake compositor's modes, the runtime directory of its socket,
/// instead of the server's.
var fake_dir: ?temp_dir.TempDir = null;

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    const path = args.next() orelse errExit("missing the example's path", .{});
    const mode_name = args.next() orelse errExit("missing the mode", .{});
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    const mode = std.meta.stringToEnum(Mode, mode_name) orelse
        errExit("unknown mode '{s}'", .{mode_name});
    const name = std.meta.stringToEnum(Name, std.fs.path.basename(path)) orelse
        errExit("unknown example '{s}'", .{path});
    deadline.start(.{ .seconds = 60, .on_expire = printLogs });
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
        .wayland_fake, .wayland_fake_restart => fake_dir = .create(),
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
        => {
            server.start(switch (mode) {
                .x11 => .xvfb,
                .x11_dmabuf => .xwayland,
                .x11_kwin => .kwin_x11,
                .sway => .sway_pixman,
                .sway_dmabuf => .sway_gles2,
                .kwin => .kwin_opengl,
                .kwin_qpainter => .kwin_qpainter,
                .gnome => .gnome,
                .gnome_x11 => .gnome_x11,
                else => .weston_pixman,
            }, init.environ);
            server_running = true;
        },
    }
    switch (mode) {
        .x11 => x11Mode(path, name, .{ .dmabuf = false }, threaded.io(), init.environ),
        .x11_dmabuf => x11Mode(path, name, .{ .dmabuf = true }, threaded.io(), init.environ),
        .x11_kwin => x11Mode(path, name, .{ .dmabuf = false }, threaded.io(), init.environ),
        .wayland => wayland(path, init.environ),
        .sway => swayMode(path, name, .{ .dmabuf = false }, init.environ),
        .sway_dmabuf => swayMode(path, name, .{ .dmabuf = true }, init.environ),
        .kwin, .kwin_qpainter => kwinMode(path, init.environ),
        .gnome => gnomeMode(path, init.environ),
        .gnome_x11 => x11Mode(path, name, .{ .dmabuf = true }, threaded.io(), init.environ),
        .sop_killed => sopKilled(path, init.environ),
        .sop_killed_loading => sopKilledLoading(path, init.environ),
        .sop_crash => sopCrash(path, init.environ, .SEGV, "Segmentation fault at address"),
        .sop_abort => sopCrash(path, init.environ, .ABRT, "sop got SIGABRT here:"),
        .sop_signals => sopSignals(path, init.environ),
        .wayland_fake => waylandFake(path, init.environ),
        .wayland_fake_restart => waylandFakeRestart(path, init.environ),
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
    const presenting = if (options.dmabuf and
        !logHas(": windows show frames through shared memory\n")) "dma-bufs" else "MIT-SHM";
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
    // The app draws the next frame when the last one is shown, at 60 Hz, so a
    // stall shows as none or a few. A CPU renderer, such as CI's lavapipe on
    // weston's llvmpipe, under the load of the other tests, has managed 27.
    const frames = watcher.countPresents();
    if (frames < 10) {
        watcher.printCompleteTimes(frames);
        failFrames(frames, "presented");
    }
    watcher.resize(800, 600);
    deadline.waitFor("sop to resize the window to 800x600");
    while (!logHas("info(sop): resized window 0 to 800x600")) {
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

const triangle_background = 0x333333;
const backdrop_color = 0x336699;

/// For too few frames in a second: where each thread waits, then any error
/// sop logs in the next 6 s, since NVIDIA's driver fails a frame the GPU
/// doesn't finish within 5.
fn failFrames(frames: usize, how: []const u8) noreturn {
    deadline.printProcesses();
    const end = monotonicMs() + 6000;
    while (!logHas("error(sop)") and monotonicMs() < end) sleepMs(100);
    errExit("{d} frames {s} in a second, under 10", .{ frames, how });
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
    complete_count: u32,
    /// The times of the last 64 presents completed, in microseconds,
    /// indexed by their complete_count modulo 64.
    complete_times: [64]u64,

    const Window = struct {
        id: x11.Window,
        /// From GetGeometry once it's mapped, then its ConfigureNotify events.
        width: u16,
        height: u16,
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
            if (exited(example.pidfd)) {
                errExit("the example exited before creating its window", .{});
            }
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

    /// The presents into the window shown in one second.
    fn countPresents(w: *Watcher) u32 {
        const start = w.complete_count;
        const end = monotonicMs() + 1000;
        while (true) {
            const now = monotonicMs();
            if (now >= end) break;
            w.pump(@intCast(end - now));
        }
        return w.complete_count - start;
    }

    /// Of the last count presents completed, at most 64.
    fn printCompleteTimes(w: *const Watcher, count: u32) void {
        if (count == 0) return;
        std.debug.print("the last {d} presents completed, in microseconds after the first:", .{
            count,
        });
        const first = w.complete_count - count;
        for (first..w.complete_count) |index| {
            std.debug.print(" {d}", .{w.complete_times[index % 64] - w.complete_times[first % 64]});
        }
        std.debug.print("\n", .{});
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
            if (reply.sequence != w.sink.sequence) {
                errExit("an X11 reply to request {d}, expected {d}", .{
                    reply.sequence,
                    w.sink.sequence,
                });
            }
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
                if (w.window) |*window| if (window.id == event.window) {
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
                if (!event.isPresentCompleteNotify(w.present_opcode)) {
                    errExit("an unexpected X11 generic event {}", .{event});
                }
                const complete = w.source.read3Full(.present_CompleteNotify) catch |e|
                    w.readFailed(e);
                _ = w.expectWindow(complete.window, "Present CompleteNotify");
                w.complete_times[w.complete_count % 64] = complete.unadjusted_system_time;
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
        if (w.window) |window| {
            if (window.id == id) return;
            errExit("a second window {f} {s}, after {f}", .{ id, how, window.id });
        }
        w.window = .{ .id = id, .width = 0, .height = 0 };
    }

    /// Ignores a window manager's windows, and the example's own events but
    /// its size.
    fn otherWindow(w: *const Watcher, id: x11.Window, event: []const u8) void {
        if (w.window_manager) return;
        if (w.window) |window| if (window.id == id) return;
        errExit("an X11 {s} for window {f}, which isn't the example's", .{ event, id });
    }

    fn expectWindow(w: *Watcher, id: x11.Window, event: []const u8) *Window {
        if (w.window) |*window| if (window.id == id) return window;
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

fn monotonicMs() i64 {
    var time: std.os.linux.timespec = undefined;
    switch (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &time))) {
        .SUCCESS => {},
        else => |e| errExit("clock_gettime failed, errno {d}", .{@backingInt(e)}),
    }
    return @as(i64, time.sec) * 1000 + @divTrunc(time.nsec, 1_000_000);
}

fn swayMode(
    path: [:0]const u8,
    name: Name,
    options: struct { dmabuf: bool },
    parent: std.process.Environ,
) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    // sway 1.11 and newer offer linux-drm-syncobj-v1, which a GPU whose
    // render node has syncobj timelines takes
    const presenting = if (!options.dmabuf or
        logHas(": windows show frames through shared memory\n"))
        "wl_shm"
    else if (server.logCount("\"wp_linux_drm_syncobj_manager_v1\"") != 0 and
        !logHas("windows get no explicit sync\n"))
        "dma-bufs with explicit sync"
    else
        "dma-bufs";
    var expected: [64]u8 = undefined;
    expectLog(std.fmt.bufPrint(&expected, "presenting through {s}\n", .{presenting}) catch
        unreachable);
    checkShared(&example);
    deadline.waitFor("sway to tile the window to its output's 1280x720");
    while (!logHas("info(sop): resized window 0 to 1280x720")) {
        if (exited(example.pidfd)) errExit("the example exited before sway resized it", .{});
        sleepMs(5);
    }
    // the window fills the output, so its corner is the output's
    deadline.waitFor("the example's frame in the window");
    while (!frameShown(name, swayPixel(parent, 1279, 719), sway_background)) {
        if (exited(example.pidfd)) errExit("the example exited before its frame showed", .{});
        sleepMs(5);
    }
    if (name == .triangle and swayPixel(parent, 640, 360) == triangle_background) {
        errExit("no triangle at the window's center", .{});
    }
    // As on X11. sway logs each presentation feedback's answer.
    const presented = ".presented(";
    const before = server.logCount(presented);
    sleepMs(1000);
    const frames = server.logCount(presented) - before;
    if (frames < 10) failFrames(frames, "presented");
    server.swayCommand("kill");
    expectExit(&example);
}

const sway_background = 0x3f3f3f;

fn gnomeMode(path: [:0]const u8, parent: std.process.Environ) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    const presenting = if (logHas(": windows show frames through shared memory\n"))
        "wl_shm"
    else
        "dma-bufs";
    var expected: [64]u8 = undefined;
    expectLog(std.fmt.bufPrint(&expected, "presenting through {s}\n", .{presenting}) catch
        unreachable);
    checkShared(&example);
    // As on X11. GNOME Shell logs each presentation feedback's answer.
    const before = server.logEventCount("wp_presentation_feedback", "presented");
    sleepMs(1000);
    const frames = server.logEventCount("wp_presentation_feedback", "presented") - before;
    if (frames < 10) failFrames(frames, "presented");
    server.gnomeEval(parent,
        \\global.get_window_actors().forEach(a =>
        \\    a.meta_window.move_resize_frame(false, 0, 0, 800, 600))
    );
    deadline.waitFor("sop to resize the window to 800x600");
    while (!logHas("info(sop): resized window 0 to 800x600")) {
        if (exited(example.pidfd)) errExit("the example exited before the resize", .{});
        sleepMs(5);
    }
    server.gnomeEval(parent,
        \\global.get_window_actors().forEach(a =>
        \\    a.meta_window.delete(global.get_current_time()))
    );
    expectExit(&example);
}

fn kwinMode(path: [:0]const u8, parent: std.process.Environ) void {
    var example = startExample(path, parent, &.{});
    awaitCreated(&example);
    expectLog("presenting through wl_shm\n");
    checkShared(&example);
    // As on X11. KWin logs each frame callback's answer.
    const before = server.logEventCount("wl_callback", "done");
    sleepMs(1000);
    const frames = server.logEventCount("wl_callback", "done") - before;
    if (frames < 10) failFrames(frames, "shown");
    server.kwinScript(parent,
        \\for (const c of workspace.clientList())
        \\    c.frameGeometry = {x: 0, y: 0, width: 800, height: 600};
    );
    deadline.waitFor("sop to resize the window to 800x600");
    while (!logHas("info(sop): resized window 0 to 800x600")) {
        if (exited(example.pidfd)) errExit("the example exited before the resize", .{});
        sleepMs(5);
    }
    server.kwinScript(parent, "for (const c of workspace.clientList()) c.closeWindow();");
    expectExit(&example);
}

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
    const grim = switch (linux.clone3(.fork_pidfd)) {
        .child => execTool(output, path, &argv, &env),
        .parent => |parent_of| parent_of,
        .parent_errno => |e| errExit("clone3 failed, errno {d}", .{@backingInt(e)}),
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
    if (!std.mem.startsWith(u8, ppm, "P6\n") or ppm.len < 6) {
        errExit("grim wrote '{s}', not a PPM", .{ppm});
    }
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
    server.stop();
    server_running = false;
    _ = reapExample(&example);
    awaitSopExit(&example.sop);
    expectLog("the display server closed the connection");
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
    while (true) {
        if (exited(example.sop.pidfd)) errExit("sop exited before it waited for the app", .{});
        var buffer: [64]u8 = undefined;
        const wchan = readProc(&buffer, "/proc/{d}/wchan", .{example.sop.pid}) orelse
            errExit("sop exited before it waited for the app", .{});
        if (std.mem.startsWith(u8, wchan, "poll_schedule_timeout")) break;
        sleepMs(5);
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
        "in main (sop.zig)",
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
    const want_ignored = signalMask(&.{ .HUP, .INT, .QUIT, .TSTP, .PIPE });
    if (ignored != want_ignored) errExit("sop ignores signals 0x{x}, not 0x{x}", .{
        ignored,
        want_ignored,
    });
    const caught = statusMask(status, "SigCgt:");
    const want_caught = signalMask(&.{ .ILL, .ABRT, .BUS, .FPE, .SEGV, proto.stack_signal });
    if (caught & want_caught != want_caught) {
        errExit("sop catches signals 0x{x}, not all of 0x{x}", .{ caught, want_caught });
    }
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

fn waylandFake(path: [:0]const u8, parent: std.process.Environ) void {
    var fake: Fake = .listen();
    var example = startExample(path, parent, &.{});
    fake.accept();
    fake.handleUntil(.wl_surface, wl_surface_commit);
    fake.configure(1000, 700, 1);
    const first = fake.frame();
    fake.present();
    const second = fake.frame();
    if (second == first) errExit("the second frame came in buffer {d}, which wasn't released", .{
        first,
    });
    fake.present();
    // the app asks for the third frame's feedback before it wakes sop
    fake.handleUntil(.wp_presentation, wp_presentation_feedback);
    awaitCreated(&example);
    checkShared(&example);
    fake.send(first, wl_buffer_release, &.{});
    const third = fake.frame();
    if (third != first) errExit("the third frame came in buffer {d}, not the released {d}", .{
        third,
        first,
    });
    fake.configure(800, 600, 2);
    fake.send(fake.find(.xdg_toplevel), xdg_toplevel_close, &.{});
    fake.awaitHangUp();
    expectExit(&example);
    expectLog("info(sop): resized window 0 to 800x600");
}

fn waylandFakeRestart(path: [:0]const u8, parent: std.process.Environ) void {
    var fake: Fake = .listen();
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
    if (fake.feedbacks.count != asked) {
        errExit("the app drew a frame when the killed sop's frame's feedback was answered", .{});
    }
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
    const attached = std.mem.count(u8, readLog(), "info(sop): attached window 0 ");
    if (attached != 2) errExit("sop attached the window {d} times, not 2", .{attached});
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
const wl_registry_bind = 0;
const wl_registry_global = 0;
const wl_callback_done = 0;
const wl_compositor_create_surface = 0;
const wl_shm_create_pool = 0;
const wl_shm_pool_create_buffer = 0;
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

/// A scripted Wayland compositor for one client, the example and its sop, for
/// what headless weston won't do. It has wl_shm and no dma-bufs, keeps the
/// fds the client sends from it closed, and ignores the requests it doesn't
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

    const max_objects = 1024;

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
    };

    /// By global name, from 1.
    const globals = [_]Interface{ .wl_compositor, .xdg_wm_base, .wl_shm, .wp_presentation };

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

    fn listen() Fake {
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
        var fake: Fake = .{ .listener = listener };
        fake.objects[1] = .wl_display;
        return fake;
    }

    fn accept(fake: *Fake) void {
        deadline.waitFor("the example to connect to the fake compositor");
        fake.connection = switch (linux.accept(fake.listener, .{})) {
            .fd => |fd| fd,
            .errno => |e| errExit("accept failed, errno {d}", .{@backingInt(e)}),
        };
        linux.close(.socket, fake.listener);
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
                    for (globals, 1..) |global, name| {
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
                if (name == 0 or name > globals.len) errExit("a bind of global {d}", .{name});
                const size = argU32(args, 4);
                // the new id follows the interface's name and the version
                const id_offset = 8 + std.mem.alignForward(u32, size, 4) + 4;
                _ = fake.newObject(globals[name - 1], args, id_offset);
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
            .wl_shm => if (request.opcode == wl_shm_create_pool) {
                _ = fake.newObject(.wl_shm_pool, args, 0);
            },
            .wl_shm_pool => switch (request.opcode) {
                wl_shm_pool_create_buffer => _ = fake.newObject(.wl_buffer, args, 0),
                wl_shm_pool_destroy => fake.destroy(request.sender),
                else => {},
            },
            .wl_buffer => if (request.opcode == wl_buffer_destroy) fake.destroy(request.sender),
            .wp_presentation => if (request.opcode == wp_presentation_feedback) {
                fake.feedbacks.push(fake.newObject(.wp_presentation_feedback, args, 4));
            },
            .wl_surface => switch (request.opcode) {
                wl_surface_attach => fake.attached = argU32(args, 0),
                wl_surface_commit => if (fake.attached) |buffer| {
                    fake.commits.push(buffer);
                    fake.attached = null;
                },
                else => {},
            },
            .xdg_toplevel, .wp_presentation_feedback => {},
        }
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
        const interface = (if (sender < max_objects) fake.objects[sender] else null) orelse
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

    /// recv drops the fds the client sends, which closes them.
    fn receive(fake: *Fake) usize {
        const size = switch (linux.recv(fake.connection, fake.buffer[fake.end..], 0)) {
            .size => |size| size,
            .errno => |e| errExit("recv from the example failed, errno {d}", .{@backingInt(e)}),
        };
        fake.end += size;
        return size;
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
        // version
        writer.writeInt(u32, 1, .little) catch unreachable;
        fake.sendBytes(registry, wl_registry_global, writer.buffered());
    }

    fn send(fake: *Fake, object: u32, opcode: u16, args: []const u32) void {
        fake.sendBytes(object, opcode, std.mem.sliceAsBytes(args));
    }

    fn sendBytes(fake: *Fake, object: u32, opcode: u16, args: []const u8) void {
        var message: [8 + 64]u8 = undefined;
        const size: u32 = @intCast(8 + args.len);
        std.mem.writeInt(u32, message[0..4], object, .little);
        std.mem.writeInt(u32, message[4..8], size << 16 | opcode, .little);
        @memcpy(message[8..size], args);
        var sent: usize = 0;
        while (sent < size) {
            sent += switch (linux.send(fake.connection, message[sent..size], 0)) {
                .size => |n| n,
                .errno => |e| errExit("send to the example failed, errno {d}", .{@backingInt(e)}),
            };
        }
    }
};

const wayland_display_variable = "WAYLAND_DISPLAY=" ++ test_server.socket_name;

/// With the environment of parent, less any display server's, and the test's
/// server's and extra's variables.
fn startExample(
    path: [:0]const u8,
    parent: std.process.Environ,
    extra: []const [*:0]const u8,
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
        if (count == max_variables - own.len - extra.len) {
            errExit("over {d} environment variables", .{count});
        }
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
    const argv = [_:null]?[*:0]const u8{path.ptr};
    return switch (linux.clone3(.fork_pidfd)) {
        .child => execExample(path, &argv, &env),
        .parent => |parent_of| .{ .pid = parent_of.pid, .pidfd = parent_of.pidfd },
        .parent_errno => |e| errExit("clone3 failed, errno {d}", .{@backingInt(e)}),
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
    while (!logHas("info(sop): attached window 0 ")) {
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
    if (!std.mem.eql(u8, exe, "/memfd:sop (deleted)")) {
        errExit("sop runs {s}, not its memfd", .{exe});
    }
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
    while (std.mem.count(u8, readLog(), "info(sop): attached window 0 ") < attached) {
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
    server.stop();
    server_running = false;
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
    if (server_running) server.printLog();
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    printLogs();
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
const temp_dir = @import("temp_dir");
const test_server = @import("server");
const proto = @import("proto");
const x11 = @import("x11");
