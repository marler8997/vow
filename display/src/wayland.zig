//! The connection to a Wayland compositor, through wayland-zig.

/// Error: the EventError says why.
const Errors = error{ Error, WriteFailed, ReadFailed, EndOfStream, Protocol };

pub fn Connection(comptime config: display.Config) type {
    const window_count = @typeInfo(config.WindowId).@"enum".field_names.len;
    return struct {
        io: std.Io,
        stream: std.Io.net.Stream,
        /// The app's, so they stay put when the connection moves.
        stream_reader: *std.Io.net.Stream.Reader,
        stream_writer: *std.Io.net.Stream.Writer,
        id_next: u32,
        /// Room for every object the connection can have, so every deleted
        /// id is reused.
        id_recycle_stack: [object_count]wl.object,
        id_recycle_count: u32,
        registry: wl.object,
        /// Set until the compositor answers the sync connect writes, then
        /// the one after the binds, which .ready waits for.
        sync_callback: wl.object,
        bound: bool,
        /// The globals' registry names, from before the sync's answer.
        compositor_name: ?u32,
        xdg_wm_base_name: ?u32,
        shm_name: ?u32,
        presentation_name: ?u32,
        linux_dmabuf_name: ?u32,
        compositor: wl.object,
        xdg_wm_base: wl.object,
        shm: wl.object,
        /// Null if the compositor has none, as KWin 5 doesn't; frame callbacks
        /// stand in for its feedback.
        presentation: wl.object,
        /// Null if the compositor takes no dma-bufs.
        linux_dmabuf: wl.object,
        windows: [window_count]?Window,
        /// Buffers the app destroyed whose ids the compositor hasn't deleted
        /// yet, which can still be sent a release made before the destroy.
        destroyed: [object_count]Destroyed,
        destroyed_count: u32,

        const Self = @This();

        /// The objects the connection can have at once: the display, registry,
        /// two sync callbacks (the second is made before the first one's id is
        /// deleted), compositor, xdg_wm_base, shm, presentation and
        /// linux_dmabuf, then each window's surface, xdg_surface and
        /// xdg_toplevel, two feedbacks (the next frame's can be made before
        /// the last one's id is deleted), two delete syncs (likewise), and two
        /// pools, sets of buffers and sets of the dma-buf params that make
        /// them (the old ones until their ids are deleted).
        const object_count = 9 + window_count * (3 + 2 + 2 + 2 + 4 * display.max_window_images);

        const Destroyed = struct { object: wl.object, window: config.WindowId };

        const Window = struct {
            surface: wl.object,
            xdg_surface: wl.object,
            xdg_toplevel: wl.object,
            /// The size last reported to the app, or asked for until the
            /// first configure.
            size: display.WindowSize,
            /// The size from the toplevel's configure, applied by the
            /// xdg_surface's configure that follows.
            next_size: display.WindowSize,
            configured: bool,
            /// The wl_shm pool on the window's memfd, made with its first
            /// buffers, and again when they outgrow it: libwayland-server
            /// defers a pool's resize while the compositor references the
            /// pool, as KWin does, and checks buffers against its old size.
            pool: wl.object,
            pool_size: u32,
            buffers: [display.max_window_images]wl.object,
            buffer_count: u8,
            /// Objects of the window's old buffers whose ids aren't deleted
            /// yet. Until they are, new images wait in replacement, so a
            /// window never has more than two sets of buffers.
            deleting: u8,
            replacement: ?display.WindowImages,
            /// The compositor queues delete_id events until it sends another
            /// event, so a sync's done brings the ones replacement waits for.
            delete_sync: wl.object,
            /// The frame in flight's presentation feedback, or frame callback.
            feedback: wl.object,
        };

        /// Connects with blocking IO through io, and writes the requests for
        /// the globals, which handleBufferedEvents binds before .ready.
        pub fn connect(
            err: *display.ConnectError,
            env: *const wl.SockaddrEnv,
            io: std.Io,
            stream_reader: *std.Io.net.Stream.Reader,
            read_buffer: []u8,
            stream_writer: *std.Io.net.Stream.Writer,
            write_buffer: []u8,
        ) error{Error}!Self {
            const addr = blk: {
                var addr_err: wl.SockaddrError = undefined;
                break :blk wl.getSockaddr(env.*, &addr_err) catch {
                    err.* = .{ .wayland_address = addr_err };
                    return error.Error;
                };
            };
            const stream = wl.connect(io, &addr) catch |e| {
                err.* = .{ .wayland_connect = e };
                return error.Error;
            };
            errdefer wl.disconnect(io, stream);
            stream_reader.* = stream.reader(io, read_buffer);
            stream_writer.* = stream.writer(io, write_buffer);
            var c: Self = .{
                .io = io,
                .stream = stream,
                .stream_reader = stream_reader,
                .stream_writer = stream_writer,
                .id_next = @backingInt(wl.object.display) + 1,
                .id_recycle_stack = undefined,
                .id_recycle_count = 0,
                .registry = .null,
                .sync_callback = .null,
                .bound = false,
                .compositor_name = null,
                .xdg_wm_base_name = null,
                .shm_name = null,
                .presentation_name = null,
                .linux_dmabuf_name = null,
                .compositor = .null,
                .xdg_wm_base = .null,
                .shm = .null,
                .presentation = .null,
                .linux_dmabuf = .null,
                .windows = @splat(null),
                .destroyed = undefined,
                .destroyed_count = 0,
            };
            c.writeSetup(&c.stream_writer.interface) catch |e| {
                err.* = .{ .wayland_setup = e };
                return error.Error;
            };
            return c;
        }

        fn writeSetup(c: *Self, writer: *std.Io.Writer) error{WriteFailed}!void {
            c.registry = c.newId();
            try wl.display.get_registry(writer, .display, c.registry);
            c.sync_callback = c.newId();
            try wl.display.sync(writer, .display, c.sync_callback);
            try writer.flush();
        }

        /// Binds version 1, which sends only the events this library handles.
        fn bind(
            c: *Self,
            err: *display.EventError,
            writer: *std.Io.Writer,
            interface: []const u8,
            name: ?u32,
        ) Errors!wl.object {
            const global = name orelse {
                err.* = .{ .wayland_missing_global = interface };
                return error.Error;
            };
            const id = c.newId();
            try wl.registry.bind(writer, c.registry, global, interface, 1, id);
            return id;
        }

        pub fn close(c: *const Self) void {
            wl.disconnect(c.io, c.stream);
        }

        pub fn writeCreateWindow(
            c: *Self,
            id: config.WindowId,
            size: display.WindowSize,
        ) error{WriteFailed}!void {
            if (c.compositor == .null) std.debug.panic("writeCreateWindow before .ready", .{});
            const writer = &c.stream_writer.interface;
            const window: Window = .{
                .surface = c.newId(),
                .xdg_surface = c.newId(),
                .xdg_toplevel = c.newId(),
                .size = size,
                .next_size = size,
                .configured = false,
                .pool = .null,
                .pool_size = 0,
                .buffers = undefined,
                .buffer_count = 0,
                .deleting = 0,
                .replacement = null,
                .delete_sync = .null,
                .feedback = .null,
            };
            try wl.compositor.create_surface(writer, c.compositor, window.surface);
            try wl.xdg_wm_base.get_xdg_surface(
                writer,
                c.xdg_wm_base,
                window.xdg_surface,
                window.surface,
            );
            try wl.xdg_surface.get_toplevel(writer, window.xdg_surface, window.xdg_toplevel);
            c.windows[@backingInt(id)] = window;
        }

        /// A commit without a buffer asks for the first configure. The window
        /// appears once a buffer is committed after it.
        pub fn writeShowWindow(c: *Self, id: config.WindowId) error{WriteFailed}!void {
            try wl.surface.commit(
                &c.stream_writer.interface,
                c.windows[@backingInt(id)].?.surface,
            );
        }

        pub fn handleBufferedEvents(
            c: *Self,
            err: *display.EventError,
        ) error{Error}!?display.configure(config).Event {
            const buffered_reader = &c.stream_reader.interface;
            while (true) {
                const buffered = buffered_reader.buffered();
                if (buffered.len < 8) return null;
                const size = std.mem.readInt(u32, buffered[4..8], wl.native_endian) >> 16;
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
                if (c.handleMessage(err, &reader, &c.stream_writer.interface) catch |e| switch (e) {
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
            reader: *std.Io.Reader,
            writer: *std.Io.Writer,
        ) Errors!?display.configure(config).Event {
            const sender, const opcode, const size = try wl.readHeader(reader);
            if (sender == .display) switch (opcode) {
                wl.display.event.@"error" => {
                    err.* = .{ .wayland_error = .{
                        .object = try takeU32(reader),
                        .code = try takeU32(reader),
                        .message = .print("{s}", .{try takeString(reader)}),
                    } };
                    return error.Error;
                },
                wl.display.event.delete_id => {
                    const id: wl.object = @fromBackingInt(try takeU32(reader));
                    c.deleteId(id);
                    const index = c.destroyedIndex(id) orelse return null;
                    const window_id = c.destroyed[index].window;
                    c.destroyed[index] = c.destroyed[c.destroyed_count - 1];
                    c.destroyed_count -= 1;
                    const window = &c.windows[@backingInt(window_id)].?;
                    window.deleting -= 1;
                    if (window.deleting != 0) return null;
                    const images = window.replacement orelse return null;
                    window.replacement = null;
                    try c.replaceBuffers(window_id, &images);
                    return .{ .window_buffers = .{
                        .window = window_id,
                        .buffers = @ptrCast(window.buffers[0..window.buffer_count]),
                    } };
                },
                else => return unexpected(err, sender, opcode),
            };
            if (sender == c.registry) switch (opcode) {
                wl.registry.event.global => {
                    const name = try takeU32(reader);
                    const interface = try takeString(reader);
                    _ = try takeU32(reader); // version
                    if (std.mem.eql(u8, interface, wl.compositor.name)) c.compositor_name = name;
                    if (std.mem.eql(u8, interface, wl.xdg_wm_base.name)) c.xdg_wm_base_name = name;
                    if (std.mem.eql(u8, interface, wl.shm.name)) c.shm_name = name;
                    if (std.mem.eql(u8, interface, wl.presentation.name)) {
                        c.presentation_name = name;
                    }
                    if (std.mem.eql(u8, interface, wl.linux_dmabuf.name)) {
                        c.linux_dmabuf_name = name;
                    }
                    return null;
                },
                wl.registry.event.global_remove => {
                    _ = try takeU32(reader);
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            // every global came before the first; the app flushes the binds
            // and the second sync, after which everything the binds send has
            // come too
            if (sender == c.sync_callback) {
                _ = try takeU32(reader);
                if (c.bound) {
                    c.sync_callback = .null;
                    return .ready;
                }
                c.bound = true;
                c.compositor = try c.bind(err, writer, wl.compositor.name, c.compositor_name);
                c.xdg_wm_base = try c.bind(err, writer, wl.xdg_wm_base.name, c.xdg_wm_base_name);
                c.shm = try c.bind(err, writer, wl.shm.name, c.shm_name);
                if (c.presentation_name) |name| {
                    c.presentation = try c.bind(err, writer, wl.presentation.name, name);
                }
                if (c.linux_dmabuf_name) |name| {
                    c.linux_dmabuf = c.newId();
                    // 3 sends the modifiers as modifier events, where 4 sends
                    // them in a table through an fd
                    try wl.registry.bind(
                        writer,
                        c.registry,
                        name,
                        wl.linux_dmabuf.name,
                        3,
                        c.linux_dmabuf,
                    );
                }
                c.sync_callback = c.newId();
                try wl.display.sync(writer, .display, c.sync_callback);
                return null;
            }
            if (sender == c.linux_dmabuf) switch (opcode) {
                // the formats, each again in a modifier event
                wl.linux_dmabuf.event.format => {
                    _ = try takeU32(reader);
                    return null;
                },
                wl.linux_dmabuf.event.modifier => {
                    const format = try takeU32(reader);
                    const modifier = @as(u64, try takeU32(reader)) << 32 | try takeU32(reader);
                    if (format != drm_format_xrgb8888) return null;
                    return .{ .dmabuf_modifier = modifier };
                },
                else => return unexpected(err, sender, opcode),
            };
            if (sender == c.shm) switch (opcode) {
                // the formats it takes, which always include XRGB8888
                wl.shm.event.format => {
                    _ = try takeU32(reader);
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            if (sender == c.presentation) switch (opcode) {
                wl.presentation.event.clock_id => {
                    _ = try takeU32(reader);
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            if (c.destroyedIndex(sender) != null) {
                try reader.discardAll(size -| 8);
                return null;
            }
            if (sender == c.xdg_wm_base) switch (opcode) {
                wl.xdg_wm_base.event.ping => {
                    try wl.xdg_wm_base.pong(writer, c.xdg_wm_base, try takeU32(reader));
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            for (&c.windows, 0..) |*maybe_window, index| {
                const window = if (maybe_window.*) |*window| window else continue;
                const id: config.WindowId = @fromBackingInt(@intCast(index));
                if (sender == window.surface) {
                    // the outputs it entered or left
                    try reader.discardAll(size -| 8);
                    return null;
                }
                if (sender == window.delete_sync) {
                    _ = try takeU32(reader);
                    window.delete_sync = .null;
                    return null;
                }
                if (sender == window.feedback and c.presentation == .null) switch (opcode) {
                    wl.callback.event.done => {
                        _ = try takeU32(reader);
                        window.feedback = .null;
                        return .{ .shown = id };
                    },
                    else => return unexpected(err, sender, opcode),
                };
                if (sender == window.feedback) switch (opcode) {
                    wl.presentation_feedback.event.sync_output => {
                        _ = try takeU32(reader);
                        return null;
                    },
                    // the compositor destroys the feedback after either
                    wl.presentation_feedback.event.presented,
                    wl.presentation_feedback.event.discarded,
                    => {
                        try reader.discardAll(size -| 8);
                        window.feedback = .null;
                        return .{ .shown = id };
                    },
                    else => return unexpected(err, sender, opcode),
                };
                for (window.buffers[0..window.buffer_count], 0..) |buffer, buffer_index| {
                    if (sender != buffer) continue;
                    // sop's buffer indices are the replacement's already
                    if (window.replacement != null) {
                        try reader.discardAll(size -| 8);
                        return null;
                    }
                    return switch (opcode) {
                        wl.buffer.event.release => .{ .buffer_released = .{
                            .window = id,
                            .index = @intCast(buffer_index),
                        } },
                        else => unexpected(err, sender, opcode),
                    };
                }
                if (sender == window.xdg_surface) switch (opcode) {
                    wl.xdg_surface.event.configure => {
                        try wl.xdg_surface.ack_configure(
                            writer,
                            window.xdg_surface,
                            try takeU32(reader),
                        );
                        if (!window.configured) {
                            window.configured = true;
                            window.size = window.next_size;
                            return .{ .created = .{
                                .window = id,
                                .handle = .{ .wayland = @backingInt(window.surface) },
                                .size = window.size,
                            } };
                        }
                        if (std.meta.eql(window.next_size, window.size)) return null;
                        window.size = window.next_size;
                        return .{ .resize = .{ .window = id, .size = window.size } };
                    },
                    else => return unexpected(err, sender, opcode),
                };
                if (sender == window.xdg_toplevel) switch (opcode) {
                    wl.xdg_toplevel.event.configure => {
                        const width: i32 = @bitCast(try takeU32(reader));
                        const height: i32 = @bitCast(try takeU32(reader));
                        // the states
                        try reader.discardAll(size -| 16);
                        if (width < 0 or width > std.math.maxInt(u16) or
                            height < 0 or height > std.math.maxInt(u16))
                        {
                            err.* = .{ .wayland_configure_size = .{
                                .width = width,
                                .height = height,
                            } };
                            return error.Error;
                        }
                        // 0 leaves the size to the app
                        if (width != 0) window.next_size.width = @intCast(width);
                        if (height != 0) window.next_size.height = @intCast(height);
                        return null;
                    },
                    wl.xdg_toplevel.event.close => return .{ .close = id },
                    else => return unexpected(err, sender, opcode),
                };
            }
            return unexpected(err, sender, opcode);
        }

        pub fn writePresentationFeedback(c: *Self, id: config.WindowId) error{WriteFailed}!void {
            const window = &c.windows[@backingInt(id)].?;
            if (window.feedback != .null) return;
            window.feedback = c.newId();
            if (c.presentation == .null) {
                return wl.surface.frame(
                    &c.stream_writer.interface,
                    window.surface,
                    window.feedback,
                );
            }
            try wl.presentation.feedback(
                &c.stream_writer.interface,
                c.presentation,
                window.surface,
                window.feedback,
            );
        }

        pub fn writeWindowBuffers(
            c: *Self,
            id: config.WindowId,
            images: display.WindowImages,
        ) error{WriteFailed}!?[]const u32 {
            const window = &c.windows[@backingInt(id)].?;
            if (window.deleting != 0) {
                window.replacement = images;
                if (window.delete_sync == .null) {
                    window.delete_sync = c.newId();
                    try wl.display.sync(&c.stream_writer.interface, .display, window.delete_sync);
                }
                return null;
            }
            try c.replaceBuffers(id, &images);
            return @ptrCast(window.buffers[0..window.buffer_count]);
        }

        pub fn forgetWindowImages(c: *Self, id: config.WindowId) void {
            const window = &c.windows[@backingInt(id)].?;
            window.replacement = null;
        }

        fn replaceBuffers(
            c: *Self,
            id: config.WindowId,
            images: *const display.WindowImages,
        ) error{WriteFailed}!void {
            const window = &c.windows[@backingInt(id)].?;
            const writer = &c.stream_writer.interface;
            for (window.buffers[0..window.buffer_count]) |buffer| {
                try wl.buffer.destroy(writer, buffer);
                c.addDestroyed(buffer, id);
            }
            switch (images.memory) {
                .shm => |*shm| try c.writeShmBuffers(id, window, images.width, images.height, shm),
                .dmabuf => |*dmabuf| try c.writeDmabufBuffers(
                    id,
                    window,
                    images.width,
                    images.height,
                    dmabuf,
                ),
            }
        }

        fn addDestroyed(c: *Self, object: wl.object, window: config.WindowId) void {
            c.destroyed[c.destroyed_count] = .{ .object = object, .window = window };
            c.destroyed_count += 1;
            c.windows[@backingInt(window)].?.deleting += 1;
        }

        fn destroyedIndex(c: *const Self, object: wl.object) ?usize {
            for (c.destroyed[0..c.destroyed_count], 0..) |destroyed, index| {
                if (destroyed.object == object) return index;
            }
            return null;
        }

        fn writeShmBuffers(
            c: *Self,
            id: config.WindowId,
            window: *Window,
            width: u16,
            height: u16,
            images: *const @FieldType(@FieldType(display.WindowImages, "memory"), "shm"),
        ) error{WriteFailed}!void {
            if (images.offsets.len > display.max_window_images) std.debug.panic(
                "{d} images for a window, at most {d}",
                .{ images.offsets.len, display.max_window_images },
            );
            const writer = &c.stream_writer.interface;
            if (window.pool != .null and images.size > window.pool_size) {
                try wl.shm_pool.destroy(writer, window.pool);
                c.addDestroyed(window.pool, id);
                window.pool = .null;
            }
            if (window.pool == .null) {
                window.pool = c.newId();
                // the fd goes in a sendmsg of its own, after what's written
                try writer.flush();
                wl.shm.create_pool(
                    c.io,
                    c.stream,
                    c.shm,
                    window.pool,
                    images.memfd,
                    images.size,
                ) catch |e| switch (e) {
                    // a blocking unix socket sends a message this small whole
                    error.WriteTruncated => unreachable,
                    else => |write_error| {
                        c.stream_writer.err = write_error;
                        return error.WriteFailed;
                    },
                };
                window.pool_size = images.size;
            }
            for (images.offsets, window.buffers[0..images.offsets.len]) |offset, *buffer| {
                buffer.* = c.newId();
                try wl.shm_pool.create_buffer(
                    writer,
                    window.pool,
                    buffer.*,
                    @intCast(offset),
                    width,
                    height,
                    @intCast(images.stride),
                    .xrgb8888,
                );
            }
            window.buffer_count = @intCast(images.offsets.len);
        }

        fn writeDmabufBuffers(
            c: *Self,
            id: config.WindowId,
            window: *Window,
            width: u16,
            height: u16,
            images: *const @FieldType(@FieldType(display.WindowImages, "memory"), "dmabuf"),
        ) error{WriteFailed}!void {
            if (images.fds.len > display.max_window_images) std.debug.panic(
                "{d} images for a window, at most {d}",
                .{ images.fds.len, display.max_window_images },
            );
            if (c.linux_dmabuf == .null) std.debug.panic(
                "dma-buf images for a window, but the compositor takes no dma-bufs",
                .{},
            );
            const writer = &c.stream_writer.interface;
            for (
                images.fds,
                images.modifiers,
                images.offsets,
                images.strides,
                window.buffers[0..images.fds.len],
            ) |fd, modifier, offset, stride, *buffer| {
                const params = c.newId();
                try wl.linux_dmabuf.create_params(writer, c.linux_dmabuf, params);
                // the fd goes in a sendmsg of its own, after what's written
                try writer.flush();
                wl.linux_buffer_params.add(
                    c.io,
                    c.stream,
                    params,
                    fd,
                    0,
                    offset,
                    stride,
                    @truncate(modifier >> 32),
                    @truncate(modifier),
                ) catch |e| switch (e) {
                    // a blocking unix socket sends a message this small whole
                    error.WriteTruncated => unreachable,
                    else => |write_error| {
                        c.stream_writer.err = write_error;
                        return error.WriteFailed;
                    },
                };
                buffer.* = c.newId();
                try wl.linux_buffer_params.create_immed(
                    writer,
                    params,
                    buffer.*,
                    width,
                    height,
                    drm_format_xrgb8888,
                    0,
                );
                try wl.linux_buffer_params.destroy(writer, params);
                c.addDestroyed(params, id);
            }
            window.buffer_count = @intCast(images.fds.len);
        }

        fn newId(c: *Self) wl.object {
            var pool = c.idPool();
            defer c.saveIdPool(pool);
            return pool.new();
        }

        fn deleteId(c: *Self, id: wl.object) void {
            // IdPool would drop it, and the compositor's id table would grow
            if (c.id_recycle_count == c.id_recycle_stack.len) {
                std.debug.panic("object_count is missing an object, id {}", .{@backingInt(id)});
            }
            var pool = c.idPool();
            defer c.saveIdPool(pool);
            pool.delete(id);
        }

        fn idPool(c: *Self) wl.IdPool {
            return .{
                .next = c.id_next,
                .recycle_stack = &c.id_recycle_stack,
                .recycle_count = c.id_recycle_count,
            };
        }

        fn saveIdPool(c: *Self, pool: wl.IdPool) void {
            c.id_next = pool.next;
            c.id_recycle_count = pool.recycle_count;
        }
    };
}

pub fn errorDialog(
    env: *const wl.SockaddrEnv,
    io: std.Io,
    message: []const u8,
) error{Unsupported}!void {
    _ = env;
    _ = io;
    dialog_log.warn("!!!!!!!!!!!! TODO: implement the Wayland error dialog", .{});
    dialog_log.err("{s}", .{message});
    return error.Unsupported;
}

fn unexpected(err: *display.EventError, object: wl.object, opcode: u16) error{Error} {
    err.* = .{ .wayland_unexpected = .{ .object = @backingInt(object), .opcode = opcode } };
    return error.Error;
}

fn takeU32(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!u32 {
    return reader.takeInt(u32, wl.native_endian);
}

/// Reads a string argument, without its 0. It points into the message,
/// which handleBufferedEvents has checked fits the read buffer.
fn takeString(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }![]const u8 {
    const size = try takeU32(reader);
    const padded = try reader.take(std.mem.alignForward(u32, size, 4));
    return padded[0..size -| 1];
}

/// DRM's fourcc for XRGB8888, which wl_shm numbers 1 instead.
const drm_format_xrgb8888 = 0x34325258;

/// Keeps the error dialog's own problems apart from the error it reports.
const dialog_log = std.log.scoped(.error_dialog);

const std = @import("std");
const wl = @import("wl");
const display = @import("display.zig");
