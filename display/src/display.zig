const display = @This();

pub const Config = struct {
    WindowId: type = enum {},
};
pub fn configure(config: Config) type {
    return struct {
        pub const EnvironError = display.EnvironError;
        pub const initEnviron = display.initEnviron;
        pub const Environment = display.Environment;
        pub const errorDialog = display.errorDialog;

        pub const read_buffer_size = display.read_buffer_size;
        pub const write_buffer_size = display.write_buffer_size;

        pub const ConnectError = display.ConnectError;
        pub fn connect(
            err: *display.ConnectError,
            env: *const display.Environment,
            io: std.Io,
            stream_reader: *std.Io.net.Stream.Reader,
            read_buffer: []u8,
            stream_writer: *std.Io.net.Stream.Writer,
            write_buffer: []u8,
        ) error{Error}!Connection {
            return switch (env.*) {
                .wayland => |*e| .{
                    .wayland = try .connect(
                        err,
                        e,
                        io,
                        stream_reader,
                        read_buffer,
                        stream_writer,
                        write_buffer,
                    ),
                },
                .x11 => |*e| .{
                    .x11 = try .connect(
                        err,
                        e,
                        io,
                        stream_reader,
                        read_buffer,
                        stream_writer,
                        write_buffer,
                    ),
                },
            };
        }

        pub const Connection = union(X11OrWayland) {
            wayland: wayland.Connection(config),
            x11: x11.Connection(config),

            pub fn close(c: Connection) void {
                switch (c) {
                    inline else => |*b| b.close(),
                }
            }

            pub fn socket(c: Connection) std.Io.net.Socket {
                return switch (c) {
                    inline else => |*b| b.stream.socket,
                };
            }

            /// Why the last WriteFailed happened, only call if a write function returned WriteFailed.
            pub fn writeError(c: *const Connection) std.Io.net.Stream.Writer.Error {
                return switch (c.*) {
                    inline else => |*b| b.stream_writer.err.?,
                };
            }

            pub fn flush(c: *Connection) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.stream_writer.interface.flush(),
                };
            }

            pub fn writeCreateWindow(
                c: *Connection,
                id: config.WindowId,
                size: display.WindowSize,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.writeCreateWindow(id, size),
                };
            }

            pub fn writeShowWindow(
                c: *Connection,
                id: config.WindowId,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.writeShowWindow(id),
                };
            }

            /// Wayland: asks for the feedback that says the window's next
            /// frame was shown, or a frame callback from a compositor with no
            /// wp_presentation. It has to reach the compositor before that
            /// frame's commit. One still waiting, after sop exited with a
            /// frame in flight, is kept: the next commit answers it. X11
            /// needs nothing: CompleteNotify comes on its own.
            pub fn writePresentationFeedback(
                c: *Connection,
                id: config.WindowId,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    .wayland => |*b| b.writePresentationFeedback(id),
                    .x11 => {},
                };
            }

            /// Wayland: makes a wl_buffer from each of the images and destroys
            /// the window's old ones, and returns the new buffers' ids, in the
            /// images' order. If the ids of the window's last old buffers
            /// aren't deleted yet, it returns null and does that once they
            /// are, with the images from its last call, reported by a
            /// .window_buffers event. Call it only with no frame in flight.
            pub fn writeWindowBuffers(
                c: *Connection,
                id: config.WindowId,
                images: display.WindowImages,
            ) error{WriteFailed}!?[]const u32 {
                return switch (c.*) {
                    .wayland => |*b| b.writeWindowBuffers(id, images),
                    .x11 => std.debug.panic("X11 windows have no buffers to make", .{}),
                };
            }

            /// Wayland: drops the images writeWindowBuffers hasn't made buffers
            /// from yet, since detaching the window closes them.
            pub fn forgetWindowImages(c: *Connection, id: config.WindowId) void {
                switch (c.*) {
                    .wayland => |*b| b.forgetWindowImages(id),
                    .x11 => {},
                }
            }

            /// The reader the connection handles messages from. Its err says
            /// why a ReadFailed happened.
            pub fn streamReader(c: *Connection) *std.Io.net.Stream.Reader {
                return switch (c.*) {
                    inline else => |*b| b.stream_reader,
                };
            }

            /// Reads more of what the display server sent into streamReader.
            /// A reset is EndOfStream: it's how the server's end closing
            /// arrives when some of what was sent to it was still unread.
            pub fn fillMore(c: *Connection) error{ ReadFailed, EndOfStream }!void {
                const stream_reader = c.streamReader();
                stream_reader.interface.fillMore() catch |e| switch (e) {
                    error.ReadFailed => switch (stream_reader.err.?) {
                        error.ConnectionResetByPeer => return error.EndOfStream,
                        else => return error.ReadFailed,
                    },
                    error.EndOfStream => return error.EndOfStream,
                };
            }

            // !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
            // TODO: not sure about this function
            /// Handles the complete messages already read, until one is an
            /// event for the app. Null when it needs more to be read. It never
            /// reads. On error the connection can't be used anymore, and err
            /// says why.
            pub fn handleBufferedEvents(c: *Connection, err: *display.EventError) error{Error}!?Event {
                return switch (c.*) {
                    inline else => |*b| b.handleBufferedEvents(err),
                };
            }
        };

        pub const WindowSize = display.WindowSize;
        pub const WindowHandle = display.WindowHandle;
        pub const WindowImages = display.WindowImages;
        pub const Event = union(enum) {
            /// Wayland: one of the modifiers the compositor takes for XRGB8888
            /// dma-bufs, all before .ready. X11 has none: sop asks the X
            /// server itself.
            dmabuf_modifier: u64,
            /// The connection's setup is done, so windows can be created, and on
            /// X11 the extensions are known. It comes once, after only
            /// dmabuf_modifier events.
            ready,
            /// The display server has the window: on X11 the window's first
            /// property was set, on Wayland the first configure was acked.
            created: struct {
                window: config.WindowId,
                handle: display.WindowHandle,
                size: display.WindowSize,
            },
            resize: struct { window: config.WindowId, size: display.WindowSize },
            /// The window's last frame was shown.
            shown: config.WindowId,
            /// Wayland: the compositor is done reading one of the window's
            /// buffers.
            buffer_released: struct { window: config.WindowId, index: u32 },
            /// Wayland: the ids of the buffers writeWindowBuffers made later, in
            /// the images' order.
            window_buffers: struct { window: config.WindowId, buffers: []const u32 },
            /// The user asked to close the window.
            close: config.WindowId,
            /// X11: the server failed a request. The connection still works,
            /// so whether it's fatal is up to the app.
            x11_error: @import("x11").servermsg.Error,
        };
        pub const EventError = display.EventError;
    };
}

