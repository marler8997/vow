//! Display servers a test starts for itself, private to it: each runs in its
//! own runtime directory, logs to a memfd the test prints when it fails, and
//! dies with the test's thread that started it.

pub const Kind = enum {
    /// MIT-SHM, since it has no DRI3.
    xvfb,
    /// wl_shm, from weston's pixman renderer.
    weston_pixman,
    /// dma-bufs, from weston's GL renderer.
    weston_gl,
    /// dma-bufs through DRI3, from an Xwayland on weston's GL renderer.
    xwayland,
    /// wl_shm, from sway's pixman renderer. sway tiles a window to fill its
    /// 1280x720 output, which resizes it.
    sway_pixman,
    /// dma-bufs, from sway's GLES2 renderer, which needs a GPU's render node.
    sway_gles2,
    /// MIT-SHM, from Xvfb at 1280x720, with KWin's X11 window manager in a
    /// desktop session, which reparents a window into its frame. A client
    /// waits for KWin to set _NET_SUPPORTING_WM_CHECK.
    kwin_x11,
    /// wl_shm, since the dma-buf feedback of KWin's virtual backend names no
    /// GPU, from KWin on OpenGL in a desktop session. KWin 5 has no
    /// wp_presentation, so frame callbacks pace the app.
    kwin_opengl,
    /// As kwin_opengl, with KWin rendering with QPainter.
    kwin_qpainter,
    /// dma-bufs, from headless GNOME Shell, which shows a frame as soon as
    /// it has it, not at its output's 60 Hz.
    gnome,
    /// dma-bufs through DRI3, from GNOME Shell's Xwayland, whose window
    /// manager reparents a window into its frame.
    gnome_x11,

    fn hasSession(kind: Kind) bool {
        return switch (kind) {
            .xvfb, .weston_pixman, .weston_gl, .xwayland, .sway_pixman, .sway_gles2 => false,
            .kwin_x11, .kwin_opengl, .kwin_qpainter, .gnome, .gnome_x11 => true,
        };
    }
};

pub const StartOptions = struct {
    /// A directory with libwayland-server.so.0 from wayland 1.22, which KWin 5
    /// needs.
    libwayland_server_1_22: ?[]const u8 = null,
};

