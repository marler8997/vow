//! The connection to an X server, through zigx.

pub const Environment = struct {
    display: x11.DisplayEnv,
    auth: x11.AuthEnv,
};

const Errors = error{ WriteFailed, ReadFailed, EndOfStream, Protocol };
/// Error: the EventError says why.
const HandleErrors = error{ Error, WriteFailed, ReadFailed, EndOfStream, Protocol };

/// The requests connect writes, whose replies handleBufferedEvents reads in this order.
const Setup = struct {
    next: Request,
    sequences: std.EnumArray(Request, u16),

    const Request = enum {
        shm_extension,
        present_extension,
        dri3_extension,
        wm_protocols,
        wm_delete_window,
        /// Written once the shm_extension reply gives the opcode.
        shm_version,
        /// Written once the dri3_extension reply gives the opcode.
        dri3_version,
    };
};

pub const RendererConnection = struct {
    socket: std.os.linux.fd_t,
    resource_id_base: u32,
    resource_id_mask: u32,
};

/// Reads the whole setup reply, so the renderer's next read is a reply to
/// its own requests.
fn readRendererSetup(reader: *std.Io.Reader) Errors!x11.Setup {
    const setup = try x11.readSetupSuccess(reader);
    var source: x11.Source = .initFinishSetup(reader, &setup);
    try source.discardRemaining();
    // the renderer makes its ids from these, so they're checked here, where
    // a bad one is the app's error
    _ = try x11.IdRange.init(setup.resource_id_base, setup.resource_id_mask);
    return setup;
}