pub const EventError = union(enum) {
    write_failed: std.Io.net.Stream.Writer.Error,
    message_too_big: struct { size: usize, buffer_size: usize },
    malformed: struct { size: usize, reason: error{ EndOfStream, Protocol } },
    /// An error in place of the reply to a request setup needs.
    x11_setup_error: @import("x11").servermsg.Error,
    x11_unexpected: Text,
    x11_foreign_window: @import("x11").Window,
    x11_reply_after_setup: u16,
    x11_reply_out_of_order: struct { sequence: u16, expected: u16 },
    /// The compositor closes the connection after it.
    wayland_error: struct { object: u32, code: u32, message: Text },
    wayland_unexpected: struct { object: u32, opcode: u16 },
    wayland_configure_size: struct { width: i32, height: i32 },
    wayland_missing_global: []const u8,

    /// Text that came with the error, cut to 255 bytes.
    pub const Text = struct {
        buf: [255]u8,
        len: u8,

        pub fn print(comptime format_string: []const u8, args: anytype) Text {
            var text: Text = undefined;
            var writer: std.Io.Writer = .fixed(&text.buf);
            writer.print(format_string, args) catch |e| switch (e) {
                // full, which format shows with "..."
                error.WriteFailed => {},
            };
            text.len = @intCast(writer.end);
            return text;
        }

        pub fn format(text: *const Text, writer: *std.Io.Writer) error{WriteFailed}!void {
            try writer.writeAll(text.buf[0..text.len]);
            if (text.len == text.buf.len) try writer.writeAll("...");
        }
    };

    pub fn format(err: *const EventError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err.*) {
            .write_failed => |e| try writer.print("writing to the display server failed with {t}", .{e}),
            .message_too_big => |m| try writer.print(
                "a display server message of {d} bytes, the read buffer is {d}",
                .{ m.size, m.buffer_size },
            ),
            .malformed => |m| switch (m.reason) {
                error.EndOfStream => try writer.print(
                    "a display server message of {d} bytes ended before its contents",
                    .{m.size},
                ),
                error.Protocol => try writer.print(
                    "a display server message of {d} bytes broke the protocol",
                    .{m.size},
                ),
            },
            .x11_setup_error => |e| try writer.print("X11 error during setup: {f}", .{e}),
            .x11_unexpected => |*t| try writer.print("unexpected X11 {f}", .{t}),
            .x11_foreign_window => |w| try writer.print(
                "an X11 event for window {f}, which isn't this app's",
                .{w},
            ),
            .x11_reply_after_setup => |sequence| try writer.print(
                "X11 sent a reply to request {d} after setup",
                .{sequence},
            ),
            .x11_reply_out_of_order => |r| try writer.print(
                "X11 sent a reply to request {d}, but setup request {d} is next",
                .{ r.sequence, r.expected },
            ),
            .wayland_error => |*e| try writer.print(
                "Wayland error on object {d} code {d}: {f}",
                .{ e.object, e.code, &e.message },
            ),
            .wayland_unexpected => |u| try writer.print(
                "unexpected Wayland event {d} on object {d}",
                .{ u.opcode, u.object },
            ),
            .wayland_configure_size => |s| try writer.print(
                "Wayland configure of size {d}x{d}",
                .{ s.width, s.height },
            ),
            .wayland_missing_global => |name| try writer.print("the compositor has no {s}", .{name}),
        }
    }
};