pub const Server = struct {
    kind: Kind,
    /// The display server or weston; Xwayland on weston, or a desktop
    /// session's D-Bus daemon; and the session's window manager or compositor.
    pids: [3]?std.os.linux.pid_t = @splat(null),
    log: std.os.linux.fd_t,
    runtime_dir: temp_dir.TempDir,
    /// ":N" for an X server.
    x11_display: [16]u8 = undefined,
    x11_display_size: usize = 0,
    /// The display number whose lock file startX11 made, for stop to remove.
    x11_lock: ?u32 = null,
    /// A desktop session's.
    bus_address: [256]u8 = undefined,
    bus_address_size: usize = 0,
    script_count: u32 = 0,
    /// Where KWin puts a loaded script's D-Bus object, which its version
    /// decides.
    kwin_scripts: ?KwinScripts = null,
    /// GNOME Shell's Xwayland's.
    xauthority: [std.os.linux.PATH_MAX]u8 = undefined,
    xauthority_size: usize = 0,

    /// Waits for the server to take connections. parent's PATH finds it.
    pub fn start(
        server: *Server,
        kind: Kind,
        parent: std.process.Environ,
        options: StartOptions,
    ) void {
        server.* = .{
            .kind = kind,
            .log = switch (linux.memfdCreate("display server log", .{})) {
                .fd => |fd| fd,
                .errno => |e| exit("memfd_create failed, errno {d}", .{@backingInt(e)}),
            },
            .runtime_dir = .create(),
        };
        // so its writers keep writing from the start after clearLog
        switch (linux.setfl(server.log, .{ .ACCMODE = .RDWR, .APPEND = true })) {
            .SUCCESS => {},
            else => |e| exit("fcntl F_SETFL of the log failed, errno {d}", .{@backingInt(e)}),
        }
        const slot = std.mem.indexOfScalar(?*Server, &started, null) orelse
            exit("over {d} servers started at once", .{started.len});
        started[slot] = server;
        const path = parent.getPosix("PATH") orelse exit("no PATH to find the server in", .{});
        switch (kind) {
            .xvfb => server.startX11(path, &.{
                "Xvfb", "-displayfd", "3", "-screen", "0", "1024x768x24", "-nolisten", "tcp",
            }, 0),
            .weston_pixman => server.startWeston(path, "--renderer=pixman"),
            .weston_gl => server.startWeston(path, "--renderer=gl"),
            .xwayland => {
                server.startWeston(path, "--renderer=gl");
                server.startX11(path, &.{
                    "Xwayland", "-displayfd", "3", "-geometry", "1024x768", "-noreset",
                }, 1);
            },
            .sway_pixman => server.startSway(path, "WLR_RENDERER=pixman"),
            .sway_gles2 => server.startSway(path, "WLR_RENDERER=gles2"),
            .kwin_x11 => server.startKwinX11(path),
            .kwin_opengl => server.startKwinWayland(path, options, .opengl),
            .kwin_qpainter => server.startKwinWayland(path, options, .qpainter),
            .gnome => server.startGnome(path, .{ .x11 = false }),
            .gnome_x11 => server.startGnome(path, .{ .x11 = true }),
        }
    }

    /// The name of a Wayland server's socket, in its runtime directory.
    pub fn waylandDisplay(server: *const Server) [:0]const u8 {
        return switch (server.kind) {
            .weston_pixman, .weston_gl, .kwin_opengl, .kwin_qpainter, .gnome => socket_name,
            .sway_pixman, .sway_gles2 => sway_socket_name,
            .xvfb, .xwayland, .kwin_x11, .gnome_x11 => unreachable,
        };
    }

    /// Runs a sway command, such as "kill", through sway's IPC socket.
    pub fn swayCommand(server: *const Server, command: []const u8) void {
        var path: [temp_dir.path_size + 64]u8 = undefined;
        const address = linux.UnixAddress.init(std.fmt.bufPrint(
            &path,
            "{s}/" ++ sway_ipc_name,
            .{server.runtime_dir.slice()},
        ) catch unreachable) orelse exit("sway's IPC socket path is too long", .{});
        const fd = switch (linux.socket(.unix_stream, .{})) {
            .fd => |fd| fd,
            .errno => |e| exit("socket failed, errno {d}", .{@backingInt(e)}),
        };
        defer linux.close(.socket, fd);
        switch (linux.connect(.unix, fd, &address)) {
            .SUCCESS => {},
            else => |e| exit("connect to sway's IPC socket failed, errno {d}", .{@backingInt(e)}),
        }
        const ipc_magic = "i3-ipc";
        const run_command = 0;
        var message: [ipc_magic.len + 8 + 64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&message);
        writer.writeAll(ipc_magic) catch unreachable;
        writer.writeInt(u32, @intCast(command.len), .little) catch unreachable;
        writer.writeInt(u32, run_command, .little) catch unreachable;
        writer.writeAll(command) catch exit("the sway command '{s}' is too long", .{command});
        if (linux.writeAll(fd, writer.buffered())) |incomplete| {
            exit("write to sway's IPC socket failed, errno {d}", .{
                @backingInt(incomplete.errno),
            });
        }
        deadline.waitFor("sway to answer its IPC command");
        var header: [ipc_magic.len + 8]u8 = undefined;
        readExact(fd, &header, "sway's IPC answer");
        const size = std.mem.readInt(u32, header[ipc_magic.len..][0..4], .little);
        var answer_buffer: [256]u8 = undefined;
        if (size > answer_buffer.len) {
            exit("sway's answer to '{s}' is {d} bytes", .{ command, size });
        }
        const answer = answer_buffer[0..size];
        readExact(fd, answer, "sway's IPC answer");
        if (std.mem.indexOf(u8, answer, "\"success\": true") == null) {
            exit("sway answered '{s}' with '{s}'", .{ command, answer });
        }
    }

    /// How many times text is in the server's log so far.
    pub fn logCount(server: *const Server, text: []const u8) usize {
        var buffer: [1 << 16]u8 = undefined;
        // a match can span two reads, so each keeps the end of the last
        const keep = text.len - 1;
        var kept: usize = 0;
        var offset: u63 = 0;
        var count: usize = 0;
        while (true) {
            const size = switch (linux.preadAll(server.log, buffer[kept..], offset)) {
                .full => buffer.len - kept,
                .eof => |size| size,
                .fail => |fail| exit("read of the server's log failed, errno {d}", .{
                    @backingInt(fail.errno),
                }),
            };
            const filled = buffer[0 .. kept + size];
            count += std.mem.count(u8, filled, text);
            if (kept + size < buffer.len) return count;
            offset += @intCast(size);
            kept = @min(keep, filled.len);
            std.mem.copyForwards(u8, buffer[0..kept], filled[filled.len - kept ..]);
        }
    }

    pub fn environment(server: *const Server, parent: std.process.Environ) display.Environment {
        return switch (server.kind) {
            .xvfb, .xwayland, .kwin_x11 => .{ .x11 = .{
                .display = .{ .DISPLAY = server.x11_display[0..server.x11_display_size] },
                .auth = .init(parent),
            } },
            .gnome_x11 => .{ .x11 = .{
                .display = .{ .DISPLAY = server.x11_display[0..server.x11_display_size] },
                .auth = .{ .data = .{
                    .XAUTHORITY = server.xauthority[0..server.xauthority_size],
                } },
            } },
            .weston_pixman,
            .weston_gl,
            .sway_pixman,
            .sway_gles2,
            .kwin_opengl,
            .kwin_qpainter,
            .gnome,
            => .{ .wayland = .{
                .WAYLAND_DISPLAY = server.waylandDisplay(),
                .XDG_RUNTIME_DIR = server.runtime_dir.slice(),
            } },
        };
    }

    /// Ends the server and removes its runtime directory.
    pub fn stop(server: *Server) void {
        // first, so a failure in it doesn't stop it again
        started[std.mem.indexOfScalar(?*Server, &started, server).?] = null;
        deadline.waitFor("the display server to exit");
        // KWin's X11 window manager crashes if its X server goes first
        if (server.kind.hasSession()) server.stopSession();
        // Xwayland before the weston it's a client of
        for ([_]usize{ 2, 1, 0 }) |index| {
            const pid = server.pids[index] orelse continue;
            signalTree(pid, stopSignal(), .{ .await_descendants = false });
            // A test that failed can leave the server stopped, and a stopped
            // process acts on SIGTERM only once it continues. The descendants
            // that reap doesn't wait for, such as the sway that NixOS's
            // dbus-run-session wrapper runs, can still be removing their
            // files in the runtime directory.
            signalTree(pid, .CONT, .{ .await_descendants = true });
            server.reap(index);
        }
        if (server.x11_lock) |number| {
            var lock_path: [lock_path_size:0]u8 = undefined;
            const path = lockPath(&lock_path, number);
            switch (std.os.linux.errno(std.os.linux.unlink(path))) {
                .SUCCESS => {},
                else => |e| exit("unlink of {s} failed, errno {d}", .{ path, @backingInt(e) }),
            }
        }
        server.runtime_dir.remove();
        linux.close(.memfd, server.log);
    }

    /// How many times the log has a Wayland event that WAYLAND_DEBUG=server
    /// logged, "interface@id.event(", or "interface#id.event(" from newer
    /// libwayland.
    pub fn logEventCount(server: *const Server, interface: []const u8, event: []const u8) usize {
        var buffer: [1 << 16]u8 = undefined;
        // an event can span two reads, so each keeps the end of the last, and
        // counts only the events that end past what it kept
        const max_size = interface.len + 1 + 10 + 1 + event.len + 1;
        var kept: usize = 0;
        var offset: u63 = 0;
        var count: usize = 0;
        while (true) {
            const size = switch (linux.preadAll(server.log, buffer[kept..], offset)) {
                .full => buffer.len - kept,
                .eof => |size| size,
                .fail => |fail| exit("read of the server's log failed, errno {d}", .{
                    @backingInt(fail.errno),
                }),
            };
            const filled = buffer[0 .. kept + size];
            var search_from: usize = 0;
            while (std.mem.indexOfPos(u8, filled, search_from, interface)) |at| {
                search_from = at + 1;
                const rest = filled[at + interface.len ..];
                const end = eventSize(rest, event) orelse continue;
                if (at + interface.len + end > kept) count += 1;
            }
            if (kept + size < buffer.len) return count;
            offset += @intCast(size);
            kept = @min(max_size - 1, filled.len);
            std.mem.copyForwards(u8, buffer[0..kept], filled[filled.len - kept ..]);
        }
    }

    /// Runs argv[0], found in path, and returns its stdout, which it reads
    /// into buffer. Its stderr goes to the log.
    fn runCommand(
        server: *const Server,
        path: []const u8,
        argv: []const [*:0]const u8,
        env: [*:null]const ?[*:0]const u8,
        buffer: []u8,
    ) []const u8 {
        return server.tryCommand(path, argv, env, buffer) orelse {
            server.printLog();
            var command: [1024]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&command);
            for (argv, 0..) |arg, index| {
                if (index != 0) writer.writeByte(' ') catch break;
                writer.writeAll(std.mem.span(arg)) catch break;
            }
            exit("'{s}' failed, and its stderr ends the log above", .{writer.buffered()});
        };
    }

    /// As runCommand, or null if it exits with a code other than 0.
    fn tryCommand(
        server: *const Server,
        path: []const u8,
        argv: []const [*:0]const u8,
        env: [*:null]const ?[*:0]const u8,
        buffer: []u8,
    ) ?[]const u8 {
        var argv_buffer: [16:null]?[*:0]const u8 = @splat(null);
        for (argv, 0..) |arg, index| argv_buffer[index] = arg;
        const name = std.mem.span(argv[0]);
        const output = switch (linux.memfdCreate("command output", .{})) {
            .fd => |fd| fd,
            .errno => |e| exit("memfd_create failed, errno {d}", .{@backingInt(e)}),
        };
        defer linux.close(.memfd, output);
        const child = switch (linux.clone(.fork_pidfd, .{ .exit_signal = .CHLD })) {
            .child => {
                const e = execChild(output, server.log, null, argv[0], path, &argv_buffer, env);
                // only syscalls, so formatting into a buffer, not std.log
                var message: [128]u8 = undefined;
                const text = std.fmt.bufPrint(&message, "exec of {s} failed, errno {d}\n", .{
                    name,
                    @backingInt(e),
                }) catch "exec failed\n";
                _ = linux.writeAll(server.log, text);
                std.os.linux.exit(127);
            },
            .parent => |parent| parent,
            .parent_errno => |e| exit("clone failed, errno {d}", .{@backingInt(e)}),
        };
        defer linux.close(.pidfd, child.pidfd);
        switch (linux.waitid(child.pidfd, .reap)) {
            .exit => |child_exit| switch (child_exit) {
                .exited => |code| if (code != 0) return null,
                else => {
                    server.printLog();
                    exit("{s} ended with {any}", .{ name, child_exit });
                },
            },
            .errno => |e| exit("waitid on {s} failed, errno {d}", .{ name, @backingInt(e) }),
        }
        return switch (linux.preadAll(output, buffer, 0)) {
            .full => exit("{s}'s output is over {d} bytes", .{ name, buffer.len }),
            .eof => |size| buffer[0..size],
            .fail => |fail| exit("read of {s}'s output failed, errno {d}", .{
                name,
                @backingInt(fail.errno),
            }),
        };
    }

    /// For a test that runs long, so its log holds only what came after.
    pub fn clearLog(server: *const Server) void {
        switch (linux.ftruncate(server.log, 0)) {
            .SUCCESS => {},
            else => |e| exit("ftruncate of the log failed, errno {d}", .{@backingInt(e)}),
        }
    }

    /// For a test that failed: what the server knows of its outputs and
    /// windows, which says why it shows no frames. weston's scene graph has
    /// its views, the outputs each is on, and the outputs' repaint status.
    /// KWin's support information has its outputs and its compositing.
    pub fn printState(server: *const Server, parent: std.process.Environ) void {
        switch (server.kind) {
            .weston_pixman, .weston_gl, .xwayland => server.printSceneGraph(parent),
            .kwin_x11, .kwin_opengl, .kwin_qpainter => server.printKwinSupportInformation(parent),
            else => {},
        }
    }

    fn printKwinSupportInformation(server: *const Server, parent: std.process.Environ) void {
        const path = parent.getPosix("PATH") orelse exit("no PATH to find gdbus in", .{});
        var env: Env = .{};
        server.sessionEnv(&env, path);
        var output: [1 << 16]u8 = undefined;
        deadline.rearm();
        deadline.waitFor("KWin to print its support information");
        const information = server.tryCommand(path, &.{
            "gdbus",  "call",         "--session",
            "--dest", "org.kde.KWin", "--object-path",
            "/KWin",  "--method",     "org.kde.KWin.supportInformation",
        }, &env.vars, &output) orelse return std.debug.print(
            "gdbus failed on {t}, whose log has its stderr\n",
            .{server.kind},
        );
        // gdbus prints the string escaped, with its newlines as \n
        std.debug.print("{t}'s support information:\n", .{server.kind});
        var lines = std.mem.splitSequence(u8, information, "\\n");
        while (lines.next()) |line| std.debug.print("{s}\n", .{line});
    }

    fn printSceneGraph(server: *const Server, parent: std.process.Environ) void {
        const path = parent.getPosix("PATH") orelse exit("no PATH to find weston-debug in", .{});
        var env: Env = .{};
        env.add("XDG_RUNTIME_DIR={s}", .{server.runtime_dir.slice()});
        env.add("WAYLAND_DISPLAY=" ++ socket_name, .{});
        var output: [1 << 16]u8 = undefined;
        deadline.rearm();
        deadline.waitFor("weston-debug to print weston's scene graph");
        const graph = server.tryCommand(
            path,
            &.{ "weston-debug", "scene-graph" },
            &env.vars,
            &output,
        ) orelse return std.debug.print(
            "weston-debug failed on {t}, whose log has its stderr\n",
            .{server.kind},
        );
        std.debug.print("{t}'s scene graph:\n{s}", .{ server.kind, graph });
    }

    /// For a test that failed.
    pub fn printLog(server: *const Server) void {
        std.debug.print("{t}'s log:\n", .{server.kind});
        var buffer: [4096]u8 = undefined;
        var offset: u63 = 0;
        while (true) {
            const size = switch (linux.preadAll(server.log, &buffer, offset)) {
                .full => buffer.len,
                .eof => |size| size,
                .fail => |fail| {
                    std.log.err("read of the server's log failed, errno {d}", .{
                        @backingInt(fail.errno),
                    });
                    return;
                },
            };
            std.debug.print("{s}", .{buffer[0..size]});
            if (size < buffer.len) return;
            offset += buffer.len;
        }
    }

    /// Without the desktop shell's startup curtain, which covers the output
    /// until weston-desktop-shell is ready, up to 15 s on a slow disk.  From
    /// weston 14, a covered window gets no frame callbacks, so Xwayland
    /// completes none of its window's presents.  Without the idle timeout
    /// either, after which, 300 s without input, the shell fades the output
    /// out and hides every window, whose commits then get no presentation
    /// feedback.
    fn startWeston(server: *Server, path: []const u8, renderer: [*:0]const u8) void {
        var config_path: [temp_dir.path_size + 16:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&config_path, "{s}/weston.ini", .{
            server.runtime_dir.slice(),
        }, 0) catch unreachable;
        writeFile(
            &config_path,
            "[core]\nidle-time=0\n[shell]\nstartup-animation=none\n",
            0o600,
        );
        var config_option: [temp_dir.path_size + 32:0]u8 = undefined;
        var dir_variable: [temp_dir.path_size + 32:0]u8 = undefined;
        const env = [_:null]?[*:0]const u8{
            runtimeDirVariable(&dir_variable, server.runtime_dir.slice()),
            null,
        };
        server.pids[0] = server.spawn(path, &.{
            "weston",
            "--backend=headless",
            renderer,
            "--socket=" ++ socket_name,
            // every request and event, for a failure's log
            "--logger-scopes=log,proto",
            // for printSceneGraph
            "--debug",
            (std.fmt.bufPrintSentinel(&config_option, "--config={s}", .{
                std.mem.sliceTo(&config_path, 0),
            }, 0) catch unreachable).ptr,
        }, &env, null);
        deadline.waitFor("weston to start");
        server.awaitSocket(socket_name);
    }

    /// With no border or title bar, so the window fills the output, and
    /// logging every Wayland request and event, which counts the frames
    /// presented.
    fn startSway(server: *Server, path: []const u8, renderer: [*:0]const u8) void {
        var config_path: [temp_dir.path_size + 16:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&config_path, "{s}/sway.cfg", .{
            server.runtime_dir.slice(),
        }, 0) catch unreachable;
        writeFile(&config_path, "xwayland disable\ndefault_border none\n", 0o600);
        var dir_variable: [temp_dir.path_size + 32:0]u8 = undefined;
        var path_variable: [4096:0]u8 = undefined;
        var sock_variable: [temp_dir.path_size + 32:0]u8 = undefined;
        const env = [_:null]?[*:0]const u8{
            runtimeDirVariable(&dir_variable, server.runtime_dir.slice()),
            // for the commands sway runs
            (std.fmt.bufPrintSentinel(&path_variable, "PATH={s}", .{path}, 0) catch
                exit("PATH is over {d} bytes", .{path_variable.len})).ptr,
            // its own pid names its socket otherwise, and on NixOS, sway is
            // the child of the dbus-run-session the test starts
            (std.fmt.bufPrintSentinel(&sock_variable, "SWAYSOCK={s}/" ++ sway_ipc_name, .{
                server.runtime_dir.slice(),
            }, 0) catch unreachable).ptr,
            "WLR_BACKENDS=headless",
            "WLR_LIBINPUT_NO_DEVICES=1",
            "WAYLAND_DEBUG=server",
            renderer,
            null,
        };
        server.pids[0] = server.spawn(path, &.{
            "sway", "--unsupported-gpu", "-c", &config_path,
        }, &env, null);
        deadline.waitFor("sway to start");
        server.awaitSocket(sway_socket_name);
    }

    fn startKwinX11(server: *Server, path: []const u8) void {
        // KWin 6.8 has no X11 window manager
        if (!onPath(path, "kwin_x11")) exit(
            "kwin_x11 isn't installed, and -Dskip-mode=x11_kwin skips the tests that need it",
            .{},
        );
        server.startX11(path, &.{
            "Xvfb", "-displayfd", "3", "-screen", "0", "1280x720x24", "-nolisten", "tcp",
        }, 0);
        server.startSession(path, &.{
            // KWin waits on D-Bus starting it, which aborts with no DISPLAY
            "org.kde.kglobalaccel",
        });
        var env: Env = .{};
        server.sessionEnv(&env, path);
        env.add("DISPLAY={s}", .{server.x11_display[0..server.x11_display_size]});
        server.kwin_scripts = server.kwinScripts(path, "kwin_x11", &env.vars);
        server.pids[2] = server.spawn(path, &.{ "kwin_x11", "--no-kactivities" }, &env.vars, null);
    }

    /// KWin 5 defines its own wl_shm_interface, which libwayland-server 1.23
    /// and newer finds too old to make the wl_shm global with, so then KWin
    /// restarts with 1.22.
    fn startKwinWayland(
        server: *Server,
        path: []const u8,
        options: StartOptions,
        renderer: KwinRenderer,
    ) void {
        server.startSession(path, &.{});
        // kwin_wayland's file capability hides its environ from stopSession,
        // and makes the loader ignore LD_LIBRARY_PATH; the copy has none
        var kwin: [temp_dir.path_size + 16:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&kwin, "{s}/kwin_wayland", .{
            server.runtime_dir.slice(),
        }, 0) catch unreachable;
        copyExecutable(path, "kwin_wayland", &kwin);
        server.spawnKwinWayland(path, &kwin, renderer, null);
        const no_shm = "implemented version for 'wl_shm' higher";
        if (server.logCount(no_shm) == 0) return;
        switch (linux.kill(server.pids[2].?, .TERM)) {
            .SUCCESS => {},
            else => |e| exit("kill of KWin failed, errno {d}", .{@backingInt(e)}),
        }
        deadline.waitFor("KWin to exit for its restart");
        server.reap(2);
        for ([_][]const u8{ "", ".lock" }) |suffix| {
            var socket_path: [temp_dir.path_size + 32:0]u8 = undefined;
            _ = std.fmt.bufPrintSentinel(&socket_path, "{s}/" ++ socket_name ++ "{s}", .{
                server.runtime_dir.slice(),
                suffix,
            }, 0) catch unreachable;
            switch (linux.unlink(.cwd, &socket_path, 0)) {
                .SUCCESS => {},
                else => |e| exit("unlink of {s} failed, errno {d}", .{
                    &socket_path,
                    @backingInt(e),
                }),
            }
        }
        const lib = options.libwayland_server_1_22 orelse exit(
            "KWin 5 needs libwayland-server 1.22, which test/build.zig builds for the kwin modes",
            .{},
        );
        server.spawnKwinWayland(path, &kwin, renderer, lib);
        if (server.logCount(no_shm) > 1) {
            server.printLog();
            exit("KWin has no wl_shm with the libwayland-server 1.22 in {s}", .{lib});
        }
    }

    const KwinRenderer = enum { opengl, qpainter };

    const KwinScripts = enum {
        /// KWin 5's: /<id>
        root,
        /// KWin 6's: /Scripting/Script<id>
        scripting,
    };

    fn kwinScripts(
        server: *const Server,
        path: []const u8,
        kwin: [*:0]const u8,
        env: [*:null]const ?[*:0]const u8,
    ) KwinScripts {
        var output: [256]u8 = undefined;
        const version = server.runCommand(path, &.{ kwin, "--version" }, env, &output);
        const prefix = "kwin ";
        if (!std.mem.startsWith(u8, version, prefix)) {
            exit("{s} --version printed '{s}'", .{ kwin, version });
        }
        const rest = version[prefix.len..];
        const major_text = rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse
            exit("{s} --version printed '{s}'", .{ kwin, version })];
        const major = std.fmt.parseInt(u8, major_text, 10) catch
            exit("{s} --version printed '{s}'", .{ kwin, version });
        return switch (major) {
            5 => .root,
            6 => .scripting,
            else => exit("{s} is KWin {d}, which the tests don't know", .{ kwin, major }),
        };
    }

    fn spawnKwinWayland(
        server: *Server,
        path: []const u8,
        kwin: [*:0]const u8,
        renderer: KwinRenderer,
        library_path: ?[]const u8,
    ) void {
        var env: Env = .{};
        server.sessionEnv(&env, path);
        server.kwin_scripts = server.kwinScripts(path, kwin, &env.vars);
        // it logs every request and event, which counts the frames shown
        env.add("WAYLAND_DEBUG=server", .{});
        // its warnings go to the journal otherwise, not its log
        env.add("QT_FORCE_STDERR_LOGGING=1", .{});
        switch (renderer) {
            .opengl => {},
            .qpainter => env.add("KWIN_COMPOSE=Q", .{}),
        }
        if (library_path) |dir| env.add("LD_LIBRARY_PATH={s}", .{dir});
        server.pids[2] = server.spawn(path, &.{
            kwin,               "--virtual", "--no-lockscreen", "--no-global-shortcuts",
            "--no-kactivities", "--socket",  socket_name,       "--width",
            "1280",             "--height",  "720",
        }, &env.vars, null);
        deadline.waitFor("KWin to start");
        server.awaitSocket(socket_name);
        if (renderer == .qpainter) {
            // KWin 6.8 keeps running without compositing when its platform
            // has no QPainter compositor, and so shows no window
            var output: [1 << 16]u8 = undefined;
            _ = server.runCommand(path, &.{
                "gdbus", "wait", "--session", "org.kde.KWin",
            }, &env.vars, &output);
            const information = server.runCommand(path, &.{
                "gdbus",  "call",         "--session",
                "--dest", "org.kde.KWin", "--object-path",
                "/KWin",  "--method",     "org.kde.KWin.supportInformation",
            }, &env.vars, &output);
            if (std.mem.indexOf(u8, information, "Compositing is not active") != null) {
                server.printLog();
                exit("{s} isn't compositing with KWIN_COMPOSE=Q, and its log above says why. " ++
                    "-Dskip-mode=kwin_qpainter skips the tests that need it.", .{kwin});
            }
        }
    }

    /// Runs JavaScript in KWin through its D-Bus scripting interface.
    pub fn kwinScript(server: *Server, parent: std.process.Environ, script: []const u8) void {
        const path = parent.getPosix("PATH") orelse exit("no PATH to find gdbus in", .{});
        server.script_count += 1;
        var file_path: [temp_dir.path_size + 32:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&file_path, "{s}/script{d}.js", .{
            server.runtime_dir.slice(),
            server.script_count,
        }, 0) catch unreachable;
        writeFile(&file_path, script, 0o600);
        var env: Env = .{};
        server.sessionEnv(&env, path);
        var output: [256]u8 = undefined;
        deadline.waitFor("KWin to load a script");
        const loaded = server.runCommand(path, &.{
            "gdbus",      "call",         "--session",
            "--dest",     "org.kde.KWin", "--object-path",
            "/Scripting", "--method",     "org.kde.kwin.Scripting.loadScript",
            &file_path,
        }, &env.vars, &output);
        // "(id,)\n", where id is -1 for a script it didn't load
        if (!std.mem.startsWith(u8, loaded, "(") or !std.mem.endsWith(u8, loaded, ",)\n")) {
            exit("KWin answered loadScript with '{s}'", .{loaded});
        }
        const id = std.fmt.parseInt(i32, loaded[1 .. loaded.len - 3], 10) catch
            exit("KWin answered loadScript with '{s}'", .{loaded});
        if (id < 0) {
            server.printLog();
            exit("KWin didn't load {s}", .{&file_path});
        }
        var object: [32:0]u8 = undefined;
        _ = switch (server.kwin_scripts.?) {
            .root => std.fmt.bufPrintSentinel(&object, "/{d}", .{id}, 0),
            .scripting => std.fmt.bufPrintSentinel(&object, "/Scripting/Script{d}", .{id}, 0),
        } catch unreachable;
        deadline.waitFor("KWin to run a script");
        const ran = server.runCommand(path, &.{
            "gdbus",         "call",  "--session", "--dest",                  "org.kde.KWin",
            "--object-path", &object, "--method",  "org.kde.kwin.Script.run",
        }, &env.vars, &output);
        if (!std.mem.eql(u8, ran, "()\n")) exit("KWin answered run with '{s}'", .{ran});
    }

    /// GNOME Shell runs the test's JavaScript only in its unsafe mode, which an
    /// extension turns on. With x11, it has Xwayland.
    fn startGnome(server: *Server, path: []const u8, options: struct { x11: bool }) void {
        const dir = server.runtime_dir.slice();
        // IBus with --xim starts ibus-x11, which can ignore SIGTERM. GNOME
        // Shell starts it from its PATH once Xwayland is up, and D-Bus from
        // its service file.
        var file_path: [temp_dir.path_size + 128:0]u8 = undefined;
        makePath(std.fmt.bufPrint(&file_path, "{s}/home/bin", .{dir}) catch unreachable);
        writeFile(std.fmt.bufPrintSentinel(&file_path, "{s}/home/bin/ibus-daemon", .{
            dir,
        }, 0) catch unreachable, "#!/bin/sh\n", 0o700);
        // gvfs and the document portal mount FUSE file systems in the runtime
        // directory, which outlive them and so keep it from being removed
        server.startSession(path, &.{
            "org.freedesktop.IBus",
            "org.gtk.vfs.Daemon",
            "org.freedesktop.portal.Documents",
        });
        var env: Env = .{};
        server.sessionEnv(&env, path);
        var output: [256]u8 = undefined;
        const version = server.runCommand(path, &.{
            "gnome-shell",
            "--version",
        }, &env.vars, &output);
        const version_prefix = "GNOME Shell ";
        if (!std.mem.startsWith(u8, version, version_prefix)) {
            exit("gnome-shell --version printed '{s}'", .{version});
        }
        const major = version[version_prefix.len..][0 .. std.mem.indexOfScalar(
            u8,
            version[version_prefix.len..],
            '.',
        ) orelse exit("gnome-shell --version printed '{s}'", .{version})];
        const extension = "{s}/home/data/gnome-shell/extensions/vow-test@vow";
        makePath(std.fmt.bufPrint(&file_path, extension, .{dir}) catch unreachable);
        var content: [512]u8 = undefined;
        writeFile(std.fmt.bufPrintSentinel(&file_path, extension ++ "/metadata.json", .{
            dir,
        }, 0) catch unreachable, std.fmt.bufPrint(&content,
            \\{{"uuid": "vow-test@vow", "name": "vow test", "description": "unsafe mode",
            \\    "shell-version": ["{s}"]}}
            \\
        , .{major}) catch unreachable, 0o600);
        writeFile(std.fmt.bufPrintSentinel(&file_path, extension ++ "/extension.js", .{
            dir,
        }, 0) catch unreachable,
            \\import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
            \\export default class extends Extension {
            \\    enable() { global.context.unsafe_mode = true; }
            \\    disable() {}
            \\}
            \\
        , 0o600);
        const settings = "{s}/home/config/glib-2.0/settings";
        makePath(std.fmt.bufPrint(&file_path, settings, .{dir}) catch unreachable);
        writeFile(std.fmt.bufPrintSentinel(&file_path, settings ++ "/keyfile", .{
            dir,
        }, 0) catch unreachable,
            \\[org/gnome/shell]
            \\enabled-extensions=['vow-test@vow']
            \\disable-user-extensions=false
            \\
        , 0o600);
        // it logs every request and event, which counts the frames shown
        env.add("WAYLAND_DEBUG=server", .{});
        const argv = [_][*:0]const u8{
            "gnome-shell", "--headless",        "--wayland", "--virtual-monitor",
            "1280x720",    "--wayland-display", socket_name, "--no-x11",
        };
        // Xwayland is its default
        const used = if (options.x11) argv[0 .. argv.len - 1] else &argv;
        server.pids[2] = server.spawn(path, used, &env.vars, null);
        deadline.waitFor("GNOME Shell to start");
        server.awaitSocket(socket_name);
        deadline.waitFor("GNOME Shell's unsafe mode");
        while (true) {
            if (server.tryEval(path, "global.context.unsafe_mode", &output)) |result| {
                if (std.mem.eql(u8, result, "(true, 'true')\n")) break;
            }
            server.checkRunning();
            sleepMs(100);
        }
        // it starts in the overview
        _ = server.eval(path, "Main.overview.hide()", &output);
        if (!options.x11) return;
        server.x11_display_size = server.evalString(
            path,
            "imports.gi.GLib.getenv('DISPLAY')",
            &server.x11_display,
        );
        server.xauthority_size = server.evalString(
            path,
            "imports.gi.GLib.getenv('XAUTHORITY')",
            &server.xauthority,
        );
    }

    /// Runs JavaScript in GNOME Shell.
    pub fn gnomeEval(server: *const Server, parent: std.process.Environ, script: []const u8) void {
        const path = parent.getPosix("PATH") orelse exit("no PATH to find gdbus in", .{});
        var output: [256]u8 = undefined;
        deadline.waitFor("GNOME Shell to run the test's JavaScript");
        _ = server.eval(path, script, &output);
    }

    /// GNOME Shell's result for script, which must be a string, into buffer.
    fn evalString(server: *const Server, path: []const u8, script: []const u8, buffer: []u8) usize {
        var output: [512]u8 = undefined;
        const result = server.eval(path, script, &output);
        // the JSON of the string, quoted
        const prefix = "(true, '\"";
        const suffix = "\"')\n";
        if (!std.mem.startsWith(u8, result, prefix) or !std.mem.endsWith(u8, result, suffix) or
            result.len < prefix.len + suffix.len + 1)
        {
            exit("GNOME Shell's '{s}' gave '{s}'", .{ script, result });
        }
        const string = result[prefix.len .. result.len - suffix.len];
        if (string.len > buffer.len) exit("GNOME Shell's '{s}' gave '{s}'", .{ script, result });
        @memcpy(buffer[0..string.len], string);
        return string.len;
    }

    fn eval(server: *const Server, path: []const u8, script: []const u8, output: []u8) []const u8 {
        const result = server.tryEval(path, script, output) orelse {
            server.printLog();
            exit("GNOME Shell didn't run '{s}'", .{script});
        };
        if (!std.mem.startsWith(u8, result, "(true, ")) {
            exit("GNOME Shell's '{s}' failed: {s}", .{ script, result });
        }
        return result;
    }

    fn tryEval(
        server: *const Server,
        path: []const u8,
        script: []const u8,
        output: []u8,
    ) ?[]const u8 {
        var env: Env = .{};
        server.sessionEnv(&env, path);
        var script_buffer: [1024:0]u8 = undefined;
        const script_z = std.fmt.bufPrintSentinel(&script_buffer, "{s}", .{script}, 0) catch
            exit("the script '{s}' is over {d} bytes", .{ script, script_buffer.len });
        return server.tryCommand(path, &.{
            "gdbus",            "call",            "--session",
            "--dest",           "org.gnome.Shell", "--object-path",
            "/org/gnome/Shell", "--method",        "org.gnome.Shell.Eval",
            script_z,
        }, &env.vars, output);
    }

    /// Starts a desktop session's D-Bus session bus, at pids[1], for the
    /// environment sessionEnv gives. The bus fails to start the services
    /// named.
    fn startSession(server: *Server, path: []const u8, stubbed_services: []const []const u8) void {
        const dir = server.runtime_dir.slice();
        // the bus takes XDG_DATA_HOME's service files before the system's
        var services: [temp_dir.path_size + 32]u8 = undefined;
        const services_dir = std.fmt.bufPrint(&services, "{s}/home/data/dbus-1/services", .{
            dir,
        }) catch unreachable;
        makePath(services_dir);
        for (stubbed_services) |name| {
            var file_path: [temp_dir.path_size + 128:0]u8 = undefined;
            _ = std.fmt.bufPrintSentinel(&file_path, "{s}/{s}.service", .{
                services_dir,
                name,
            }, 0) catch exit("the service name {s} is too long", .{name});
            var content: [256]u8 = undefined;
            writeFile(&file_path, std.fmt.bufPrint(
                &content,
                "[D-BUS Service]\nName={s}\nExec=/bin/false\n",
                .{name},
            ) catch exit("the service name {s} is too long", .{name}), 0o600);
        }
        const pipe = switch (linux.pipe2(.{})) {
            .fds => |fds| fds,
            .errno => |e| exit("pipe2 failed, errno {d}", .{@backingInt(e)}),
        };
        var env: Env = .{};
        server.sessionEnv(&env, path);
        server.pids[1] = server.spawn(path, &.{
            "dbus-daemon", "--session", "--nofork", "--print-address=3",
        }, &env.vars, pipe[1]);
        linux.close(.pipe, pipe[1]);
        defer linux.close(.pipe, pipe[0]);
        deadline.waitFor("dbus-daemon to start");
        server.bus_address_size = readLine(
            pipe[0],
            &server.bus_address,
            "dbus-daemon's address",
        ) orelse server.lineMissing("dbus-daemon's address");
    }

    fn lineMissing(server: *const Server, what: []const u8) noreturn {
        server.printLog();
        exit("the pipe for {s} closed before a line", .{what});
    }

    /// A desktop session's environment: private XDG directories in the
    /// runtime directory, the session's bus once it started, and
    /// session_variable, which stopSession finds its processes by.
    fn sessionEnv(server: *const Server, env: *Env, path: []const u8) void {
        const dir = server.runtime_dir.slice();
        env.add("PATH={s}/home/bin:{s}", .{ dir, path });
        env.add("HOME={s}/home", .{dir});
        env.add("XDG_RUNTIME_DIR={s}", .{dir});
        env.add("XDG_CONFIG_HOME={s}/home/config", .{dir});
        env.add("XDG_DATA_HOME={s}/home/data", .{dir});
        env.add("XDG_CACHE_HOME={s}/home/cache", .{dir});
        env.add("XDG_STATE_HOME={s}/home/state", .{dir});
        env.add("GSETTINGS_BACKEND=keyfile", .{});
        env.add(session_variable ++ "={s}", .{dir});
        if (server.bus_address_size != 0) {
            env.add("DBUS_SESSION_BUS_ADDRESS={s}", .{
                server.bus_address[0..server.bus_address_size],
            });
        }
    }

    /// Ends every process with the session's session_variable: its D-Bus
    /// daemon and window manager or compositor, and the services they
    /// started. A process with a file capability can't be found, since the
    /// kernel keeps others from reading its environ.
    fn stopSession(server: *Server) void {
        var variable_buffer: [temp_dir.path_size + 64]u8 = undefined;
        const variable = std.fmt.bufPrint(
            &variable_buffer,
            "\x00" ++ session_variable ++ "={s}\x00",
            .{server.runtime_dir.slice()},
        ) catch unreachable;
        deadline.waitFor("the desktop session's processes to exit");
        // the compositor first, which then stops its Xwayland and removes
        // the X lock files it made, where it otherwise exits on losing it
        if (server.pids[2]) |pid| {
            switch (std.os.linux.errno(std.os.linux.kill(pid, stopSignal()))) {
                .SUCCESS => {},
                else => |e| exit("kill of {d} failed, errno {d}", .{ pid, @backingInt(e) }),
            }
            server.reap(2);
        }
        var first = true;
        while (true) : (first = false) {
            var found = false;
            var procs: ProcIterator = undefined;
            procs.init();
            defer procs.deinit();
            while (procs.next()) |pid| {
                // environ has no leading NUL, so it gets one
                var environ: [1 << 17]u8 = undefined;
                environ[0] = 0;
                const size = readEnviron(pid, environ[1..]) orelse continue;
                if (std.mem.indexOf(u8, environ[0 .. 1 + size], variable) == null) continue;
                found = true;
                // a process starting late gets it too
                switch (linux.kill(pid, stopSignal())) {
                    .SUCCESS, .SRCH => {},
                    else => |e| exit("kill of {d} failed, errno {d}", .{ pid, @backingInt(e) }),
                }
            }
            if (first) for ([_]usize{ 2, 1 }) |index| {
                if (server.pids[index] != null) server.reap(index);
            };
            if (!found) return;
            sleepMs(5);
        }
    }

    /// Reads a line, which it returns without its newline, that a child
    /// writes to fd.
    /// Null if the pipe closed before a line.
    fn readLine(fd: std.os.linux.fd_t, buffer: []u8, what: []const u8) ?usize {
        var size: usize = 0;
        while (true) {
            if (size == buffer.len) exit("{s} is over {d} bytes", .{ what, buffer.len });
            const read = switch (linux.read(fd, buffer[size .. size + 1])) {
                .size => |read| read,
                .errno => |e| exit("read of {s} failed, errno {d}", .{ what, @backingInt(e) }),
            };
            if (read == 0) return null;
            if (buffer[size] == '\n') return size;
            size += 1;
        }
    }

    fn awaitSocket(server: *Server, name: []const u8) void {
        var socket_path: [temp_dir.path_size + 32:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&socket_path, "{s}/{s}", .{
            server.runtime_dir.slice(),
            name,
        }, 0) catch unreachable;
        while (true) {
            var stat: std.os.linux.Statx = undefined;
            switch (std.os.linux.errno(std.os.linux.statx(
                std.os.linux.AT.FDCWD,
                &socket_path,
                0,
                .{},
                &stat,
            ))) {
                .SUCCESS => return,
                .NOENT => {},
                else => |e| exit("statx of {s} failed, errno {d}", .{
                    &socket_path,
                    @backingInt(e),
                }),
            }
            server.checkRunning();
            sleepMs(5);
        }
    }

    const x11_socket_dir = "/tmp/.X11-unix";

    /// On the first display with neither a lock file nor a socket, since
    /// -displayfd's own search takes a display whose X server has neither,
    /// such as WSLg's, and deletes its socket. The X server writes the
    /// display's number to fd 3 once it's ready.
    fn startX11(
        server: *Server,
        path: []const u8,
        argv: []const [*:0]const u8,
        index: usize,
    ) void {
        // X servers make their socket there, which no option changes, and
        // their log only says it failed
        switch (std.os.linux.errno(std.os.linux.access(x11_socket_dir, std.os.linux.W_OK))) {
            .SUCCESS, .NOENT => {},
            .ROFS => exit(
                "{s} is on a read-only mount, so an X server can't make its socket there " ++
                    "(WSLg mounts it read-only; 'sudo mount -o remount,rw {s}' fixes that)",
                .{ x11_socket_dir, x11_socket_dir },
            ),
            .ACCES => exit("{s} isn't writable, so an X server can't make its socket there", .{x11_socket_dir}),
            else => |e| exit("access of {s} failed, errno {d}", .{ x11_socket_dir, @backingInt(e) }),
        }
        var dir_variable: [temp_dir.path_size + 32:0]u8 = undefined;
        const env = [_:null]?[*:0]const u8{
            runtimeDirVariable(&dir_variable, server.runtime_dir.slice()),
            "WAYLAND_DISPLAY=" ++ socket_name,
            null,
        };
        const number = claimDisplay();
        server.x11_lock = number;
        var display_arg: [16:0]u8 = undefined;
        var with_display: [16][*:0]const u8 = undefined;
        @memcpy(with_display[0..argv.len], argv);
        // the lock is the harness's: with -displayfd, the server takes none.
        // Any listener it can't make means another server has the display.
        with_display[argv.len] = "-nopn";
        with_display[argv.len + 1] = std.fmt.bufPrintSentinel(&display_arg, ":{d}", .{number}, 0) catch
            unreachable;
        const pipe = switch (linux.pipe2(.{})) {
            .fds => |fds| fds,
            .errno => |e| exit("pipe2 failed, errno {d}", .{@backingInt(e)}),
        };
        server.pids[index] = server.spawn(path, with_display[0 .. argv.len + 2], &env, pipe[1]);
        linux.close(.pipe, pipe[1]);
        defer linux.close(.pipe, pipe[0]);
        deadline.waitFor("the X server to start");
        server.x11_display[0] = ':';
        const size = readLine(pipe[0], server.x11_display[1..], "the X server's display") orelse
            server.lineMissing("the X server's display");
        server.x11_display_size = 1 + size;
    }

    /// The first display number with no socket whose lock file this process
    /// makes, as X servers and compositors do, before another can. Not
    /// -displayfd's own search, which takes a display whose X server has
    /// neither a lock file nor an abstract socket, such as WSLg's, and deletes
    /// its socket. Nor a check before the server starts, which two tests can
    /// pass at once.
    fn claimDisplay() u32 {
        var number: u32 = 0;
        while (true) : (number += 1) {
            var socket_path: [32:0]u8 = undefined;
            const socket = std.fmt.bufPrintSentinel(
                &socket_path,
                x11_socket_dir ++ "/X{d}",
                .{number},
                0,
            ) catch unreachable;
            var stat: std.os.linux.Statx = undefined;
            switch (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, socket, 0, .{}, &stat))) {
                .SUCCESS => continue,
                .NOENT => {},
                else => |e| exit("statx of {s} failed, errno {d}", .{ socket, @backingInt(e) }),
            }
            var lock_path: [lock_path_size:0]u8 = undefined;
            const lock = lockPath(&lock_path, number);
            const fd = switch (linux.open(.cwd, lock, .{
                .ACCMODE = .WRONLY,
                .CREAT = true,
                .EXCL = true,
                .CLOEXEC = true,
            }, 0o444)) {
                .fd => |fd| fd,
                .errno => |e| switch (e) {
                    .EXIST => continue,
                    else => exit("open of {s} failed, errno {d}", .{ lock, @backingInt(e) }),
                },
            };
            // the format X servers read: the pid in 10 characters
            var content: [11]u8 = undefined;
            const pid_line = std.fmt.bufPrint(&content, "{d:>10}\n", .{std.os.linux.getpid()}) catch
                unreachable;
            switch (linux.write(fd, pid_line)) {
                .size => |size| if (size != pid_line.len) exit("wrote {d} of {s}'s {d} bytes", .{
                    size,
                    lock,
                    pid_line.len,
                }),
                .errno => |e| exit("write of {s} failed, errno {d}", .{ lock, @backingInt(e) }),
            }
            linux.close(.flush_unreachable, fd);
            return number;
        }
    }

    const lock_path_size = 32;

    fn lockPath(buffer: *[lock_path_size:0]u8, number: u32) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, "/tmp/.X{d}-lock", .{number}, 0) catch unreachable;
    }

    /// Runs argv[0], found in path, with its stdout and stderr in the log and
    /// displayfd at fd 3.
    fn spawn(
        server: *const Server,
        path: []const u8,
        argv: []const [*:0]const u8,
        env: [*:null]const ?[*:0]const u8,
        displayfd: ?std.os.linux.fd_t,
    ) std.os.linux.pid_t {
        var argv_buffer: [16:null]?[*:0]const u8 = @splat(null);
        for (argv, 0..) |arg, index| argv_buffer[index] = arg;
        const name = std.mem.span(argv[0]);
        // the child writes why exec failed, and exec closes it
        const status_pipe = switch (linux.pipe2(.{})) {
            .fds => |fds| fds,
            .errno => |e| exit("pipe2 failed, errno {d}", .{@backingInt(e)}),
        };
        const pid = switch (linux.fork()) {
            .child => {
                const errno: u16 = @backingInt(
                    execChild(server.log, server.log, displayfd, argv[0], path, &argv_buffer, env),
                );
                // a status the parent can't read says the exec failed too
                switch (linux.write(status_pipe[1], std.mem.asBytes(&errno))) {
                    .size => |size| if (size != @sizeOf(u16)) std.os.linux.exit(126),
                    .errno => std.os.linux.exit(126),
                }
                std.os.linux.exit(127);
            },
            .parent => |pid| pid,
            .parent_errno => |e| exit("fork failed, errno {d}", .{@backingInt(e)}),
        };
        linux.close(.pipe, status_pipe[1]);
        defer linux.close(.pipe, status_pipe[0]);
        var errno: u16 = undefined;
        const read = switch (linux.read(status_pipe[0], std.mem.asBytes(&errno))) {
            .size => |read| read,
            .errno => |e| exit("read of {s}'s exec status failed, errno {d}", .{
                name,
                @backingInt(e),
            }),
        };
        switch (read) {
            0 => return pid,
            @sizeOf(u16) => {},
            else => exit("read {d} bytes of {s}'s exec status", .{ read, name }),
        }
        if (errno == @backingInt(std.os.linux.E.NOENT)) exit("{s} isn't installed", .{name});
        exit("{s} couldn't start: errno {d}", .{ name, errno });
    }

    /// Exits, printing the log, if one of the server's processes exited.
    pub fn checkRunning(server: *Server) void {
        for (server.pids, 0..) |maybe_pid, index| {
            const pid = maybe_pid orelse continue;
            var info: std.os.linux.siginfo_t = undefined;
            info.fields.common.first.piduid.pid = 0;
            const flags = std.os.linux.W.EXITED | std.os.linux.W.NOHANG | std.os.linux.W.NOWAIT;
            switch (std.os.linux.errno(std.os.linux.waitid(.PID, pid, &info, flags, null))) {
                .SUCCESS => {},
                else => |e| exit("waitid on the server failed, errno {d}", .{@backingInt(e)}),
            }
            if (info.fields.common.first.piduid.pid == 0) continue;
            server.reap(index);
            server.printLog();
            exit("process {d} of the {t} server exited", .{ index, server.kind });
        }
    }

    fn reap(server: *Server, index: usize) void {
        var status: i32 = undefined;
        switch (std.os.linux.errno(std.os.linux.waitpid(server.pids[index].?, &status, 0))) {
            .SUCCESS => {},
            else => |e| exit("waitpid on the server failed, errno {d}", .{@backingInt(e)}),
        }
        server.pids[index] = null;
    }
};