pub fn Connection(comptime config: display.Config) type {
    const window_count = @typeInfo(config.WindowId).@"enum".field_names.len;
    return struct {
        io: std.Io,
        stream: std.Io.net.Stream,
        /// The app's, so they stay put when the connection moves.
        stream_reader: *std.Io.net.Stream.Reader,
        stream_writer: *std.Io.net.Stream.Writer,
        sink: x11.RequestSink,
        /// Window i is id i.
        ids: x11.IdRange,
        root: x11.Window,
        visual: x11.Visual,
        white_pixel: u32,
        black_pixel: u32,
        /// The root window's, which the app's windows have.
        depth: u8,
        /// Null once the setup requests' replies are read, before .ready.
        setup: ?Setup,
        // set by the time of .ready
        wm_protocols: x11.Atom,
        wm_delete_window: x11.Atom,
        /// Null without MIT-SHM 1.2, the version with AttachFd.
        shm: ?x11.Extension,
        present: ?x11.Extension,
        /// Null without DRI3 1.2, the version with modifiers.
        dri3: ?x11.Extension,
        /// Each window's size, as last reported to the app.
        sizes: [window_count]display.WindowSize,

        const Self = @This();

        /// Does the setup handshake with blocking IO through io.
        pub fn connect(
            err: *display.ConnectError,
            env: *const Environment,
            io: std.Io,
            stream_reader: *std.Io.net.Stream.Reader,
            read_buffer: []u8,
            stream_writer: *std.Io.net.Stream.Writer,
            write_buffer: []u8,
        ) error{Error}!Self {
            stream_reader.*, _ = x11.draft.connect(
                io,
                env.display,
                env.auth,
                read_buffer,
            ) catch |e| {
                err.* = .{ .x11_connect = e };
                return error.Error;
            };
            const stream = stream_reader.stream;
            errdefer x11.disconnect(io, stream);
            stream_writer.* = stream.writer(io, write_buffer);
            var c: Self = .{
                .io = io,
                .stream = stream,
                .stream_reader = stream_reader,
                .stream_writer = stream_writer,
                .sink = .{ .writer = &stream_writer.interface },
                .ids = undefined,
                .root = undefined,
                .visual = undefined,
                .white_pixel = undefined,
                .black_pixel = undefined,
                .depth = undefined,
                .setup = undefined,
                .wm_protocols = undefined,
                .wm_delete_window = undefined,
                .shm = undefined,
                .present = undefined,
                .dri3 = undefined,
                .sizes = undefined,
            };
            c.readSetup(&c.stream_reader.interface) catch |e| {
                err.* = .{ .x11_setup = e };
                return error.Error;
            };
            return c;
        }

        /// Reads the setup reply and writes the setup requests, whose replies
        /// handleBufferedEvents reads.
        fn readSetup(c: *Self, reader: *std.Io.Reader) (Errors || error{Unsupported})!void {
            const setup_header = try x11.readSetupSuccess(reader);
            var setup_source: x11.Source = .initFinishSetup(reader, &setup_header);
            var setup_reader: x11.SetupReader = .init(&setup_header);
            // indexed by depth, a CARD8; the formats come before the screens
            var bits_per_pixel: [256]?u8 = @splat(null);
            const screen = while (try setup_reader.next(&setup_source)) |item| switch (item) {
                .format => |f| {
                    if (bits_per_pixel[f.format.depth] != null) {
                        std.log.err(
                            "the X server has two pixmap formats of depth {d}",
                            .{f.format.depth},
                        );
                        return error.Protocol;
                    }
                    bits_per_pixel[f.format.depth] = f.format.bits_per_pixel;
                },
                .screen => |s| break s.header,
                .vendor, .depth, .visual => {},
            } else {
                std.log.err("the X server has no screen", .{});
                return error.Unsupported;
            };
            try setup_reader.discardRemaining(&setup_source);
            const root_bits_per_pixel = bits_per_pixel[screen.root_depth] orelse {
                std.log.err(
                    "the X server has no pixmap format of depth {d}",
                    .{screen.root_depth},
                );
                return error.Protocol;
            };
            // sop draws blue, green, red and an unused byte
            if (root_bits_per_pixel != 32) {
                std.log.err(
                    "the X server's pixmaps of depth {d} have {d} bits per pixel, not 32",
                    .{ screen.root_depth, root_bits_per_pixel },
                );
                return error.Unsupported;
            }
            c.root = screen.root;
            c.depth = screen.root_depth;
            c.visual = screen.root_visual;
            c.white_pixel = screen.white_pixel;
            c.black_pixel = screen.black_pixel;
            c.ids = try x11.IdRange.init(
                setup_header.resource_id_base,
                setup_header.resource_id_mask,
            );
            // a window's and its Present events'
            if (c.ids.capacity() < 2 * window_count) {
                std.log.err("the X server gave {} ids, the app's {} windows need {}", .{
                    c.ids.capacity(),
                    window_count,
                    2 * window_count,
                });
                return error.Unsupported;
            }
            var sequences: std.EnumArray(Setup.Request, u16) = .initUndefined();
            try c.sink.QueryExtension(x11.shm.name);
            sequences.set(.shm_extension, c.sink.sequence);
            try c.sink.QueryExtension(x11.present.name);
            sequences.set(.present_extension, c.sink.sequence);
            try c.sink.QueryExtension(x11.dri3.name);
            sequences.set(.dri3_extension, c.sink.sequence);
            try c.sink.InternAtom(.{
                .only_if_exists = false,
                .name = .initComptime("WM_PROTOCOLS"),
            });
            sequences.set(.wm_protocols, c.sink.sequence);
            try c.sink.InternAtom(.{
                .only_if_exists = false,
                .name = .initComptime("WM_DELETE_WINDOW"),
            });
            sequences.set(.wm_delete_window, c.sink.sequence);
            try c.sink.writer.flush();
            c.setup = .{ .next = .shm_extension, .sequences = sequences };
        }

        /// Reads the reply to the setup request next, returning .ready after
        /// the last.
        fn readSetupReply(
            c: *Self,
            err: *display.EventError,
            source: *x11.Source,
            reply: x11.servermsg.Reply,
        ) HandleErrors!?display.configure(config).Event {
            const setup = if (c.setup) |*setup| setup else {
                err.* = .{ .x11_reply_after_setup = reply.sequence };
                return error.Error;
            };
            if (reply.sequence != setup.sequences.get(setup.next)) {
                err.* = .{ .x11_reply_out_of_order = .{
                    .sequence = reply.sequence,
                    .expected = setup.sequences.get(setup.next),
                } };
                return error.Error;
            }
            switch (setup.next) {
                .shm_extension => {
                    const ext, _ = try source.readReplyFull(reply, .QueryExtension);
                    c.shm = try x11.Extension.init(ext);
                    if (c.shm) |shm| {
                        // the app flushes it
                        try x11.shm.request.QueryVersion(&c.sink, shm.opcode_base);
                        setup.sequences.set(.shm_version, c.sink.sequence);
                    }
                    setup.next = .present_extension;
                },
                .present_extension => {
                    const ext, _ = try source.readReplyFull(reply, .QueryExtension);
                    c.present = try x11.Extension.init(ext);
                    setup.next = .dri3_extension;
                },
                .dri3_extension => {
                    const ext, _ = try source.readReplyFull(reply, .QueryExtension);
                    c.dri3 = try x11.Extension.init(ext);
                    if (c.dri3) |dri3| {
                        // the app flushes it
                        try x11.dri3.queryVersion(
                            &c.sink,
                            dri3.opcode_base,
                            x11.dri3.modifiers_version.major,
                            x11.dri3.modifiers_version.minor,
                        );
                        setup.sequences.set(.dri3_version, c.sink.sequence);
                    }
                    setup.next = .wm_protocols;
                },
                .wm_protocols => {
                    const atom, _ = try source.readReplyFull(reply, .InternAtom);
                    c.wm_protocols = atom.atom;
                    setup.next = .wm_delete_window;
                },
                .wm_delete_window => {
                    const atom, _ = try source.readReplyFull(reply, .InternAtom);
                    c.wm_delete_window = atom.atom;
                    if (c.shm != null) {
                        setup.next = .shm_version;
                    } else if (c.dri3 != null) {
                        setup.next = .dri3_version;
                    } else {
                        c.setup = null;
                        return .ready;
                    }
                },
                .shm_version => {
                    const version, _ = try source.readReplyFull(reply, .shm_QueryVersion);
                    const have: x11.shm.Version = .{
                        .major = version.major,
                        .minor = version.minor,
                    };
                    if (!have.atLeast(x11.shm.attach_fd_version)) c.shm = null;
                    if (c.dri3 != null) {
                        setup.next = .dri3_version;
                    } else {
                        c.setup = null;
                        return .ready;
                    }
                },
                .dri3_version => {
                    const version, _ = try source.readReplyFull(reply, .dri3_QueryVersion);
                    const have: x11.dri3.Version = .{
                        .major = version.major,
                        .minor = version.minor,
                    };
                    if (!have.atLeast(x11.dri3.modifiers_version)) c.dri3 = null;
                    c.setup = null;
                    return .ready;
                },
            }
            return null;
        }

        /// Opens a second connection to the X server, for a renderer that
        /// presents into the app's windows from it. The caller owns its fd.
        pub fn connectRenderer(
            c: *const Self,
            err: *display.ConnectError,
            env: *const Environment,
        ) error{Error}!RendererConnection {
            var read_buffer: [display.read_buffer_size]u8 = undefined;
            var stream_reader: std.Io.net.Stream.Reader = undefined;
            stream_reader, _ = x11.draft.connect(
                c.io,
                env.display,
                env.auth,
                &read_buffer,
            ) catch |e| {
                err.* = .{ .x11_connect = e };
                return error.Error;
            };
            errdefer x11.disconnect(c.io, stream_reader.stream);
            const renderer_setup = readRendererSetup(&stream_reader.interface) catch |e| {
                err.* = .{ .x11_setup = e };
                return error.Error;
            };
            return .{
                .socket = stream_reader.stream.socket.handle,
                .resource_id_base = @backingInt(renderer_setup.resource_id_base),
                .resource_id_mask = @backingInt(renderer_setup.resource_id_mask),
            };
        }

        pub fn close(c: *const Self) void {
            x11.disconnect(c.io, c.stream);
        }

        pub fn writeCreateWindow(
            c: *Self,
            id: config.WindowId,
            size: display.WindowSize,
        ) error{WriteFailed}!void {
            if (c.setup != null) std.debug.panic("writeCreateWindow before .ready", .{});
            const window = c.windowId(id);
            try c.sink.CreateWindow(.{
                .window_id = window,
                .parent_window_id = c.root,
                .depth = 0,
                .x = 0,
                .y = 0,
                .width = size.width,
                .height = size.height,
                .border_width = 0,
                .class = .input_output,
                .visual_id = c.visual,
            }, .{ .event_mask = .{ .StructureNotify = 1, .PropertyChange = 1 } });
            // the server sends it for every present into the window, so
            // sop's presents come back as .shown
            if (c.present) |present| try x11.present.selectInput(
                &c.sink,
                present.opcode_base,
                // init checks there are 2 * window_count ids
                @backingInt(c.ids.addAssumeCapacity(@intCast(window_count + @backingInt(id)))),
                window,
                .{ .complete_notify = true },
            );
            try c.sink.ChangeProperty(
                .replace,
                window,
                c.wm_protocols,
                .ATOM,
                u32,
                .init(&[_]u32{@backingInt(c.wm_delete_window)}, 1),
            );
            c.sizes[@backingInt(id)] = size;
        }

        pub fn writeShowWindow(c: *Self, id: config.WindowId) error{WriteFailed}!void {
            try c.sink.MapWindow(c.windowId(id));
        }

        pub fn handleBufferedEvents(
            c: *Self,
            err: *display.EventError,
        ) error{Error}!?display.configure(config).Event {
            const buffered_reader = &c.stream_reader.interface;
            while (true) {
                const buffered = buffered_reader.buffered();
                const size = x11.serverMsgSize(buffered) orelse return null;
                if (size > buffered_reader.buffer.len) {
                    err.* = .{ .message_too_big = .{
                        .size = size,
                        .buffer_size = buffered_reader.buffer.len,
                    } };
                    return error.Error;
                }
                if (buffered.len < size) return null;
                var reader: std.Io.Reader = .fixed(buffered[0..size]);
                buffered_reader.toss(size);
                var source: x11.Source = .initAfterSetup(&reader);
                if (c.handleMessage(err, &source) catch |e| switch (e) {
                    // a fixed reader can't fail to read
                    error.ReadFailed => unreachable,
                    error.Error => return error.Error,
                    error.WriteFailed => {
                        err.* = .{ .write_failed = c.stream_writer.err.? };
                        return error.Error;
                    },
                    error.EndOfStream, error.Protocol => |reason| {
                        err.* = .{ .malformed = .{ .size = size, .reason = reason } };
                        return error.Error;
                    },
                }) |event| return event;
            }
        }

        fn handleMessage(
            c: *Self,
            err: *display.EventError,
            source: *x11.Source,
        ) HandleErrors!?display.configure(config).Event {
            switch (try source.readKind()) {
                .ClientMessage => {
                    const event = try source.read2(.ClientMessage);
                    const protocol = std.mem.readInt(
                        u32,
                        event.data[0..4],
                        builtin.cpu.arch.endian(),
                    );
                    if (event.type == c.wm_protocols and
                        event.format == 32 and
                        protocol == @backingInt(c.wm_delete_window))
                    {
                        return .{ .close = try c.windowFromX11(err, event.window) };
                    }
                },
                // a request this library sent was wrong, or raced another
                // client destroying the window it named
                .Error => {
                    const x11_error = try source.read2(.Error);
                    if (c.setup != null) {
                        err.* = .{ .x11_setup_error = x11_error };
                        return error.Error;
                    }
                    return .{ .x11_error = x11_error };
                },
                // The WM_PROTOCOLS property writeCreateWindow sets: the
                // server has made the window, so other connections can use
                // it. Other properties change as the window manager manages
                // the window.
                .PropertyNotify => {
                    const event = try source.read2(.PropertyNotify);
                    if (event.atom != c.wm_protocols or event.state != .new_value) return null;
                    const id = try c.windowFromX11(err, event.window);
                    return .{ .created = .{
                        .window = id,
                        .handle = .{ .x11 = @backingInt(event.window) },
                        .size = c.sizes[@backingInt(id)],
                    } };
                },
                .ConfigureNotify => {
                    const event = try source.read2(.ConfigureNotify);
                    const id = try c.windowFromX11(err, event.window);
                    const size: display.WindowSize = .{
                        .width = event.width,
                        .height = event.height,
                    };
                    // it's also sent for moves and restacks
                    if (std.meta.eql(size, c.sizes[@backingInt(id)])) return null;
                    c.sizes[@backingInt(id)] = size;
                    return .{ .resize = .{ .window = id, .size = size } };
                },
                .Reply => return c.readSetupReply(err, source, try source.read2(.Reply)),
                .GenericEvent => {
                    const event = try source.read2(.GenericEvent);
                    if (c.present) |present| if (event.isPresentCompleteNotify(present.opcode_base)) {
                        const complete = try source.read3Full(.present_CompleteNotify);
                        return .{ .shown = try c.windowFromX11(err, complete.window) };
                    };
                    err.* = .{ .x11_unexpected = .print("generic event {}", .{event}) };
                    return error.Error;
                },
                // the core protocol doesn't define them and SendEvent can't
                // send them
                .UnknownCoreEvent => {
                    err.* = .{ .x11_unexpected = .print("{f}", .{source.readFmtDropError()}) };
                    return error.Error;
                },
                // sent to every client
                .MappingNotify,
                // StructureNotify is selected for ConfigureNotify
                .DestroyNotify,
                .UnmapNotify,
                .MapNotify,
                .ReparentNotify,
                .GravityNotify,
                .CirculateNotify,
                // this library doesn't select these, they come from another
                // client's SendEvent or from requests the app made itself
                .KeyPress,
                .KeyRelease,
                .ButtonPress,
                .ButtonRelease,
                .MotionNotify,
                .EnterNotify,
                .LeaveNotify,
                .FocusIn,
                .FocusOut,
                .KeymapNotify,
                .Expose,
                .GraphicsExposure,
                .NoExposure,
                .VisibilityNotify,
                .CreateNotify,
                .MapRequest,
                .ConfigureRequest,
                .ResizeRequest,
                .CirculateRequest,
                .SelectionClear,
                .SelectionRequest,
                .SelectionNotify,
                .ColormapNotify,
                .ExtensionEvent,
                => {
                    std.log.debug("ignoring X11 {f}", .{source.readFmtDropError()});
                    // discards the rest of the message if logging is disabled
                    try source.discardRemaining();
                },
            }
            return null;
        }

        fn windowId(c: *const Self, id: config.WindowId) x11.Window {
            return c.ids.addAssumeCapacity(@backingInt(id)).window();
        }

        fn windowFromX11(
            c: *const Self,
            err: *display.EventError,
            window: x11.Window,
        ) error{Error}!config.WindowId {
            if (c.ids.offset(@fromBackingInt(@backingInt(window)))) |offset| {
                if (offset < window_count) return @fromBackingInt(@intCast(offset));
            }
            err.* = .{ .x11_foreign_window = window };
            return error.Error;
        }
    };
}