pub const WindowSize = struct { width: u16, height: u16 };

/// A window's id on the display server.
pub const WindowHandle = union(X11OrWayland) {
    /// The wl_surface.
    wayland: u32,
    x11: u32,
};

/// XRGB8888 images of one size, at most max_window_images.
pub const WindowImages = struct {
    width: u16,
    height: u16,
    memory: union(enum) {
        /// One memfd, which a wl_shm pool maps.
        shm: struct {
            memfd: std.os.linux.fd_t,
            /// The memfd's size, which the pool maps.
            size: u32,
            /// The bytes from one row to the next.
            stride: u32,
            /// Where each image starts in the memfd.
            offsets: []const u32,
        },
        /// A dma-buf of one plane per image.
        dmabuf: struct {
            fds: []const std.os.linux.fd_t,
            modifiers: []const u64,
            offsets: []const u32,
            strides: []const u32,
        },
    },
};

pub const max_window_images = 2;

/// Standard sizes for the buffers a connection reads and writes through:
/// 4096 is the largest message libwayland sends or accepts.
pub const read_buffer_size = 4096;
pub const write_buffer_size = 4096;

pub const X11OrWayland = enum { wayland, x11 };
pub const x11_or_wayland_error = "WAYLAND_DISPLAY and DISPLAY aren't set and XDG_SESSION_TYPE isn't wayland or x11";

pub fn x11OrWayland(input: X11OrWaylandInput) ?X11OrWayland {
    if (input.have_wayland_display or input.xdg_session_type == .wayland) return .wayland;
    if (input.have_display or input.xdg_session_type == .x11) return .x11;
    return null;
}