pub const socket_name = "wayland-test";
/// Set to the runtime directory in a desktop session's processes.
const session_variable = "VOW_TEST_SESSION";
/// libwayland picks it, the first free one, since sway takes no name.
const sway_socket_name = "wayland-1";
/// sway's IPC socket, in its runtime directory.
const sway_ipc_name = "sway-ipc.sock";

/// In the forked child: only syscalls. Returns why exec failed.
fn execChild(
    stdout: std.os.linux.fd_t,
    log: std.os.linux.fd_t,
    displayfd: ?std.os.linux.fd_t,
    file: [*:0]const u8,
    path_list: []const u8,
    argv: [*:null]const ?[*:0]const u8,
    env: [*:null]const ?[*:0]const u8,
) std.os.linux.E {
    const pr_set_pdeathsig = 1;
    switch (std.os.linux.errno(std.os.linux.prctl(
        pr_set_pdeathsig,
        @backingInt(std.os.linux.SIG.KILL),
        0,
        0,
        0,
    ))) {
        .SUCCESS => {},
        else => |e| return e,
    }
    for ([_][2]std.os.linux.fd_t{ .{ stdout, 1 }, .{ log, 2 } }) |pair| {
        const e = linux.dup2(pair[0], pair[1]);
        if (e != .SUCCESS) return e;
    }
    if (displayfd) |fd| {
        const e = linux.dup2(fd, 3);
        if (e != .SUCCESS) return e;
    }
    return linux.execve(.search, .{ .file = file, .path_list = path_list }, argv, env);
}