/// Shows message in a window, in the server's default font, on a connection
/// of its own, and returns once the user closes it.
pub fn errorDialog(
    env: *const Environment,
    io: std.Io,
    message: []const u8,
) error{
    ConnectFailed,
    WriteFailed,
    ReadFailed,
    EndOfStream,
    Protocol,
    UnexpectedMessage,
    ServerError,
    Unsupported,
    EventError,
}!void {
    var read_buffer: [display.read_buffer_size]u8 = undefined;
    var write_buffer: [display.write_buffer_size]u8 = undefined;
    var stream_reader: std.Io.net.Stream.Reader = undefined;
    var stream_writer: std.Io.net.Stream.Writer = undefined;
    var c = blk: {
        var err: display.ConnectError = undefined;
        break :blk Connection(.{ .WindowId = enum { error_dialog } }).connect(
            &err,
            env,
            io,
            &stream_reader,
            &read_buffer,
            &stream_writer,
            &write_buffer,
        ) catch {
            dialog_log.err("{f}", .{err});
            return error.ConnectFailed;
        };
    };
    // closing the connection frees everything the dialog made
    defer c.close();

    // connect leaves the setup replies for handleBufferedEvents
    setup: while (true) {
        try c.stream_reader.interface.fillMore();
        while (true) {
            var err: display.EventError = undefined;
            const event = c.handleBufferedEvents(&err) catch {
                dialog_log.err("{f}", .{err});
                return error.EventError;
            } orelse break;
            switch (event) {
                .ready => break :setup,
                else => dialog_log.debug("discarding the {t} event", .{event}),
            }
        }
        try c.sink.writer.flush();
    }

    // the id after the window's and its Present events'
    if (c.ids.capacity() < 3) {
        dialog_log.err("the X server gave {} ids, the error dialog needs 3", .{c.ids.capacity()});
        return error.Unsupported;
    }
    const gc = c.ids.addAssumeCapacity(2).graphicsContext();
    // on the root window, which has the dialog's depth, since the dialog is
    // sized from the font first
    try c.sink.CreateGc(gc, c.root.drawable(), .{
        .foreground = c.black_pixel,
        .background = c.white_pixel,
    });
    try c.sink.QueryTextExtents(gc.fontable(), .initComptime(&[_]u16{'m'}));
    try c.sink.writer.flush();
    var source: x11.Source = .initAfterSetup(&c.stream_reader.interface);
    const metrics = while (true) switch (try source.readSynchronousReplyOrEvent(c.sink.sequence)) {
        .reply => |reply| {
            const extents, _ = try source.readReplyFull(reply, .QueryTextExtents);
            break extents;
        },
        .event => {
            dialog_log.debug("discarding X11 {f}", .{source.readFmtDropError()});
            try source.discardRemaining();
        },
    };

    const char_width: usize = @intCast(metrics.overall_width);
    const ascent: usize = @intCast(metrics.font_ascent);
    const line_height = ascent + @as(usize, @intCast(metrics.font_descent));
    const margin = line_height;
    var line_count: usize = 0;
    var max_line_len: usize = 0;
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| {
        line_count += 1;
        max_line_len = @max(max_line_len, line.len);
    }
    try c.writeCreateWindow(.error_dialog, .{
        .width = @intCast(@min(max_line_len * char_width + 2 * margin, std.math.maxInt(u16))),
        .height = @intCast(@min(line_count * line_height + 2 * margin, std.math.maxInt(u16))),
    });
    const window = c.windowId(.error_dialog);
    try c.sink.ChangeWindowAttributes(window, .{
        .bg_pixel = c.white_pixel,
        .event_mask = .{ .Exposure = 1 },
    });
    const title = "Error";
    try c.sink.ChangeProperty(.replace, window, .WM_NAME, .STRING, u8, .init(title, title.len));
    try c.writeShowWindow(.error_dialog);
    try c.sink.writer.flush();

    while (true) switch (try source.readKind()) {
        .Expose => {
            const event = try source.read2(.Expose);
            if (event.count != 0) continue;
            var y = margin + ascent;
            lines = std.mem.splitScalar(u8, message, '\n');
            while (lines.next()) |line| : (y += line_height) {
                // ImageText8 takes at most 255 bytes
                var rest = line;
                var x = margin;
                while (rest.len > 0) {
                    const chunk = rest[0..@min(rest.len, 255)];
                    try c.sink.ImageText8(
                        window.drawable(),
                        gc,
                        .{ .x = @intCast(x), .y = @intCast(y) },
                        .init(chunk.ptr, @intCast(chunk.len)),
                    );
                    rest = rest[chunk.len..];
                    x += chunk.len * char_width;
                }
            }
            try c.sink.writer.flush();
        },
        .ClientMessage => {
            const event = try source.read2(.ClientMessage);
            const protocol = std.mem.readInt(u32, event.data[0..4], builtin.cpu.arch.endian());
            if (event.type == c.wm_protocols and
                event.format == 32 and
                protocol == @backingInt(c.wm_delete_window)) return;
        },
        .Error => {
            dialog_log.err("X11 error: {f}", .{try source.read2(.Error)});
            return error.ServerError;
        },
        else => {
            dialog_log.debug("discarding X11 {f}", .{source.readFmtDropError()});
            try source.discardRemaining();
        },
    };
}

/// Keeps the error dialog's own problems apart from the error it reports.
const dialog_log = std.log.scoped(.error_dialog);

const builtin = @import("builtin");
const std = @import("std");
const x11 = @import("x11");
const display = @import("display.zig");