test x11OrWayland {
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = true, .xdg_session_type = .wayland, .have_display = true }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .wayland, .have_display = true }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .wayland, .have_display = false }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = true, .xdg_session_type = .x11, .have_display = true }));
    try std.testing.expectEqual(.x11, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .x11, .have_display = true }));
    try std.testing.expectEqual(.x11, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .x11, .have_display = false }));
    try std.testing.expectEqual(.x11, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .other, .have_display = true }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = true, .xdg_session_type = .other, .have_display = false }));
    try std.testing.expectEqual(null, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .other, .have_display = false }));
}

pub const X11OrWaylandInput = struct {
    have_wayland_display: bool,
    xdg_session_type: enum { wayland, x11, other },
    have_display: bool,

    pub const Env = struct {
        WAYLAND_DISPLAY: ?[]const u8,
        XDG_SESSION_TYPE: ?[]const u8,
        DISPLAY: ?[]const u8,
    };

    pub fn init(env: Env) X11OrWaylandInput {
        const session = env.XDG_SESSION_TYPE orelse "";
        return .{
            .have_wayland_display = env.WAYLAND_DISPLAY != null,
            .xdg_session_type = if (std.mem.eql(u8, session, "wayland"))
                .wayland
            else if (std.mem.eql(u8, session, "x11"))
                .x11
            else
                .other,
            .have_display = env.DISPLAY != null,
        };
    }
};

/// Shows message in a window, on a connection of its own, and returns once
/// the user closes it. It works whatever state the app's connection is in.
pub fn errorDialog(env: *const Environment, io: std.Io, message: []const u8) error{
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
    switch (env.*) {
        .x11 => |*e| try x11.errorDialog(e, io, message),
        .wayland => |*e| try wayland.errorDialog(e, io, message),
    }
}

pub const EnvironError = union(enum) {
    no_x11_or_wayland,

    pub fn format(err: EnvironError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .no_x11_or_wayland => try writer.writeAll(x11_or_wayland_error),
        }
    }
};

/// The environment variables the connection needs, for the display server
/// they pick.
pub const Environment = union(X11OrWayland) {
    wayland: wl.SockaddrEnv,
    x11: x11.Environment,
};

pub fn initEnviron(err: *EnvironError, environ: std.process.Environ) error{Error}!Environment {
    const wayland_display = environ.getPosix("WAYLAND_DISPLAY");
    const x11_display = environ.getPosix("DISPLAY");
    const which = x11OrWayland(.init(.{
        .WAYLAND_DISPLAY = wayland_display,
        .XDG_SESSION_TYPE = environ.getPosix("XDG_SESSION_TYPE"),
        .DISPLAY = x11_display,
    })) orelse {
        err.* = .no_x11_or_wayland;
        return error.Error;
    };
    return switch (which) {
        .wayland => .{ .wayland = .{
            .WAYLAND_DISPLAY = wayland_display,
            .XDG_RUNTIME_DIR = environ.getPosix("XDG_RUNTIME_DIR"),
        } },
        .x11 => .{ .x11 = .{
            .display = .{ .DISPLAY = x11_display },
            .auth = .init(environ),
        } },
    };
}

pub const ConnectError = union(enum) {
    wayland_address: wl.SockaddrError,
    wayland_connect: wl.ConnectError,
    wayland_setup: SetupError,
    x11_connect: @import("x11").draft.ConnectError,
    x11_setup: SetupError,

    pub const SetupError = error{
        ReadFailed,
        WriteFailed,
        EndOfStream,
        /// The display server broke the protocol during setup; it's logged.
        Protocol,
        /// The display server lacks something this library needs; it's
        /// logged.
        Unsupported,
    };

    pub fn format(err: ConnectError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .wayland_address => |*a| try writer.print("{f}", .{a}),
            .wayland_connect => |e| try writer.print("Wayland connect failed with {t}", .{e}),
            .wayland_setup => |e| try writer.print("Wayland setup failed with {t}", .{e}),
            .x11_connect => |e| try writer.print("X11 connect failed with {t}", .{e}),
            .x11_setup => |e| try writer.print("X11 setup failed with {t}", .{e}),
        }
    }
};

const std = @import("std");
const wl = @import("wl");
const wayland = @import("wayland.zig");
const x11 = @import("x11.zig");