/// A child's environment, built in place.
const Env = struct {
    strings: [8192]u8 = undefined,
    size: usize = 0,
    vars: [24:null]?[*:0]const u8 = @splat(null),
    count: usize = 0,

    fn add(env: *Env, comptime format: []const u8, args: anytype) void {
        if (env.count == env.vars.len) exit("over {d} environment variables", .{env.vars.len});
        const string = std.fmt.bufPrintSentinel(env.strings[env.size..], format, args, 0) catch
            exit("the environment is over {d} bytes", .{env.strings.len});
        env.vars[env.count] = string.ptr;
        env.count += 1;
        env.size += string.len + 1;
    }
};

/// The pids in /proc.
const ProcIterator = struct {
    fd: std.os.linux.fd_t,
    buffer: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)),
    iterator: linux.DirIterator,

    fn init(procs: *ProcIterator) void {
        procs.fd = switch (linux.open(.cwd, "/proc", .{ .DIRECTORY = true }, 0)) {
            .fd => |fd| fd,
            .errno => |e| exit("open of /proc failed, errno {d}", .{@backingInt(e)}),
        };
        procs.iterator = .{ .fd = procs.fd, .buf = &procs.buffer };
    }

    fn deinit(procs: *ProcIterator) void {
        // a directory has nothing to flush
        linux.close(.flush_unreachable, procs.fd);
    }

    fn next(procs: *ProcIterator) ?std.os.linux.pid_t {
        while (true) {
            const entry = switch (procs.iterator.next()) {
                .entry => |entry| entry,
                .end => return null,
                .errno => |e| exit("getdents64 of /proc failed, errno {d}", .{@backingInt(e)}),
            };
            return std.fmt.parseInt(std.os.linux.pid_t, entry.name, 10) catch continue;
        }
    }
};

/// Signals pid and its descendants, children first, since a server can be a
/// wrapper, such as NixOS's sway in dbus-run-session.
fn signalTree(
    pid: std.os.linux.pid_t,
    signal: std.os.linux.SIG,
    options: struct { await_descendants: bool },
) void {
    var tasks_path: [32:0]u8 = undefined;
    _ = std.fmt.bufPrintSentinel(&tasks_path, "/proc/{d}/task", .{pid}, 0) catch unreachable;
    if (switch (linux.open(.cwd, &tasks_path, .{ .DIRECTORY = true }, 0)) {
        .fd => |fd| fd,
        .errno => |e| switch (e) {
            // a descendant that exited since its parent listed it
            .NOENT => null,
            else => exit("open of {s} failed, errno {d}", .{ &tasks_path, @backingInt(e) }),
        },
    }) |tasks| {
        // a directory has nothing to flush
        defer linux.close(.flush_unreachable, tasks);
        var buffer: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) =
            undefined;
        var entries: linux.DirIterator = .{ .fd = tasks, .buf = &buffer };
        while (true) {
            const entry = switch (entries.next()) {
                .entry => |entry| entry,
                .end => break,
                .errno => |e| exit("getdents64 of {s} failed, errno {d}", .{
                    &tasks_path,
                    @backingInt(e),
                }),
            };
            const tid = std.fmt.parseInt(std.os.linux.pid_t, entry.name, 10) catch continue;
            var children_path: [64:0]u8 = undefined;
            _ = std.fmt.bufPrintSentinel(
                &children_path,
                "/proc/{d}/task/{d}/children",
                .{ pid, tid },
                0,
            ) catch unreachable;
            const fd = switch (linux.open(.cwd, &children_path, .{}, 0)) {
                .fd => |fd| fd,
                .errno => |e| switch (e) {
                    .NOENT => continue,
                    else => exit("open of {s} failed, errno {d}", .{ &children_path, @backingInt(e) }),
                },
            };
            defer linux.close(.flush_unreachable, fd);
            var children: [4096]u8 = undefined;
            const size = switch (linux.preadAll(fd, &children, 0)) {
                .full => exit("{s} is over {d} bytes", .{ &children_path, children.len }),
                .eof => |size| size,
                .fail => |fail| exit("read of {s} failed, errno {d}", .{
                    &children_path,
                    @backingInt(fail.errno),
                }),
            };
            var child_pids = std.mem.tokenizeScalar(u8, children[0..size], ' ');
            while (child_pids.next()) |text| {
                const child = std.fmt.parseInt(std.os.linux.pid_t, text, 10) catch
                    exit("{s} has '{s}'", .{ &children_path, text });
                // opened before the signal, so the wait isn't for another
                // process with the pid of one already reaped
                const pidfd = if (!options.await_descendants) null else switch (linux.pidfdOpen(child)) {
                    .fd => |pidfd| pidfd,
                    .errno => |e| switch (e) {
                        .SRCH => null,
                        else => exit("pidfd_open of {d} failed, errno {d}", .{ child, @backingInt(e) }),
                    },
                };
                signalTree(child, signal, options);
                if (pidfd) |child_pidfd| {
                    defer linux.close(.pidfd, child_pidfd);
                    var fds = [_]std.os.linux.pollfd{.{
                        .fd = child_pidfd,
                        .events = std.os.linux.POLL.IN,
                        .revents = 0,
                    }};
                    switch (linux.poll(&fds, -1)) {
                        .ready => {},
                        .errno => |e| exit("poll of {d}'s pidfd failed, errno {d}", .{ child, @backingInt(e) }),
                    }
                }
            }
        }
    }
    switch (linux.kill(pid, signal)) {
        .SUCCESS, .SRCH => {},
        else => |e| exit("kill of {d} failed, errno {d}", .{ pid, @backingInt(e) }),
    }
}

/// The size of pid's environ, or null for a process that's gone or that
/// isn't this user's to read.
fn readEnviron(pid: std.os.linux.pid_t, buffer: []u8) ?usize {
    var path: [32:0]u8 = undefined;
    _ = std.fmt.bufPrintSentinel(&path, "/proc/{d}/environ", .{pid}, 0) catch unreachable;
    const fd = switch (linux.open(.cwd, &path, .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| switch (e) {
            .NOENT, .SRCH, .ACCES => return null,
            else => exit("open of {s} failed, errno {d}", .{ &path, @backingInt(e) }),
        },
    };
    defer linux.close(.flush_unreachable, fd);
    return switch (linux.readAll(fd, buffer)) {
        .full => exit("{s} is over {d} bytes", .{ &path, buffer.len }),
        .eof => |size| size,
        .fail => |fail| switch (fail.errno) {
            .SRCH, .ACCES => null,
            else => exit("read of {s} failed, errno {d}", .{ &path, @backingInt(fail.errno) }),
        },
    };
}

fn makePath(path: []const u8) void {
    switch (linux.makePath(.cwd, path)) {
        .SUCCESS => {},
        else => |e| exit("mkdir of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    }
}

/// The size of "@id.event(", or "#id.event(", at the start of rest.
fn eventSize(rest: []const u8, event: []const u8) ?usize {
    if (rest.len == 0 or (rest[0] != '@' and rest[0] != '#')) return null;
    var size: usize = 1;
    while (size < rest.len and std.ascii.isDigit(rest[size])) size += 1;
    if (size == 1) return null;
    const tail = rest[size..];
    if (tail.len < 1 + event.len + 1 or tail[0] != '.') return null;
    if (!std.mem.eql(u8, tail[1 .. 1 + event.len], event)) return null;
    if (tail[1 + event.len] != '(') return null;
    return size + 1 + event.len + 1;
}

/// Copies name, found in path, to copy, without its file capabilities.
fn onPath(path: []const u8, name: []const u8) bool {
    var candidate_buffer: [std.os.linux.PATH_MAX:0]u8 = undefined;
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const candidate = std.fmt.bufPrintSentinel(&candidate_buffer, "{s}/{s}", .{
            dir,
            name,
        }, 0) catch exit("PATH has a directory over {d} bytes", .{candidate_buffer.len});
        switch (linux.access(.cwd, candidate, .{ .execute = true })) {
            .SUCCESS => return true,
            .NOENT, .NOTDIR, .ACCES => {},
            else => |e| exit("access of {s} failed, errno {d}", .{ candidate, @backingInt(e) }),
        }
    }
    return false;
}

fn copyExecutable(path: []const u8, name: []const u8, copy: [*:0]const u8) void {
    var source_buffer: [std.os.linux.PATH_MAX:0]u8 = undefined;
    var unreadable_dir: ?[]const u8 = null;
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    const source = while (dirs.next()) |dir| {
        const candidate = std.fmt.bufPrintSentinel(&source_buffer, "{s}/{s}", .{
            dir,
            name,
        }, 0) catch exit("PATH has a directory over {d} bytes", .{source_buffer.len});
        // readable too, past a wrapper that only runs the program, such as
        // NixOS's in /run/wrappers/bin, which gives it a capability
        switch (linux.access(.cwd, candidate, .{ .read = true, .execute = true })) {
            .SUCCESS => break candidate,
            .ACCES => if (unreadable_dir == null) {
                unreadable_dir = dir;
            },
            .NOENT, .NOTDIR => {},
            else => |e| exit("access of {s} failed, errno {d}", .{ candidate, @backingInt(e) }),
        }
    } else if (unreadable_dir) |dir| exit(
        "PATH's only {s} is in {s}, which this user can't read to copy",
        .{ name, dir },
    ) else exit("{s} isn't installed", .{name});
    const in = switch (linux.open(.cwd, source, .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| exit("open of {s} failed, errno {d}", .{ source, @backingInt(e) }),
    };
    // only read
    defer linux.close(.ignore_flush_error, in);
    const out = switch (linux.open(.cwd, copy, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
    }, 0o700)) {
        .fd => |fd| fd,
        .errno => |e| exit("open of {s} failed, errno {d}", .{ copy, @backingInt(e) }),
    };
    // not copy_file_range, which fails with EXDEV across filesystems, such as
    // from /usr to a /tmp on tmpfs
    while (true) {
        const rc = std.os.linux.sendfile(out, in, null, 1 << 30);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => if (rc == 0) break,
            .INTR => {},
            else => |e| exit("copy of {s} to {s} failed, errno {d}", .{
                source,
                copy,
                @backingInt(e),
            }),
        }
    }
    switch (linux.close(.any, out)) {
        .SUCCESS => {},
        else => |e| exit("close of {s} failed, errno {d}", .{ copy, @backingInt(e) }),
    }
}

fn writeFile(path: [*:0]const u8, content: []const u8, mode: std.os.linux.mode_t) void {
    const fd = switch (linux.open(.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
    }, mode)) {
        .fd => |fd| fd,
        .errno => |e| exit("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
    if (linux.writeAll(fd, content)) |incomplete| {
        exit("write of {s} failed, errno {d}", .{ path, @backingInt(incomplete.errno) });
    }
    switch (linux.close(.any, fd)) {
        .SUCCESS => {},
        else => |e| exit("close of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    }
}

fn readExact(fd: std.os.linux.fd_t, buffer: []u8, what: []const u8) void {
    switch (linux.readAll(fd, buffer)) {
        .full => {},
        .eof => |size| exit("{s} ended after {d} of {d} bytes", .{ what, size, buffer.len }),
        .fail => |fail| exit("read of {s} failed, errno {d}", .{ what, @backingInt(fail.errno) }),
    }
}

fn runtimeDirVariable(buffer: []u8, dir: [:0]const u8) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(buffer, "XDG_RUNTIME_DIR={s}", .{dir}, 0) catch
        unreachable).ptr;
}

fn sleepMs(ms: u32) void {
    const time: std.os.linux.timespec = .{ .sec = 0, .nsec = @as(isize, ms) * 1_000_000 };
    switch (std.os.linux.errno(std.os.linux.nanosleep(&time, null))) {
        .SUCCESS, .INTR => {},
        else => |e| exit("nanosleep failed, errno {d}", .{@backingInt(e)}),
    }
}

/// A failing test's cleanup has to finish, and a desktop session's
/// processes, which leave the test's tree, outlive it otherwise.
fn stopSignal() std.os.linux.SIG {
    return if (deadline.isFailing()) .KILL else .TERM;
}

/// Those not stopped yet, which a failure in this module stops, as the test
/// may not know of one that failed to start.
var started: [8]?*Server = @splat(null);

fn stopStarted() void {
    for (started) |maybe_server| if (maybe_server) |server| server.stop();
}

/// Within a failing test's cleanup, without stopping the servers again.
fn exit(comptime format: []const u8, args: anytype) noreturn {
    if (deadline.isFailing()) {
        std.log.err(format, args);
        std.os.linux.exit_group(1);
    }
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &stopStarted);
}

const std = @import("std");
const deadline = @import("deadline");
const display = @import("display");
const linux = @import("linux");
const temp_dir = @import("temp_dir");
