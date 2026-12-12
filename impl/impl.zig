//! vow's concrete half, in window, image and slot indices: it starts sop,
//! talks to it and lays out the frames.  vow_template's configure types it
//! with a Zig app's ids, and libvow wraps it for C.  Each holds the state
//! sized by the app's configuration, and passes it in as a Storage.

comptime {
    if (@backingInt(builtin.target.toElfMachine()) != sop_layout.machine) @compileError(
        std.fmt.comptimePrint(
            "this vow_template embeds a sop for ELF machine {d}, and the app is built for {t}; " ++
                "import the vow_template variant named for {t}",
            .{ sop_layout.machine, builtin.cpu.arch, builtin.cpu.arch },
        ),
    );
}

pub const Clip = proto.Clip;

/// The app's configuration, serialized and checked.
pub const Config = struct {
    /// What sop reads, from a sealed memfd.
    memory: []align(@alignOf(proto.Config)) const u8,
    /// The configuration as sop sees it, checked as sop checks it, so vow lays
    /// out the shared memory as sop does.
    view: proto.ConfigView,
    names: proto.ErrorMessage.Names,
    window_names: []const []const u8,
    image_names: []const []const u8,
};

/// A configuration before it's serialized into the memory sop reads.
pub const ConfigSource = struct {
    /// Without a NUL, which the serialized name ends in.
    application_name: []const u8,
    application_version: u32,
    windows: []const proto.Config.FrameLimits,
    images: []const proto.Config.FrameLimits,
    pipelines: []const Pipeline,
    textures: []const proto.Config.Texture,
    samplers: []const proto.Config.Sampler,
    buffers: []const proto.Config.Buffer,

    /// A pipeline that writes each fragment over the target's value.
    pub const no_blend: proto.Config.Blend = .{
        .enabled = .no,
        .color_src = .one,
        .color_dst = .zero,
        .color_op = .add,
        .alpha_src = .one,
        .alpha_dst = .zero,
        .alpha_op = .add,
    };

    pub const Pipeline = struct {
        /// Whole words, as misalignedShader checks.
        vertex_spirv: []const u8,
        fragment_spirv: []const u8,
        push_size: u32,
        topology: proto.Config.Topology,
        blend: proto.Config.Blend,
    };

    /// The index of a pipeline whose SPIR-V isn't whole words, which
    /// serialize can't write, or null.  ConfigView.init checks the rest.
    pub fn misalignedShader(source: *const ConfigSource) ?usize {
        for (source.pipelines, 0..) |*pipeline, index| {
            if (pipeline.vertex_spirv.len % 4 != 0 or pipeline.fragment_spirv.len % 4 != 0) {
                return index;
            }
        }
        return null;
    }

    /// The size of the serialized configuration.
    pub fn size(source: *const ConfigSource) usize {
        var writer: Writer = .{ .memory = null };
        writer.config(source);
        return writer.offset;
    }

    /// Writes the configuration into memory, of size() bytes.
    pub fn serialize(
        source: *const ConfigSource,
        memory: []align(@alignOf(proto.Config)) u8,
    ) void {
        var writer: Writer = .{ .memory = memory };
        writer.config(source);
        std.debug.assert(writer.offset == memory.len);
    }

    /// Lays out the configuration, writing it only with memory.
    const Writer = struct {
        memory: ?[]u8,
        offset: usize = @sizeOf(proto.Config),

        fn config(writer: *Writer, source: *const ConfigSource) void {
            var header: proto.Config = .{
                .application_version = source.application_version,
                .application_name = writer.string(source.application_name),
                .windows = writer.table(proto.Config.FrameLimits, source.windows),
                .images = writer.table(proto.Config.FrameLimits, source.images),
                .pipelines = .{ .offset = 0, .count = @intCast(source.pipelines.len) },
                .textures = writer.table(proto.Config.Texture, source.textures),
                .samplers = writer.table(proto.Config.Sampler, source.samplers),
                .buffers = writer.table(proto.Config.Buffer, source.buffers),
            };
            header.pipelines.offset = writer.reserve(
                @alignOf(proto.Config.Pipeline),
                @sizeOf(proto.Config.Pipeline) * source.pipelines.len,
            );
            for (source.pipelines, 0..) |*pipeline, index| {
                const wire: proto.Config.Pipeline = .{
                    .vertex = writer.shader(pipeline.vertex_spirv),
                    .fragment = writer.shader(pipeline.fragment_spirv),
                    .push_size = pipeline.push_size,
                    .topology = pipeline.topology,
                    .blend = pipeline.blend,
                };
                writer.write(
                    header.pipelines.offset + index * @sizeOf(proto.Config.Pipeline),
                    std.mem.asBytes(&wire),
                );
            }
            writer.write(0, std.mem.asBytes(&header));
        }

        /// Room for byte_count bytes at a multiple of alignment, and its offset.
        fn reserve(writer: *Writer, alignment: usize, byte_count: usize) u32 {
            const offset = std.mem.alignForward(usize, writer.offset, alignment);
            if (writer.memory) |memory| @memset(memory[writer.offset..offset], 0);
            writer.offset = offset + byte_count;
            return @intCast(offset);
        }

        fn write(writer: *Writer, offset: usize, bytes: []const u8) void {
            if (writer.memory) |memory| @memcpy(memory[offset..][0..bytes.len], bytes);
        }

        fn put(writer: *Writer, alignment: usize, bytes: []const u8) u32 {
            const offset = writer.reserve(alignment, bytes.len);
            writer.write(offset, bytes);
            return offset;
        }

        /// The bytes and a NUL after them.
        fn string(writer: *Writer, bytes: []const u8) proto.Config.Table(u8) {
            const offset = writer.reserve(1, bytes.len + 1);
            writer.write(offset, bytes);
            writer.write(offset + bytes.len, &.{0});
            return .{ .offset = offset, .count = @intCast(bytes.len + 1) };
        }

        fn table(
            writer: *Writer,
            comptime T: type,
            items: []const T,
        ) proto.Config.Table(T) {
            return .{
                .offset = writer.put(@alignOf(T), std.mem.sliceAsBytes(items)),
                .count = @intCast(items.len),
            };
        }

        fn shader(writer: *Writer, spirv: []const u8) proto.Config.Table(u32) {
            return .{ .offset = writer.put(4, spirv), .count = @intCast(spirv.len / 4) };
        }
    };
};

/// A window's or image's frame in the shared memory, which the app writes
/// while the frame isn't in flight.  Its uploads run first, then its passes,
/// each drawing the draws added after it.  Gpu.beginFrame and
/// Gpu.beginImageFrame return it empty.
pub const Frame = struct {
    shared: proto.Frame,
    config: *const Config,
    /// The window's or image's state, which says when sop reads the frame.
    owner: Owner,

    const Owner = union(enum) {
        window: *const ?Gpu.AttachedWindow,
        image: *const ?Gpu.Image,
    };

    /// sop reads the frame from submit or drawImage until it's done with it.
    fn assertWritable(frame: *const Frame) void {
        const read = switch (frame.owner) {
            .window => |window| if (window.*) |*attached| attached.frame == .in_flight else false,
            .image => |image| if (image.*) |*created| created.draw == .drawing else false,
        };
        if (read) assertApiMisuse("a Frame written while sop reads its frame", .{});
    }

    /// Copies texture's contents from buffer, from offset.
    pub fn upload(frame: *const Frame, buffer: u32, texture: u32, offset: u32) void {
        frame.assertWritable();
        const counts = frame.shared.counts;
        const index = counts.upload_count;
        if (index == frame.shared.uploads.len) assertApiMisuse(
            "a frame with room for {d} uploads, by its max_uploads, got another",
            .{index},
        );
        const view = &frame.config.view;
        const buffer_size = view.buffers[buffer].size;
        const texture_config = &view.textures[texture];
        const texture_size = texture_config.size();
        const texel_size = texture_config.format.texelSize();
        if (offset % texel_size != 0 or offset > buffer_size or
            buffer_size - offset < texture_size) assertApiMisuse(
            "an upload of texture {s}, {d} bytes of {d} byte texels, from offset {d} " ++
                "in a {d} byte buffer",
            .{
                frame.config.names.textures[texture],
                texture_size,
                texel_size,
                offset,
                buffer_size,
            },
        );
        frame.shared.uploads[index] = .{ .buffer = buffer, .texture = texture, .offset = offset };
        counts.upload_count = index + 1;
    }

    pub fn pass(frame: *const Frame, clear: ?[4]f32) void {
        frame.assertWritable();
        const counts = frame.shared.counts;
        const index = counts.pass_count;
        if (index == frame.shared.passes.len) assertApiMisuse(
            "a frame with room for {d} passes, by its max_passes, got another",
            .{index},
        );
        frame.shared.passes[index] = .{
            .clear = clear orelse .{ 0, 0, 0, 0 },
            .first_draw = counts.draw_count,
            .load_op = if (clear == null) .keep else .clear,
        };
        counts.pass_count = index + 1;
    }

    pub fn clip(frame: *const Frame, c: Clip) Clip.Index {
        frame.assertWritable();
        const counts = frame.shared.counts;
        const index = counts.clip_count;
        if (index == frame.shared.clips.len) assertApiMisuse(
            "a frame with room for {d} clips, by its max_clips, got another",
            .{index},
        );
        frame.shared.clips[index] = c;
        counts.clip_count = index + 1;
        return @fromBackingInt(@intCast(index));
    }

    /// Adds a draw to the last pass, with push, the pipeline's push constants.
    pub fn draw(
        frame: *const Frame,
        pipeline: u16,
        push: []const u8,
        vertex_count: u32,
        instance_count: u32,
        draw_clip: Clip.Index,
    ) void {
        frame.assertWritable();
        const counts = frame.shared.counts;
        if (counts.pass_count == 0) {
            assertApiMisuse("a frame got a draw before any pass", .{});
        }
        const index = counts.draw_count;
        if (index == frame.shared.draws.len) assertApiMisuse(
            "a frame with room for {d} draws, by its max_draws, got another",
            .{index},
        );
        if (draw_clip != .none and @backingInt(draw_clip) >= counts.clip_count) assertApiMisuse(
            "a draw used clip {d}, but its frame has {d} clips",
            .{ @backingInt(draw_clip), counts.clip_count },
        );
        // fits, since the push area has room for max_draws of the largest
        @memcpy(frame.shared.push[counts.push_size..][0..push.len], push);
        frame.shared.draws[index] = .{
            .pipeline = pipeline,
            .clip = draw_clip,
            .vertex_count = vertex_count,
            .instance_count = instance_count,
        };
        counts.draw_count = index + 1;
        counts.push_size += @intCast(push.len);
    }
};

pub const Display = union(enum) {
    x11: struct {
        /// A second connection to the X server, already set up, that sop presents
        /// from. Gpu.init closes it.
        socket: std.os.linux.fd_t,
        /// From that connection's setup reply.
        resource_id_base: u32,
        resource_id_mask: u32,
        /// The windows' depth.
        depth: u8,
        // From the app's connection: an extension's opcodes are the
        // server's, and MIT-SHM, Present and DRI3 don't need each client to
        // negotiate its version, so they hold on sop's connection.
        shm_opcode: u8,
        shm_event_base: u8,
        present_opcode: u8,
        /// Null if the X server lacks DRI3. Windows then show frames through
        /// MIT-SHM.
        dri3: ?struct {
            opcode: u8,
            /// Whether the X server has DRI3 1.2, which takes dma-bufs with
            /// modifiers. Before 1.2, the GPU copies each frame into a linear
            /// dma-buf, if the driver can.
            modifiers: bool,
        },
        /// The screen's root window, which sop uses to ask DRI3 for the X server's
        /// GPU.
        root: u32,
        /// From display's connectRenderer, which made the connection. sop's Present
        /// serials count from it, in their low 24 bits.
        present_serial_base: u32,
    },
    wayland: struct {
        /// The app's connection. sop gets a dup of it.
        socket: std.os.linux.fd_t,
        /// The compositor's GPU, from display's dmabuf_main_device event. If it's
        /// null, windows show frames through shared memory.
        main_device: ?u64,
    },
    /// No display server. The app can't attach windows.
    headless,
};

pub const Window = struct {
    width: u16,
    height: u16,
    handle: union(enum) {
        x11: u32,
        /// The wl_surface.
        wayland: u32,
    },
};

/// XRGB8888 images of one size, in one memfd that a wl_shm pool maps.
pub const WindowImages = struct {
    width: u16,
    height: u16,
    memory: union(enum) {
        /// For a wl_shm pool.
        shm: struct {
            memfd: std.os.linux.fd_t,
            /// The memfd's size, which the pool maps.
            size: u32,
            /// The number of bytes from one row to the next.
            stride: u32,
            /// The offset of each image in the memfd.
            offsets: []const u32,
        },
        /// For zwp_linux_dmabuf_v1: one single-plane dma-buf per image.
        /// setWindowBuffers closes their fds.
        dmabuf: struct {
            fds: []const std.os.linux.fd_t,
            modifiers: []const u64,
            offsets: []const u32,
            strides: []const u32,
            /// With explicit sync, a DRM syncobj timeline per image, for
            /// wp_linux_drm_syncobj_manager_v1, else empty. setWindowBuffers
            /// closes their fds.
            timelines: []const std.os.linux.fd_t,
        },
    },
};

pub const InitError = union(enum) {
    syscall: struct { call: []const u8, object: []const u8, errno: u16 },
    /// What's wrong with system_elf_path.
    bad_system_elf: []const u8,
    system_elf_syscall: struct { what: []const u8, errno: u16 },

    pub fn format(err: InitError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .syscall => |s| try writer.print(
                "{s} for {s} failed, errno {d}",
                .{ s.call, s.object, s.errno },
            ),
            .bad_system_elf => |problem| try writer.print(
                "{s}: {s}",
                .{ system_elf_path, problem },
            ),
            .system_elf_syscall => |s| try writer.print(
                "{s} {s} failed, errno {d}",
                .{ s.what, system_elf_path, s.errno },
            ),
        }
    }
};

pub const SopExit = proto.SopExit;

pub const Device = proto.Device;

pub const Presenting = proto.Presenting;

pub const DispatchError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeouts,
        /// and printed the stack where it's stuck. Call Gpu.deinit, which
        /// kills sop, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DispatchError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{DispatchError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .names = names,
        };
        return error.DispatchError;
    }

    pub fn format(
        err: *const DispatchError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

pub const LoadVulkanError = proto.LoadVulkanError;

pub const AllocDeviceListError = proto.AllocDeviceListError;

pub const DeallocDeviceListError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeouts,
        /// and printed the stack where it's stuck. Call Gpu.deinit, which
        /// kills sop, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DeallocDeviceListError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{DeallocDeviceListError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .names = names,
        };
        return error.DeallocDeviceListError;
    }

    pub fn format(
        err: *const DeallocDeviceListError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

pub const ReadDeviceError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeouts,
        /// and printed the stack where it's stuck. Call Gpu.deinit, which
        /// kills sop, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *ReadDeviceError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{ReadDeviceError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .names = names,
        };
        return error.ReadDeviceError;
    }

    pub fn format(
        err: *const ReadDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

pub const CreateDeviceError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = proto.CreateDeviceError.Kind;

    pub fn set(
        err: *CreateDeviceError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{CreateDeviceError} {
        err.* = .{
            .kind = proto.CreateDeviceError.init(message).kind,
            .message = message,
            .names = names,
        };
        return error.CreateDeviceError;
    }

    pub fn format(
        err: *const CreateDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

/// The wl_buffers the app made from newWindowImages' images.
pub const WindowBuffers = struct {
    /// In the images' order.
    ids: []const u32,
    /// With timelines in the images: the window's
    /// wp_linux_drm_syncobj_surface_v1, and each buffer's
    /// wp_linux_drm_syncobj_timeline_v1, in the images' order.
    explicit_sync: ?ExplicitSync,

    pub const ExplicitSync = struct { surface: u32, timelines: []const u32 };
};

pub const CreateDeviceOptions = struct {
    /// Wayland: the compositor takes linux-drm-syncobj-v1 timelines. Windows
    /// that get dma-bufs then get explicit sync, if the device's render node
    /// has syncobj timelines.
    explicit_sync: bool = false,
    /// How long the driver can take to create the device, from sop's ack. Past
    /// it, createDevice fails with timed_out, or timedOut reports it after
    /// startCreateDevice. Creating a device usually takes well under a second,
    /// but NVIDIA's driver has been seen taking 20 s, or never finishing.
    timeout: Timeout = default_timeout,
};

pub const DestroyDeviceOptions = struct {
    /// How long the GPU can take to finish the device's work, plus how long the
    /// driver can take to destroy the device, from sop's ack. Past it,
    /// destroyDevice fails with timed_out, or timedOut reports it after
    /// startDestroyDevice. NVIDIA's driver has been seen taking 12 s.
    timeout: Timeout = default_timeout,
};

pub const DeinitOptions = struct {
    /// How long the GPU can take to finish the device's work, plus how long the
    /// driver can take to destroy the device, after it finishes a pending
    /// startCreateDevice or startDestroyDevice. Past it, deinit kills sop.
    timeout: Timeout = default_timeout,
};

/// A request that can time out.
pub const Pending = enum { create_device, destroy_device };

/// For a call whose request sop replies to.
pub const RequestOptions = struct {
    /// How long sop can take on the request, from its ack. Past it, the call
    /// fails with timed_out, and only deinit is left. It also bounds a later
    /// call's wait for sop to finish what this call started, such as freeing a
    /// retired renderer. With infinite, a hang there blocks the call and vow
    /// logs nothing.
    timeout: Timeout = default_timeout,
};

/// For a call that sends sop a request it doesn't reply to.
pub const SendOptions = struct {
    /// How long sop can take on the request, from vow sending it. A later call
    /// waits for sop to finish it at most this long, then fails with timed_out,
    /// and only deinit is left.
    timeout: Timeout = default_timeout,
};

pub const SubmitOptions = struct {
    /// How long sop can take on the frame each time it's out of its main loop
    /// for it: taking the frame, and finishing it once the GPU is done. It
    /// doesn't bound the GPU. A call that waits for sop to return from the
    /// frame waits at most this long, then fails with timed_out, and only
    /// deinit is left.
    timeout: Timeout = default_timeout,
};

/// For a call that reads what sop sent.
pub const ReadOptions = struct {
    /// How long the call waits for the rest of a message sop sent. Past it,
    /// the call fails with timed_out, and only deinit is left.
    timeout: Timeout = default_timeout,
};

pub const Timeout = union(enum) {
    millis: u32,
    infinite,

    fn pollMs(timeout: Timeout) i32 {
        return switch (timeout) {
            .millis => |ms| std.math.cast(i32, ms) orelse std.math.maxInt(i32),
            .infinite => -1,
        };
    }

    /// When it runs out, counting from since_ns, or null for never.
    fn deadlineNs(timeout: Timeout, since_ns: u64) ?u64 {
        return switch (timeout) {
            .millis => |ms| since_ns + @as(u64, ms) * std.time.ns_per_ms,
            .infinite => null,
        };
    }
};

/// Each call's default.
const default_timeout: Timeout = .{ .millis = 5000 };

pub const DestroyDeviceError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// The GPU or the driver is still destroying the device, and might never
        /// finish. Call deinit to kill sop, or wait longer with extendTimeout, as
        /// after startDestroyDevice. With the message sop_timed_out, vow didn't send
        /// the request, and only deinit is left.
        timed_out,
    };

    pub fn set(
        err: *DestroyDeviceError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{DestroyDeviceError} {
        err.* = .{
            .kind = socketKind(DestroyDeviceError.Kind, message),
            .message = message,
            .names = names,
        };
        return error.DestroyDeviceError;
    }

    pub fn format(
        err: *const DestroyDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

/// The kind of a failure to talk to sop.
/// A flag of sop's in the shared memory.
fn isSet(flag: proto.Flag) bool {
    return switch (flag) {
        .clear => false,
        .set => true,
        _ => std.debug.panic("sop wrote {d} to a window's flag", .{@backingInt(flag)}),
    };
}

fn socketKind(comptime Kind: type, message: proto.ErrorMessage) Kind {
    return switch (message) {
        .sop_exited => .sop_exited,
        .sop_timed_out => .timed_out,
        else => std.debug.panic("{f} isn't a failure to talk to sop", .{&message}),
    };
}

pub const AttachWindowError = proto.AttachWindowError;

pub const DetachWindowError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeouts,
        /// and printed the stack where it's stuck. Call Gpu.deinit, which
        /// kills sop, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DetachWindowError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{DetachWindowError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .names = names,
        };
        return error.DetachWindowError;
    }

    pub fn format(
        err: *const DetachWindowError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

pub const ResizeWindowError = proto.ResizeWindowError;

pub const NewWindowImagesError = proto.NewWindowImagesError;

pub const SetWindowBuffersError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeouts,
        /// and printed the stack where it's stuck. Call Gpu.deinit, which
        /// kills sop, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *SetWindowBuffersError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{SetWindowBuffersError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .names = names,
        };
        return error.SetWindowBuffersError;
    }

    pub fn format(
        err: *const SetWindowBuffersError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

pub const FrameError = proto.FrameError;

pub const CreateImageError = proto.CreateImageError;

pub const DestroyImageError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeouts,
        /// and printed the stack where it's stuck. Call Gpu.deinit, which
        /// kills sop, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DestroyImageError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{DestroyImageError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .names = names,
        };
        return error.DestroyImageError;
    }

    pub fn format(
        err: *const DestroyImageError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

pub const DrawImageError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    names: *const proto.ErrorMessage.Names,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeouts,
        /// and printed the stack where it's stuck. Call Gpu.deinit, which
        /// kills sop, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DrawImageError,
        names: *const proto.ErrorMessage.Names,
        message: proto.ErrorMessage,
    ) error{DrawImageError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .names = names,
        };
        return error.DrawImageError;
    }

    pub fn format(
        err: *const DrawImageError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.names)});
    }
};

/// The state of each window and image, which the template holds in arrays
/// of the configuration's counts and passes to each Gpu call.  Gpu.init
/// fills it.
/// The part of Storage that the calls on a *const Gpu read.
pub const ConstStorage = struct {
    windows: []const ?Gpu.AttachedWindow,
    wayland_windows: ?[]const Gpu.WaylandWindow,
    images: []const ?Gpu.Image,
    image_memfds: []const Gpu.ImageMemfd,
};

pub const Storage = struct {
    /// Each window's frame then each image's, in the shared memory.
    frames: []proto.Frame,
    /// On Wayland, the memfds the app's wl_shm pools map; otherwise only
    /// during Gpu.init, until sop has its copies.
    window_memfds: []std.os.linux.fd_t,
    windows: []?Gpu.AttachedWindow,
    /// Wayland only.
    wayland_windows: ?[]Gpu.WaylandWindow,
    window_retire_timeouts: []Timeout,
    /// The created images'.
    images: []?Gpu.Image,
    /// Per image, created or not: its memfd for its pixels, which sop maps
    /// too.
    image_memfds: []Gpu.ImageMemfd,
    draw_timeouts: []Timeout,
    image_retire_timeouts: []Timeout,
};

pub const Gpu = struct {
    /// The memory sop maps too, laid out by gpu.config.view.layout.
    shared_memory: []align(std.heap.page_size_min) u8,
    shared: proto.Shared,
    config: *const Config,
    /// On the app's end of the socketpair to sop, which hangs up when sop
    /// exits, as is writer.
    reader: linux.FdReader,
    writer: linux.FdWriter,
    frame_eventfd: std.os.linux.fd_t,
    sop: std.os.linux.fd_t,
    sop_pid: std.os.linux.pid_t,
    /// The socket's SO_RCVTIMEO, for the reads of what sop already sent.
    receive_timeout: Timeout = .infinite,
    sop_state: SopState = .idle,
    /// Each operation's timeout, from the call that started it, which bounds
    /// a wait for sop to return from it. sop is only ever in the last request
    /// vow sent.
    request_timeout: Timeout = default_timeout,
    state: State = .unloaded,
    /// The devices from allocDeviceList still to read with readDevice.
    devices_unread: u32 = 0,

    /// What vow knows sop is doing.
    const SopState = union(enum) {
        /// In its main loop, or out of it in operations of its own, with vow
        /// waiting for nothing.
        idle,
        /// Serving the request vow sent last, until it returns to its main
        /// loop, which vow learns only once it claims sop again.
        serving: proto.RequestTag,
        /// Out of its main loop, with vow waiting for it to return to send
        /// the request.
        claiming: Claiming,
        waiting_for_ack: proto.RequestTag,
        /// In the request, from its ack, with vow waiting for the reply.
        operating: Operating,
        /// A wait for sop timed out, after which only deinit is valid.
        timed_out: union(enum) {
            claiming: Claiming,
            operating: Operating,
            /// Waiting for the rest of a message, with nothing else to wait for.
            message,
        },
        /// sop exited, which every later call that sends to it reports again.
        exited,
    };

    const Claiming = struct {
        request: proto.RequestTag,
        operating: Operating,
        /// When vow started waiting, which times sop taking a request vow sent
        /// before, while sop's operation still reads idle.
        since_ns: u64,
        /// The claiming call's, which bounds what sop does that no call
        /// started.
        timeout: Timeout,
    };

    const Operating = struct {
        operation: proto.Operation,
        /// When sop started it, in CLOCK_MONOTONIC nanoseconds.
        since_ns: u64,
    };

    const State = union(enum) {
        /// Until loadVulkan succeeds.
        unloaded,
        /// The failure of the last startCreateDevice, until createdDevice
        /// takes it. Also while sop creates or destroys the device, which
        /// deviceState tells from sop_state. A failure while sop destroys the
        /// device is a create that failed after sop made the device, which
        /// the app sees as still creating.
        no_device: ?proto.CreateDeviceError,
        created: CreatedDevice,
    };

    /// What the app can do with the device: state, with the device request
    /// sop serves from its ack, which only create_device and destroy_device
    /// leave out past the call that sent it. While one is out, a call that
    /// sends a request is API misuse: it would wait for a reply sop sends
    /// only after the driver.
    const DeviceState = enum { unloaded, no_device, creating, created, destroying };

    fn deviceState(gpu: *const Gpu) DeviceState {
        return switch (gpu.state) {
            .unloaded => .unloaded,
            .created => .created,
            .no_device => |failed| if (gpu.pendingRequest()) |pending| switch (pending) {
                .create_device => .creating,
                .destroy_device => if (failed == null) .destroying else .creating,
            } else .no_device,
        };
    }

    fn pendingRequest(gpu: *const Gpu) ?Pending {
        const operating = switch (gpu.sop_state) {
            .operating => |operating| operating,
            .idle,
            .serving,
            .claiming,
            .waiting_for_ack,
            .timed_out,
            .exited,
            => return null,
        };
        if (operating.operation.kind != .request) return null;
        const request: proto.RequestTag = @fromBackingInt(
            @intCast(operating.operation.index),
        );
        return switch (request) {
            .create_device => .create_device,
            .destroy_device => .destroy_device,
            else => null,
        };
    }

    /// create_device's second reply.
    const DeviceResult = union(enum) {
        created: CreatedDevice,
        failed: proto.CreateDeviceError,
    };

    const CreatedDevice = struct {
        host_memory: union(proto.HostMemory) {
            memfd,
            /// The dma-buf of the app's buffers, mapped.
            dma_buf: BufferMapping,
        },
        /// The device address of the app's buffers, 0 with none.
        buffer_address: u64,
        /// Wayland: whether windows get dma-bufs instead of their memfds.
        dmabuf_window_images: bool,
        /// Whether those dma-bufs come with timelines, for explicit sync.
        explicit_sync: bool,

        /// Empty without buffers.
        const BufferMapping = []align(std.heap.page_size_min) u8;

        fn unmap(device: *const CreatedDevice) void {
            switch (device.host_memory) {
                .memfd => {},
                .dma_buf => |mapping| if (mapping.len != 0) linux.munmap(mapping),
            }
        }
    };

    pub const Image = struct {
        width: u16,
        height: u16,
        /// Where its pixels are: its memfd, or with host_memory dma_buf, the
        /// dma-buf sop's renderer copies them into, mapped.
        pixels: union(enum) { memfd, dma_buf: []align(std.heap.page_size_min) const u8 },
        draw: union(enum) {
            none,
            /// Until sop says the GPU is done.
            drawing,
            /// imagePixels gives its pixels.
            drawn,
            /// It takes no draw until it's created again.
            failed: FrameError,
        } = .none,
    };

    pub const ImageMemfd = struct {
        fd: std.os.linux.fd_t,
        /// All of it, which never shrinks, so another size can use it.
        mapped: ?[]align(std.heap.page_size_min) const u8 = null,
    };

    pub const AttachedWindow = struct {
        presenting: Presenting,
        /// Its last frame. A failure sop sends can come before any reply, so
        /// whatever reads it from sop keeps it here.
        frame: FrameSlot = .idle,
        /// From submit, for sop's operations on its frame.
        frame_timeout: Timeout = default_timeout,
    };

    const FrameSlot = union(enum) {
        idle,
        /// Submitted, until frameShown or sop says it failed.
        in_flight,
        /// No frame until resizeWindow.
        failed: FrameError,
        /// No frame until a resizeWindow succeeds.
        resize_failed,
    };

    /// Its memfd is storage.window_memfds' at the same index.
    pub const WaylandWindow = struct {
        memfd_size: u32 = 0,
        width: u16 = 0,
        height: u16 = 0,
        offsets: [proto.window_buffer_count]u32 = undefined,
        buffers: union(enum) {
            none,
            /// sop has buffers for the window's size, whose images wait for
            /// the app to make them.
            new_images: NewImages,
            set,
        } = .none,

        const NewImages = union(enum) {
            /// In the window's memfd, or not received from sop yet.
            pending,
            dmabufs: struct {
                images: proto.WindowImages,
                fds: [proto.window_buffer_count]std.os.linux.fd_t,
                /// With explicit sync, each image's.
                timelines: ?[proto.window_buffer_count]std.os.linux.fd_t,
            },
            /// Without dma-buf images, with host_memory dma_buf: the dma-buf
            /// sop's renderer copies the frames into.
            frames_fd: std.os.linux.fd_t,
        };

        /// Closes the fds of the new images, which the compositor has its own
        /// copies of once the app made them.
        fn setBuffers(
            window: *WaylandWindow,
            buffers: @FieldType(WaylandWindow, "buffers"),
        ) void {
            switch (window.buffers) {
                .none, .set => {},
                .new_images => |new_images| switch (new_images) {
                    .pending => {},
                    .dmabufs => |dmabufs| {
                        for (dmabufs.fds) |dmabuf| linux.close(.flush_unreachable, dmabuf);
                        if (dmabufs.timelines) |timelines| for (timelines) |timeline| {
                            linux.close(.flush_unreachable, timeline);
                        };
                    },
                    .frames_fd => |frames_fd| linux.close(.flush_unreachable, frames_fd),
                },
            }
            window.buffers = buffers;
        }
    };

    /// A size for Options.sop_read_buffer and sop_write_buffer that fits any one
    /// message. sop_read_buffer must be at least this big.
    pub const sop_read_buffer_size = proto.reply_buffer_size;
    pub const sop_write_buffer_size = proto.request_buffer_size;

    pub const Options = struct {
        environ: std.process.Environ,
        display: Display,
        /// Where sop writes its logs and its panic and crash traces, along with
        /// anything the libraries it loads print.
        sop_stderr: union(enum) {
            /// The app's stderr. The app's own writes can't land in the middle of one
            /// of sop's log lines. They can land between the writes of a crash trace,
            /// or of a library's output.
            inherit,
            /// An fd the app made, such as a pipe's write end or a log file. Gpu.init
            /// doesn't close it. sop writes each log line whole, in one write of at
            /// most PIPE_BUF. So an app can read a pipe and forward each line to its
            /// stderr under its own logFn's lock, keeping sop's lines apart from its
            /// own.
            fd: std.os.linux.fd_t,
        },
        /// The least severe level that sop logs. The app's std.log settings don't
        /// reach sop, because sop is a separate process.
        sop_log_level: std.log.Level = .info,
        /// The buffer the Gpu reads from sop into, until deinit. It must be at least
        /// sop_read_buffer_size, because the Gpu takes an event only once all of it
        /// is buffered. A bigger buffer takes fewer syscalls.
        sop_read_buffer: []u8,
        /// The buffer the Gpu writes to sop from, until deinit. Any size works, and
        /// a bigger one takes fewer syscalls.
        sop_write_buffer: []u8,
    };

    pub fn init(
        storage: Storage,
        config: *const Config,
        err: *InitError,
        options: Options,
    ) error{InitError}!Gpu {
        if (options.sop_read_buffer.len < sop_read_buffer_size) assertApiMisuse(
            "sop_read_buffer is {d} bytes, less than sop_read_buffer_size, {d}",
            .{ options.sop_read_buffer.len, sop_read_buffer_size },
        );
        // sop has its own copy once it starts
        defer switch (options.display) {
            .x11 => |*x11| linux.close(.socket, x11.socket),
            .wayland, .headless => {},
        };
        const sockets = switch (linux.socketpair(.stream, .{})) {
            .fds => |fds| fds,
            .errno => |e| return systemError(err, "socketpair", "sop", e),
        };
        errdefer linux.close(.socket, sockets[0]);
        defer linux.close(.socket, sockets[1]);

        const frame_eventfd = switch (linux.eventfd.create(0, .{}, .{})) {
            .fd => |eventfd| eventfd,
            .errno => |e| return systemError(err, "eventfd", "sop's frames", e),
        };
        errdefer linux.close(.eventfd, frame_eventfd);

        const exe = switch (linux.memfdCreate("sop", .{})) {
            .fd => |memfd| memfd,
            .errno => |e| return systemError(err, "memfd_create", "sop's executable", e),
        };
        defer linux.close(.memfd, exe);
        try writeSop(err, exe);

        for (storage.window_memfds, 0..) |*memfd, made| {
            memfd.* = switch (linux.memfdCreate("vow window", .{})) {
                .fd => |window_memfd| window_memfd,
                .errno => |e| {
                    for (storage.window_memfds[0..made]) |made_memfd| {
                        linux.close(.memfd, made_memfd);
                    }
                    return systemError(err, "memfd_create", "a window's frames", e);
                },
            };
        }
        // sop has its own copies once it starts, and on Wayland the app
        // keeps its own for the pools it makes
        defer if (options.display != .wayland) {
            for (storage.window_memfds) |memfd| linux.close(.memfd, memfd);
        };
        errdefer if (options.display == .wayland) {
            for (storage.window_memfds) |memfd| linux.close(.memfd, memfd);
        };

        for (storage.image_memfds, 0..) |*memfd, made| {
            memfd.* = .{
                .fd = switch (linux.memfdCreate("vow image", .{})) {
                    .fd => |image_memfd| image_memfd,
                    .errno => |e| {
                        for (storage.image_memfds[0..made]) |made_memfd| {
                            linux.close(.memfd, made_memfd.fd);
                        }
                        return systemError(err, "memfd_create", "an image's pixels", e);
                    },
                },
            };
        }
        errdefer for (storage.image_memfds) |memfd| linux.close(.memfd, memfd.fd);

        const config_memfd = try writeConfig(err, config.memory);
        defer linux.close(.memfd, config_memfd);

        const shared_memfd = switch (linux.memfdCreate("vow shared", .{ .ALLOW_SEALING = true })) {
            .fd => |memfd| memfd,
            .errno => |e| return systemError(err, "memfd_create", "the shared memory", e),
        };
        // sop has its own copy once it starts, and the mapping keeps it
        defer linux.close(.memfd, shared_memfd);
        const layout = &config.view.layout;
        const truncate_errno = linux.ftruncate(shared_memfd, @intCast(layout.size));
        if (truncate_errno != .SUCCESS) {
            return systemError(err, "ftruncate", "the shared memory", truncate_errno);
        }
        // a smaller memfd would fault sop's reads past its end
        const F = std.os.linux.F;
        const seals = F.SEAL_GROW | F.SEAL_SHRINK | F.SEAL_SEAL;
        switch (std.os.linux.errno(std.os.linux.fcntl(shared_memfd, F.ADD_SEALS, seals))) {
            .SUCCESS => {},
            else => |e| return systemError(err, "fcntl F_ADD_SEALS", "the shared memory", e),
        }
        const shared_memory = switch (linux.mmap(.shared_rw, shared_memfd, layout.size)) {
            .mapped => |mapped| mapped,
            .errno => |e| return systemError(err, "mmap", "the shared memory", e),
        };
        errdefer linux.munmap(shared_memory);
        const shared = config.view.shared(shared_memory);
        config.view.mapFrames(shared_memory.ptr, storage.frames);
        // sop starts out of its main loop, in its start, timed from here
        shared.status.operation_since_ns.store(monotonicNs(), .monotonic);

        var arg_buffers: [10][24]u8 = undefined;
        const argv: [13:null]?[*:0]const u8 = switch (options.display) {
            .x11 => |*x11| .{
                "sop",
                @tagName(options.sop_log_level),
                "x11",
                formatUint(&arg_buffers[0], x11.resource_id_base),
                formatUint(&arg_buffers[1], x11.resource_id_mask),
                formatUint(&arg_buffers[2], x11.depth),
                formatUint(&arg_buffers[3], x11.shm_opcode),
                formatUint(&arg_buffers[4], x11.shm_event_base),
                formatUint(&arg_buffers[5], x11.present_opcode),
                // extension opcodes start at 128, so 0 is none
                formatUint(&arg_buffers[6], if (x11.dri3) |dri3| dri3.opcode else 0),
                formatUint(
                    &arg_buffers[7],
                    @intFromBool(if (x11.dri3) |dri3| dri3.modifiers else false),
                ),
                formatUint(&arg_buffers[8], x11.root),
                formatUint(&arg_buffers[9], x11.present_serial_base),
            },
            .wayland => |*wayland| .{
                "sop",
                @tagName(options.sop_log_level),
                "wayland",
                // dev_t 0 is no DRM device
                formatUint(&arg_buffers[0], wayland.main_device orelse 0),
                null,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
            },
            .headless => .{
                "sop",
                @tagName(options.sop_log_level),
                "headless",
                null,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
            },
        };
        const app_pid = std.os.linux.getpid();
        const sop = switch (linux.clone3(.fork_pidfd)) {
            .child => {
                // only syscalls from here, since the app's other threads may
                // have held locks at the fork

                // a sop stuck in the GPU's driver never sees the app's end of
                // the socket close
                switch (std.os.linux.errno(std.os.linux.prctl(
                    @backingInt(std.os.linux.PR.SET_PDEATHSIG),
                    @backingInt(std.os.linux.SIG.KILL),
                    0,
                    0,
                    0,
                ))) {
                    .SUCCESS => {},
                    else => |e| execFailed("prctl PR_SET_PDEATHSIG", e),
                }
                // the app exited before the prctl
                if (std.os.linux.getppid() != app_pid) std.os.linux.exit_group(127);

                // to proto.fds' numbers, and stderr's, without close-on-exec;
                // one of those numbers can hold a source still to be moved, so
                // first every source moves above them all, the memfds in place in
                // the child's copy of storage
                const sources = [_]?std.os.linux.fd_t{
                    sockets[1],
                    frame_eventfd,
                    exe,
                    switch (options.display) {
                        .x11 => |*x11| x11.socket,
                        .wayland => |*wayland| wayland.socket,
                        .headless => null,
                    },
                    switch (options.sop_stderr) {
                        .inherit => null,
                        .fd => |stderr| stderr,
                    },
                    config_memfd,
                    shared_memfd,
                };
                const targets = [_]std.os.linux.fd_t{
                    proto.fds.socket,
                    proto.fds.frame_eventfd,
                    proto.fds.exe,
                    proto.fds.display,
                    2,
                    proto.fds.config,
                    proto.fds.shared,
                };
                const memfd_count = storage.window_memfds.len + storage.image_memfds.len;
                const above_targets = @max(
                    comptime std.mem.max(std.os.linux.fd_t, &targets) + 1,
                    proto.fds.window_base + @as(std.os.linux.fd_t, @intCast(memfd_count)),
                );
                var moved: [sources.len]std.os.linux.fd_t = undefined;
                for (sources, &moved) |source, *high| if (source) |from| {
                    high.* = moveAbove(from, above_targets);
                };
                for (storage.window_memfds) |*memfd| memfd.* = moveAbove(memfd.*, above_targets);
                for (storage.image_memfds) |*memfd| {
                    memfd.fd = moveAbove(memfd.fd, above_targets);
                }
                for (sources, moved, targets) |source, high, target| {
                    if (source != null) {
                        moveTo(high, target);
                    } else if (target != 2) {
                        // an fd of the app's at the number, without close-on-exec
                        switch (std.os.linux.errno(std.os.linux.close(target))) {
                            .SUCCESS, .BADF => {},
                            else => |e| execFailed("close", e),
                        }
                    }
                }
                var memfd_target: std.os.linux.fd_t = proto.fds.window_base;
                for (storage.window_memfds) |memfd| {
                    moveTo(memfd, memfd_target);
                    memfd_target += 1;
                }
                for (storage.image_memfds) |memfd| {
                    moveTo(memfd.fd, memfd_target);
                    memfd_target += 1;
                }
                // the moved copies, and any fd the app opened without
                // close-on-exec
                switch (linux.closeRange(
                    above_targets,
                    std.math.maxInt(std.os.linux.fd_t),
                )) {
                    .SUCCESS => {},
                    // Linux before 5.9, or a seccomp filter that refuses it
                    .NOSYS, .PERM => closeFrom(above_targets),
                    else => |e| execFailed("close_range", e),
                }
                execFailed(
                    "execveat",
                    linux.execve(
                        .fd,
                        proto.fds.exe,
                        &argv,
                        options.environ.block.slice.ptr,
                    ),
                );
            },
            .parent => |parent| parent,
            .parent_errno => |e| return systemError(err, "clone3", "sop", e),
        };
        for (storage.windows) |*window| window.* = null;
        for (storage.images) |*image| image.* = null;
        for (storage.window_retire_timeouts) |*timeout| timeout.* = default_timeout;
        for (storage.draw_timeouts) |*timeout| timeout.* = default_timeout;
        for (storage.image_retire_timeouts) |*timeout| timeout.* = default_timeout;
        if (storage.wayland_windows) |windows| {
            for (windows) |*window| window.* = .{};
        }
        return .{
            .config = config,
            .shared_memory = shared_memory,
            .shared = shared,
            .reader = .init(sockets[0], options.sop_read_buffer),
            .writer = .init(sockets[0], options.sop_write_buffer, .{ .drain = .sendmsg }),
            .frame_eventfd = frame_eventfd,
            .sop = sop.pidfd,
            .sop_pid = sop.pid,
        };
    }

    pub fn deinit(gpu: *Gpu, storage: Storage, options: DeinitOptions) void {
        if (gpu.sop_state == .timed_out) {
            const ms = gpu.timedOutMs(storage);
            switch (gpu.sop_state.timed_out) {
                .claiming => |claiming| log.warn(
                    "killing sop, which has been {f} for over {d} ms, holding up {t}",
                    .{ claiming.operating.operation, ms, claiming.request },
                ),
                .operating => |operating| log.warn(
                    "killing sop, which didn't reply within {d} ms, {f}",
                    .{ ms, operating.operation },
                ),
                .message => log.warn(
                    "killing sop, which didn't send the rest of a message within {d} " ++
                        "ms, {f}",
                    .{ ms, gpu.shared.status.operation.load(.monotonic) },
                ),
            }
            gpu.killSop();
            linux.close(.socket, gpu.reader.fd);
            gpu.awaitSopExit();
            return gpu.closeAll(storage);
        }
        const pending: ?[]const u8 = switch (gpu.deviceState()) {
            .creating => "createDevice",
            .destroying => "destroyDevice",
            .unloaded, .no_device, .created => null,
        };
        if (pending) |call| {
            if (gpu.timedOut() != null) {
                gpu.logDriverStep(call);
                return gpu.killStuckSop(storage, .{ .close_socket = true });
            }
        } else gpu.shared.status.driver_step.store(.none, .monotonic);
        // sop destroys its device and exits when the app hangs up, after the
        // driver call of a pending request returns
        linux.close(.socket, gpu.reader.fd);
        if (!gpu.awaitSopDestroyDevice(options.timeout)) {
            gpu.logDriverStep(pending orelse "deinit");
            return gpu.killStuckSop(storage, .{ .close_socket = false });
        }
        const exit = gpu.sopExit();
        if (exit != .code or exit.code != 0) {
            log.warn("{f} at Gpu.deinit; sop's log says why", .{exit});
        }
        switch (linux.waitid(gpu.sop, .reap)) {
            .exit => {},
            .errno => |e| waitidFailed(e),
        }
        gpu.closeAll(storage);
    }

    fn logDriverStep(gpu: *const Gpu, stuck_in: []const u8) void {
        log.warn("killing sop, stuck in {s} at the driver step {t}", .{
            stuck_in,
            gpu.shared.status.driver_step.load(.monotonic),
        });
    }

    /// The socket stays open until sop is killed, so that sop, if it gets
    /// free, doesn't start destroying its device while it prints its stack.
    fn killStuckSop(gpu: *Gpu, storage: Storage, options: struct { close_socket: bool }) void {
        gpu.awaitSopStack();
        gpu.killSop();
        if (options.close_socket) linux.close(.socket, gpu.reader.fd);
        gpu.awaitSopExit();
        gpu.closeAll(storage);
    }

    /// Whether sop exited within timeout of the app hanging up.
    fn awaitSopDestroyDevice(gpu: *const Gpu, timeout: Timeout) bool {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.sop, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, timeout.pollMs())) {
            .ready => |ready| {
                if (ready == 0) log.warn(
                    "sop didn't destroy its device and exit within {d} ms of Gpu.deinit",
                    .{timeout.millis},
                );
                return ready != 0;
            },
            .errno => |e| std.debug.panic("poll of sop's pidfd failed, errno {d}", .{
                @backingInt(e),
            }),
        }
    }

    /// Everything of sop's but its socket, once sop exited or vow left it.
    fn closeAll(gpu: *Gpu, storage: Storage) void {
        linux.close(.eventfd, gpu.frame_eventfd);
        linux.close(.pidfd, gpu.sop);
        for (storage.image_memfds) |*memfd| {
            linux.close(.memfd, memfd.fd);
            if (memfd.mapped) |mapped| linux.munmap(mapped);
        }
        for (storage.images) |*image| if (image.*) |*created| switch (created.pixels) {
            .memfd => {},
            .dma_buf => |mapped| linux.munmap(mapped),
        };
        if (storage.wayland_windows) |windows| {
            for (windows, storage.window_memfds) |*window, memfd| {
                linux.close(.memfd, memfd);
                window.setBuffers(.none);
            }
        }
        switch (gpu.deviceState()) {
            .unloaded, .no_device, .creating, .destroying => {},
            .created => gpu.state.created.unmap(),
        }
        linux.munmap(gpu.shared_memory);
    }

    pub const stack_wait_ms = 2000;
    pub const exit_wait_ms = 2000;

    /// A thread stuck in the kernel can keep sop from exiting even after
    /// SIGKILL, so vow waits up to exit_wait_ms and then leaves it.
    fn awaitSopExit(gpu: *const Gpu) void {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.sop, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, exit_wait_ms)) {
            .ready => |ready| if (ready == 0) {
                log.warn(
                    "sop didn't exit within {d} ms of SIGKILL, so vow leaves it; the " ++
                        "kernel shows this of it:",
                    .{exit_wait_ms},
                );
                stuck_sop.logThreads(gpu.sop_pid);
                return;
            },
            .errno => |e| std.debug.panic("poll of sop's pidfd failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        switch (linux.waitid(gpu.sop, .reap)) {
            .exit => {},
            .errno => |e| waitidFailed(e),
        }
    }

    /// Asks sop to print its stack and exit, and waits up to stack_wait_ms for
    /// it to. A thread stuck in the kernel runs no signal handler, so if sop is
    /// still there, it logs what the kernel shows of sop instead.
    fn awaitSopStack(gpu: *const Gpu) void {
        switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(
            gpu.sop,
            proto.stack_signal,
            null,
            0,
        ))) {
            .SUCCESS => {},
            .SRCH => return,
            else => |e| std.debug.panic(
                "pidfd_send_signal failed, errno {d}",
                .{@backingInt(e)},
            ),
        }
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.sop, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, stack_wait_ms)) {
            .ready => |ready| if (ready == 0) {
                log.warn(
                    "sop didn't print its stack within {d} ms, and the kernel shows " ++
                        "this of it:",
                    .{stack_wait_ms},
                );
                stuck_sop.logStuckSop(gpu.sop_pid);
            },
            .errno => |e| std.debug.panic(
                "poll of sop's pidfd failed, errno {d}",
                .{@backingInt(e)},
            ),
        }
    }

    fn killSop(gpu: *const Gpu) void {
        switch (std.os.linux.errno(
            std.os.linux.pidfd_send_signal(gpu.sop, .KILL, null, 0),
        )) {
            .SUCCESS => {},
            // it exited already
            .SRCH => {},
            else => |e| std.debug.panic(
                "pidfd_send_signal failed, errno {d}",
                .{@backingInt(e)},
            ),
        }
    }

    pub fn fd(gpu: *const Gpu) std.os.linux.fd_t {
        return gpu.reader.fd;
    }

    pub fn dispatch(
        gpu: *Gpu,
        storage: Storage,
        err: *DispatchError,
        options: ReadOptions,
    ) error{DispatchError}!void {
        gpu.setReceiveTimeout(options.timeout);
        // sop's late reply would read as an event
        if (gpu.sop_state == .timed_out) {
            assertApiMisuse("dispatch after sop timed out", .{});
        }
        // they'd read as events
        if (gpu.devices_unread != 0) assertApiMisuse(
            "dispatch with {d} of allocDeviceList's devices unread",
            .{gpu.devices_unread},
        );
        // the app's poll saw the fd readable, but a call since can have read what
        // sop sent
        if (gpu.reader.interface.bufferedLen() == 0 and !gpu.socketReadable()) return;
        if (gpu.pendingRequest()) |pending| switch (pending) {
            .create_device => {
                const result = gpu.finishCreateDevice(storage) catch |e| {
                    gpu.state = .{ .no_device = null };
                    return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
                };
                gpu.state = switch (result) {
                    .created => |device| .{ .created = device },
                    .failed => |failed| .{ .no_device = failed },
                };
                return;
            },
            // keeps the failure of a create whose device sop destroyed
            .destroy_device => return gpu.finishDestroyDevice(storage) catch |e| {
                gpu.state = .{ .no_device = null };
                return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
            },
        };
        gpu.reader.interface.fillMore() catch |e| {
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
        gpu.takeBufferedMessages(storage);
    }

    pub fn nextTimeoutMs(gpu: *const Gpu) ?u31 {
        const deadline_ns = gpu.pendingDeadlineNs() orelse return null;
        const now_ns = monotonicNs();
        if (now_ns >= deadline_ns) return 0;
        return std.math.cast(
            u31,
            std.math.divCeil(
                u64,
                deadline_ns - now_ns,
                std.time.ns_per_ms,
            ) catch unreachable,
        ) orelse std.math.maxInt(u31);
    }

    pub fn timedOut(gpu: *const Gpu) ?Pending {
        const deadline_ns = gpu.pendingDeadlineNs() orelse return null;
        if (monotonicNs() < deadline_ns) return null;
        return switch (gpu.deviceState()) {
            .creating => .create_device,
            .destroying => .destroy_device,
            .unloaded, .no_device, .created => unreachable,
        };
    }

    pub fn extendTimeout(gpu: *Gpu, timeout: Timeout) void {
        switch (gpu.deviceState()) {
            .creating, .destroying => {},
            .unloaded, .no_device, .created => {
                assertApiMisuse("extendTimeout with nothing pending", .{});
            },
        }
        gpu.request_timeout = switch (timeout) {
            .millis => |ms| blk: {
                const since_ns = gpu.sop_state.operating.since_ns;
                const elapsed_ms = (monotonicNs() - since_ns) / std.time.ns_per_ms;
                break :blk .{ .millis = std.math.cast(u32, elapsed_ms + ms) orelse
                    std.math.maxInt(u32) };
            },
            .infinite => .infinite,
        };
    }

    /// When the pending create_device or destroy_device times out, in
    /// CLOCK_MONOTONIC nanoseconds, or null if nothing can time out.
    fn pendingDeadlineNs(gpu: *const Gpu) ?u64 {
        switch (gpu.deviceState()) {
            .creating, .destroying => {},
            .unloaded, .no_device, .created => return null,
        }
        return gpu.request_timeout.deadlineNs(gpu.sop_state.operating.since_ns);
    }

    /// Reads up to the reply to the last request, after its ack if that's still
    /// to come, keeping the events before them.
    fn awaitReply(gpu: *Gpu, storage: Storage) error{ ReadFailed, EndOfStream, SopTimedOut }!void {
        var fds: [1]std.os.linux.fd_t = undefined;
        if (try gpu.awaitReplyWithFds(storage, &fds) != 0) {
            std.debug.panic("sop sent fds with a reply", .{});
        }
    }

    /// Takes the events the reader has whole, after a reply or with none
    /// expected. One cut short has the rest still in the socket, so polling
    /// fd sees it.
    fn takeBufferedMessages(gpu: *Gpu, storage: Storage) void {
        while (gpu.reader.interface.bufferedLen() != 0) {
            const buffered = gpu.reader.interface.buffered();
            const header = parseHeader(buffered[0]);
            switch (header.kind) {
                .ack, .reply, .released, .returned => {
                    std.debug.panic("sop sent {f} with vow waiting for nothing", .{header});
                },
                .frame_failed, .image_drawn => {
                    if (buffered.len < proto.event_size) return;
                    takeEvent(storage, header, buffered[1..proto.event_size]);
                    gpu.reader.interface.toss(proto.event_size);
                },
            }
        }
    }

    fn takeEvent(
        storage: Storage,
        header: proto.Header,
        bytes: *const [proto.event_size - 1]u8,
    ) void {
        switch (header.kind) {
            .frame_failed => frameFailed(storage, .parse(bytes)),
            .image_drawn => imageDrawnEvent(storage, .parse(bytes)),
            .ack, .reply, .released, .returned => std.debug.panic(
                "sop sent {f} in place of an event",
                .{header},
            ),
        }
    }

    fn imageDrawnEvent(storage: Storage, drawn: proto.ImageDrawn) void {
        if (drawn.image >= storage.images.len) std.debug.panic(
            "sop sent a drawn image {d}, but the configuration has {d}",
            .{ drawn.image, storage.images.len },
        );
        const image = if (storage.images[drawn.image]) |*image| image else std.debug.panic(
            "sop sent a drawn image {d}, which isn't created",
            .{drawn.image},
        );
        if (image.draw != .drawing) std.debug.panic(
            "sop sent a drawn image {d}, which isn't drawing",
            .{drawn.image},
        );
        image.draw = switch (drawn.result) {
            .success => .drawn,
            .err => |failed| .{ .failed = failed },
        };
    }

    fn frameFailed(storage: Storage, failed: proto.FrameFailed) void {
        if (failed.window >= storage.windows.len) std.debug.panic(
            "sop sent a failed frame for window {d}, but the configuration has {d}",
            .{ failed.window, storage.windows.len },
        );
        const window = if (storage.windows[failed.window]) |*window|
            window
        else
            std.debug.panic(
                "sop sent a failed frame for window {d}, which isn't attached",
                .{failed.window},
            );
        const slot = &window.frame;
        if (slot.* != .in_flight) std.debug.panic(
            "sop sent a failed frame for window {d}, which has none in flight",
            .{failed.window},
        );
        slot.* = .{ .failed = failed.err };
    }

    pub fn loadVulkan(
        gpu: *Gpu,
        storage: Storage,
        err: *LoadVulkanError,
        options: RequestOptions,
    ) error{LoadVulkanError}!void {
        switch (gpu.deviceState()) {
            .unloaded => {},
            .no_device, .creating, .destroying, .created => {
                assertApiMisuse("loadVulkan with Vulkan loaded", .{});
            },
        }
        gpu.send(storage, .load_vulkan, &.{}, options.timeout) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.awaitReply(storage) catch |e| return err.set(gpu.socketFailure(storage, e));
        const reply = proto.LoadVulkanReply.read(&gpu.reader.interface) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        switch (reply) {
            .success => gpu.state = .{ .no_device = null },
            .err => |failed| {
                err.* = failed;
                return error.LoadVulkanError;
            },
        }
    }

    pub fn allocDeviceList(
        gpu: *Gpu,
        storage: Storage,
        err: *AllocDeviceListError,
        options: RequestOptions,
    ) error{AllocDeviceListError}!u32 {
        switch (gpu.deviceState()) {
            .no_device, .created => {},
            .unloaded, .creating, .destroying => gpu.assertStateMisuse("allocDeviceList"),
        }
        gpu.send(storage, .alloc_device_list, &.{}, options.timeout) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.awaitReply(storage) catch |e| return err.set(gpu.socketFailure(storage, e));
        const reply = proto.AllocDeviceListReply.read(&gpu.reader.interface) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        switch (reply) {
            .success => |count| {
                // the devices follow the reply
                gpu.devices_unread = count;
                if (count == 0) gpu.takeBufferedMessages(storage);
                return count;
            },
            .err => |failed| {
                gpu.takeBufferedMessages(storage);
                err.* = failed;
                return error.AllocDeviceListError;
            },
        }
    }

    pub fn deallocDeviceList(
        gpu: *Gpu,
        storage: Storage,
        err: *DeallocDeviceListError,
        options: SendOptions,
    ) error{DeallocDeviceListError}!void {
        switch (gpu.deviceState()) {
            .no_device, .created => {},
            .unloaded, .creating, .destroying => gpu.assertStateMisuse("deallocDeviceList"),
        }
        gpu.send(storage, .dealloc_device_list, &.{}, options.timeout) catch |e|
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
    }

    pub fn readDevice(
        gpu: *Gpu,
        storage: Storage,
        err: *ReadDeviceError,
        options: ReadOptions,
    ) error{ReadDeviceError}!Device {
        gpu.setReceiveTimeout(options.timeout);
        switch (gpu.deviceState()) {
            .no_device, .created => {},
            .unloaded, .creating, .destroying => gpu.assertStateMisuse("readDevice"),
        }
        if (gpu.devices_unread == 0) {
            assertApiMisuse("readDevice with every device read", .{});
        }
        const device = gpu.receive(Device) catch |e|
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        gpu.devices_unread -= 1;
        if (gpu.devices_unread == 0) gpu.takeBufferedMessages(storage);
        return device;
    }

    pub fn createDevice(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateDeviceError,
        index: u32,
        dmabuf_modifiers: []const u64,
        options: CreateDeviceOptions,
    ) error{CreateDeviceError}!void {
        switch (gpu.deviceState()) {
            .no_device => {},
            .unloaded,
            .creating,
            .destroying,
            .created,
            => gpu.assertStateMisuse("createDevice"),
        }
        try gpu.startCreateDevice(storage, err, index, dmabuf_modifiers, options);
        if (!gpu.awaitPendingReply()) {
            return err.set(&gpu.config.names, gpu.deviceTimeoutMessage(options.timeout));
        }
        const result = gpu.finishCreateDevice(storage) catch |e| {
            gpu.state = .{ .no_device = null };
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
        switch (result) {
            .created => |device| gpu.state = .{ .created = device },
            .failed => |failed| {
                gpu.state = .{ .no_device = failed };
                if (gpu.pendingRequest() == .destroy_device) {
                    if (!gpu.awaitPendingReply()) {
                        return err.set(
                            &gpu.config.names,
                            gpu.deviceTimeoutMessage(options.timeout),
                        );
                    }
                    gpu.finishDestroyDevice(storage) catch |e| {
                        gpu.state = .{ .no_device = null };
                        return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
                    };
                }
                gpu.state = .{ .no_device = null };
                return err.set(&gpu.config.names, failed.message);
            },
        }
    }

    pub fn startCreateDevice(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateDeviceError,
        index: u32,
        dmabuf_modifiers: []const u64,
        options: CreateDeviceOptions,
    ) error{CreateDeviceError}!void {
        switch (gpu.deviceState()) {
            .no_device => {},
            .unloaded, .creating, .destroying, .created => {
                gpu.assertStateMisuse("startCreateDevice");
            },
        }
        const modifier_count = std.math.cast(u16, dmabuf_modifiers.len) orelse
            assertApiMisuse(
                "{d} dma-buf modifiers, vow takes at most {d}",
                .{ dmabuf_modifiers.len, std.math.maxInt(u16) },
            );
        gpu.send(
            storage,
            .{ .create_device = .{
                .index = index,
                .modifier_count = modifier_count,
                .explicit_sync = @intFromBool(options.explicit_sync),
            } },
            std.mem.sliceAsBytes(dmabuf_modifiers),
            options.timeout,
        ) catch |e| return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        gpu.awaitAck(storage) catch |e| return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
    }

    pub fn createdDevice(gpu: *Gpu, err: *CreateDeviceError) error{CreateDeviceError}!bool {
        switch (gpu.deviceState()) {
            .unloaded, .destroying => {
                assertApiMisuse("createdDevice with no startCreateDevice", .{});
            },
            .no_device => {
                const failed = gpu.state.no_device orelse
                    assertApiMisuse("createdDevice with no startCreateDevice", .{});
                gpu.state = .{ .no_device = null };
                return err.set(&gpu.config.names, failed.message);
            },
            .creating => return false,
            .created => return true,
        }
    }

    /// Reads create_device's second reply. If vow can't map the device's
    /// buffers, it has sop destroy the device, leaving destroy_device pending.
    fn finishCreateDevice(
        gpu: *Gpu,
        storage: Storage,
    ) error{ ReadFailed, WriteFailed, EndOfStream, SopTimedOut }!DeviceResult {
        var fds: [1]std.os.linux.fd_t = undefined;
        const fds_count = try gpu.awaitReplyWithFds(storage, &fds);
        const reply = try proto.CreateDeviceReply.read(&gpu.reader.interface);
        gpu.takeBufferedMessages(storage);
        const expected_fds: usize = switch (reply) {
            .success => |*created| switch (created.host_memory) {
                .memfd => 0,
                .dma_buf => @intFromBool(gpu.config.view.layout.buffer_memory_size != 0),
            },
            .err => 0,
        };
        if (fds_count != expected_fds) std.debug.panic(
            "sop sent {d} fds with a device's reply, not {d}",
            .{ fds_count, expected_fds },
        );
        switch (reply) {
            .success => |*created| {
                var buffer_mapping: CreatedDevice.BufferMapping = &.{};
                if (fds_count != 0) {
                    defer linux.close(.flush_unreachable, fds[0]);
                    buffer_mapping = switch (linux.mmap(
                        .shared_rw,
                        fds[0],
                        gpu.config.view.layout.buffer_memory_size,
                    )) {
                        .mapped => |mapped| mapped,
                        .errno => |e| {
                            try gpu.send(storage, .destroy_device, &.{}, gpu.request_timeout);
                            try gpu.awaitAck(storage);
                            return .{ .failed = .init(.{ .mmap_dma_buf = .{
                                .memory = .buffers,
                                .errno = @backingInt(e),
                            } }) };
                        },
                    };
                }
                return .{ .created = .{
                    .host_memory = switch (created.host_memory) {
                        .memfd => .memfd,
                        .dma_buf => .{ .dma_buf = buffer_mapping },
                    },
                    .buffer_address = created.buffer_address,
                    .dmabuf_window_images = created.dmabuf,
                    .explicit_sync = created.explicit_sync,
                } };
            },
            .err => |failed| return .{ .failed = failed },
        }
    }

    pub fn destroyDevice(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyDeviceError,
        options: DestroyDeviceOptions,
    ) error{DestroyDeviceError}!void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("destroyDevice"),
        }
        try gpu.startDestroyDevice(storage, err, options);
        if (!gpu.awaitPendingReply()) {
            err.* = .{
                .kind = .timed_out,
                .message = gpu.deviceTimeoutMessage(options.timeout),
                .names = &gpu.config.names,
            };
            return error.DestroyDeviceError;
        }
        gpu.finishDestroyDevice(storage) catch |e| {
            gpu.state = .{ .no_device = null };
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
        gpu.state = .{ .no_device = null };
    }

    pub fn startDestroyDevice(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyDeviceError,
        options: DestroyDeviceOptions,
    ) error{DestroyDeviceError}!void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded, .no_device, .creating, .destroying => {
                gpu.assertStateMisuse("startDestroyDevice");
            },
        }
        for (storage.windows, 0..) |window, index| if (window != null) assertApiMisuse(
            "destroyDevice while window {s}, which renders with it, is attached",
            .{gpu.config.window_names[index]},
        );
        for (storage.images, 0..) |image, index| if (image != null) assertApiMisuse(
            "destroyDevice while image {s}, which renders with it, is created",
            .{gpu.config.image_names[index]},
        );
        gpu.state.created.unmap();
        gpu.state = .{ .no_device = null };
        gpu.send(storage, .destroy_device, &.{}, options.timeout) catch |e| {
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
        gpu.awaitAck(storage) catch |e| {
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
    }

    pub fn destroyedDevice(gpu: *const Gpu) bool {
        return switch (gpu.deviceState()) {
            .destroying => false,
            .no_device => true,
            .unloaded, .creating, .created => {
                assertApiMisuse("destroyedDevice with no startDestroyDevice", .{});
            },
        };
    }

    /// Reads destroy_device's second reply.
    fn finishDestroyDevice(gpu: *Gpu, storage: Storage) error{
        ReadFailed,
        EndOfStream,
        SopTimedOut,
    }!void {
        try gpu.awaitReply(storage);
        gpu.takeBufferedMessages(storage);
    }

    /// Waits until sop sends what's pending, or it times out: whether sop
    /// sent it.
    fn deviceTimeoutMessage(gpu: *const Gpu, timeout: Timeout) proto.ErrorMessage {
        return .{ .timed_out = .{
            .ms = timeout.millis,
            .driver_step = gpu.shared.status.driver_step.load(.monotonic),
        } };
    }

    /// Whether sop sent something, or its end closed.
    fn socketReadable(gpu: *const Gpu) bool {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.reader.fd, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        return switch (linux.poll(&fds, 0)) {
            .ready => |ready| ready != 0,
            .errno => |e| std.debug.panic("poll failed, errno {d}", .{@backingInt(e)}),
        };
    }

    fn awaitPendingReply(gpu: *const Gpu) bool {
        while (true) {
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.reader.fd, .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            switch (linux.poll(&fds, gpu.nextTimeoutMs() orelse -1)) {
                .ready => |ready| if (ready != 0) return true,
                .errno => |e| std.debug.panic("poll failed, errno {d}", .{@backingInt(e)}),
            }
            if (gpu.timedOut() != null) return false;
        }
    }

    fn attachedWindow(
        gpu: *const Gpu,
        storage: Storage,
        id: u32,
        comptime call: []const u8,
    ) *AttachedWindow {
        if (storage.windows[id]) |*window| return window;
        assertApiMisuse(
            call ++ " of window {s}, which isn't attached",
            .{gpu.config.window_names[id]},
        );
    }

    fn attachedWindowConst(
        gpu: *const Gpu,
        storage: ConstStorage,
        id: u32,
        comptime call: []const u8,
    ) *const AttachedWindow {
        if (storage.windows[id]) |*window| return window;
        assertApiMisuse(
            call ++ " of window {s}, which isn't attached",
            .{gpu.config.window_names[id]},
        );
    }

    /// For a call made in a state it isn't valid in.
    fn assertStateMisuse(gpu: *const Gpu, comptime call: []const u8) noreturn {
        switch (gpu.deviceState()) {
            .unloaded => assertApiMisuse(call ++ " before loadVulkan", .{}),
            .no_device => assertApiMisuse(call ++ " with no device", .{}),
            .creating => assertApiMisuse(
                call ++ " while the driver creates the device",
                .{},
            ),
            .created => assertApiMisuse(call ++ " with a device created", .{}),
            .destroying => assertApiMisuse(call ++ " while the device is destroyed", .{}),
        }
    }

    /// Claims sop for the request, then sends it. The body is what follows the
    /// request, for the ones proto says have one. sop can take timeout on
    /// it, from the ack, or from the send without one.
    fn send(
        gpu: *Gpu,
        storage: Storage,
        request: proto.Request,
        body: []const u8,
        timeout: Timeout,
    ) error{ WriteFailed, ReadFailed, EndOfStream, SopTimedOut }!void {
        // they'd read as the request's ack
        if (gpu.devices_unread != 0) assertApiMisuse(
            "the request {t} with {d} of allocDeviceList's devices unread",
            .{ request, gpu.devices_unread },
        );
        const serving: ?proto.RequestTag = switch (gpu.sop_state) {
            .idle => null,
            .serving => |last| last,
            .timed_out => assertApiMisuse(
                "the request {t} after sop timed out",
                .{request},
            ),
            // Shared.owner can still have sop in what it was doing
            .exited => return error.EndOfStream,
            .claiming, .waiting_for_ack, .operating => std.debug.panic(
                "vow sent {t} with sop {any}",
                .{ request, gpu.sop_state },
            ),
        };
        try gpu.claimSop(storage, request, serving, timeout);
        // the claim waits for the last request with its timeout
        gpu.request_timeout = timeout;
        try request.write(&gpu.writer.interface);
        try gpu.writer.interface.writeAll(body);
        try gpu.writer.interface.flush();
        gpu.sop_state = if (proto.Request.replies(request))
            .{ .waiting_for_ack = request }
        else
            .{ .serving = request };
    }

    /// Moves Shared.owner from idle to request, once sop returns to its main
    /// loop from what it's doing.
    fn claimSop(
        gpu: *Gpu,
        storage: Storage,
        request: proto.RequestTag,
        serving: ?proto.RequestTag,
        timeout: Timeout,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }!void {
        const owner = &gpu.shared.status.owner;
        while (true) switch (owner.load(.acquire)) {
            .idle => {
                if (owner.cmpxchgStrong(.idle, .request, .acq_rel, .acquire) == null) {
                    return;
                }
            },
            // sop sends returned once it sees the wanted mark, even if it sets
            // idle before vow loads the owner again
            inline .operating, .request => |from| if (owner.cmpxchgStrong(
                from,
                if (from == .operating)
                    .operating_return_wanted
                else
                    .request_return_wanted,
                .acq_rel,
                .acquire,
            ) == null) {
                gpu.sop_state = .{ .claiming = .{
                    .request = request,
                    .operating = gpu.sopOperating(),
                    .since_ns = monotonicNs(),
                    .timeout = timeout,
                } };
                const wanted: Wanted = if (from == .operating) .returned else .{
                    .header = .ofRequest(.released, serving orelse std.debug.panic(
                        "sop serves a request with vow serving none",
                        .{},
                    )),
                };
                var fds: [1]std.os.linux.fd_t = undefined;
                if (try gpu.awaitHeader(storage, &fds, wanted) != 0) {
                    std.debug.panic("sop sent fds with {f}", .{wanted});
                }
                gpu.sop_state = .idle;
            },
            .operating_return_wanted, .request_return_wanted, _ => |wanted| std.debug.panic(
                "sop's owner is {f} with vow waiting for nothing",
                .{wanted},
            ),
        };
    }

    fn sopOperating(gpu: *const Gpu) Operating {
        const operation = gpu.shared.status.operation.load(.acquire);
        return .{
            .operation = operation,
            .since_ns = gpu.shared.status.operation_since_ns.load(.monotonic),
        };
    }

    /// The timeout of the call that started operation, or for what no call
    /// started, waiting's: the timeout of the call waiting for sop.
    fn operationTimeout(
        gpu: *const Gpu,
        storage: Storage,
        operation: proto.Operation,
        waiting: Timeout,
    ) Timeout {
        const index = operation.index;
        return switch (operation.kind) {
            // sop is about to take a request vow sent, timed from when vow started
            // waiting
            .idle, .start => waiting,
            .request => if (std.enums.fromInt(proto.RequestTag, index) == null)
                std.debug.panic("sop is in unknown request {d}", .{index})
            else
                gpu.request_timeout,
            .take_frame, .draw_pending_frame, .finish_frame => {
                if (operation.index >= storage.windows.len) std.debug.panic(
                    "sop is {f}, but the configuration has {d}",
                    .{ operation, storage.windows.len },
                );
                const window = storage.windows[operation.index] orelse std.debug.panic(
                    "sop is {f}, which isn't attached",
                    .{operation},
                );
                return window.frame_timeout;
            },
            .free_retired_window => {
                return indexedTimeout(storage.window_retire_timeouts, operation);
            },
            .finish_image_draw => indexedTimeout(storage.draw_timeouts, operation),
            .free_retired_image => {
                return indexedTimeout(storage.image_retire_timeouts, operation);
            },
            // the display server's
            .display_messages => waiting,
            // before sop knows which windows' submits it's for
            .read_frame_eventfd => waiting,
            // likewise
            .read_release_eventfd => waiting,
            .hang_up => std.debug.panic(
                "sop is destroying its device with vow claiming it",
                .{},
            ),
        };
    }

    fn indexedTimeout(timeouts: []const Timeout, operation: proto.Operation) Timeout {
        if (operation.index >= timeouts.len) {
            std.debug.panic(
                "sop is {f}, but the configuration has {d}",
                .{ operation, timeouts.len },
            );
        }
        return timeouts[operation.index];
    }

    /// Polls sop's socket until it's readable, or until what vow waits for sop
    /// to finish times out.
    fn awaitReadable(gpu: *Gpu, storage: Storage) error{SopTimedOut}!void {
        while (true) {
            const operating: ?struct { Operating, Timeout } = switch (gpu.sop_state) {
                // sop's end of the socket is closed, which reads at once
                .idle, .serving, .waiting_for_ack, .exited => null,
                .claiming => |claiming| .{ switch (claiming.operating.operation.kind) {
                    .idle => .{
                        .operation = claiming.operating.operation,
                        .since_ns = claiming.since_ns,
                    },
                    else => claiming.operating,
                }, claiming.timeout },
                .operating => |operating| .{ operating, gpu.request_timeout },
                .timed_out => unreachable,
            };
            const deadline_ns = if (operating) |o| gpu.operationTimeout(
                storage,
                o[0].operation,
                o[1],
            ).deadlineNs(o[0].since_ns) else null;
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.reader.fd, .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            const poll_ms: i32 = if (deadline_ns) |deadline| blk: {
                const now_ns = monotonicNs();
                if (now_ns >= deadline) break :blk 0;
                break :blk std.math.cast(i32, std.math.divCeil(
                    u64,
                    deadline - now_ns,
                    std.time.ns_per_ms,
                ) catch unreachable) orelse std.math.maxInt(i32);
            } else -1;
            switch (linux.poll(&fds, poll_ms)) {
                .ready => |ready| if (ready != 0) return,
                .errno => |e| std.debug.panic("poll failed, errno {d}", .{@backingInt(e)}),
            }
            if (monotonicNs() < deadline_ns.?) continue;
            switch (gpu.sop_state) {
                .idle, .serving, .waiting_for_ack, .timed_out, .exited => unreachable,
                .operating => |o| gpu.timeOut(.{ .operating = o }),
                // sop can go from one operation to the next before it returns
                .claiming => |*claiming| {
                    const now = gpu.sopOperating();
                    // sop stores the time before the operation, so an earlier
                    // load can pair the last operation with the next one's time
                    if (now.since_ns != claiming.operating.since_ns or
                        now.operation != claiming.operating.operation)
                    {
                        claiming.operating = now;
                        continue;
                    }
                    gpu.timeOut(.{ .claiming = claiming.* });
                },
            }
            return error.SopTimedOut;
        }
    }

    fn receive(gpu: *Gpu, comptime T: type) error{ ReadFailed, EndOfStream }!T {
        var value: T = undefined;
        try gpu.reader.interface.readSliceAll(std.mem.asBytes(&value));
        return value;
    }

    /// Whether e is a timeout, or sop's end of the socket closing, which happens
    /// only when sop exits, and how.
    fn socketFailure(
        gpu: *Gpu,
        storage: Storage,
        e: error{ ReadFailed, WriteFailed, EndOfStream, SopTimedOut },
    ) proto.ErrorMessage {
        switch (e) {
            error.EndOfStream => {},
            error.SopTimedOut => return gpu.timeOutMessage(storage),
            error.ReadFailed => switch (gpu.reader.errno) {
                // with what the app sent still unread
                .CONNRESET => {},
                // SO_RCVTIMEO, in the rest of a message
                .AGAIN => {
                    gpu.timeOut(switch (gpu.sop_state) {
                        .operating => |operating| .{ .operating = operating },
                        .idle, .serving => .message,
                        .claiming, .waiting_for_ack, .timed_out, .exited => unreachable,
                    });
                    return gpu.timeOutMessage(storage);
                },
                else => |errno| std.debug.panic(
                    "read from sop failed, errno {d}",
                    .{errno},
                ),
            },
            error.WriteFailed => switch (gpu.writer.errno) {
                .PIPE, .CONNRESET => {},
                else => |errno| std.debug.panic("send to sop failed, errno {d}", .{errno}),
            },
        }
        gpu.sop_state = .exited;
        return .{ .sop_exited = gpu.sopExit() };
    }

    /// Has sop log its stack right away, while it's still where it's stuck,
    /// and whether or not the app calls deinit.
    fn timeOut(gpu: *Gpu, timed_out: @FieldType(SopState, "timed_out")) void {
        gpu.sop_state = .{ .timed_out = timed_out };
        gpu.awaitSopStack();
    }

    fn timeOutMessage(gpu: *const Gpu, storage: Storage) proto.ErrorMessage {
        const ms = gpu.timedOutMs(storage);
        return .{ .sop_timed_out = switch (gpu.sop_state.timed_out) {
            .claiming => |claiming| .{
                .operation = claiming.operating.operation,
                .ms = ms,
                .wait = .return_for_request,
            },
            .operating => |operating| .{
                .operation = operating.operation,
                .ms = ms,
                .wait = .reply,
            },
            .message => .{
                .operation = gpu.shared.status.operation.load(.monotonic),
                .ms = ms,
                .wait = .rest_of_message,
            },
        } };
    }

    /// The timeout that ran out.
    fn timedOutMs(gpu: *const Gpu, storage: Storage) u32 {
        return switch (gpu.sop_state.timed_out) {
            .claiming => |claiming| gpu.operationTimeout(
                storage,
                claiming.operating.operation,
                claiming.timeout,
            ).millis,
            .operating => |operating| gpu.operationTimeout(
                storage,
                operating.operation,
                gpu.request_timeout,
            ).millis,
            .message => gpu.receive_timeout.millis,
        };
    }

    fn setReceiveTimeout(gpu: *Gpu, timeout: Timeout) void {
        if (std.meta.eql(timeout, gpu.receive_timeout)) return;
        // a zero timeval is none, so 0 ms takes 1 µs
        const timeval: std.os.linux.timeval = switch (timeout) {
            .millis => |ms| .{
                .sec = ms / 1000,
                .usec = if (ms == 0) 1 else (ms % 1000) * 1000,
            },
            .infinite => .{ .sec = 0, .usec = 0 },
        };
        switch (std.os.linux.errno(std.os.linux.setsockopt(
            gpu.reader.fd,
            std.os.linux.SOL.SOCKET,
            std.os.linux.SO.RCVTIMEO,
            std.mem.asBytes(&timeval),
            @sizeOf(std.os.linux.timeval),
        ))) {
            .SUCCESS => {},
            else => |e| std.debug.panic("setsockopt of sop's socket failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        gpu.receive_timeout = timeout;
    }

    /// Waits for sop to exit, and returns how. deinit reaps it.
    fn sopExit(gpu: *const Gpu) SopExit {
        return switch (linux.waitid(gpu.sop, .keep)) {
            .exit => |exit| switch (exit) {
                .exited => |code| .{ .code = code },
                .killed => |signal| .{ .signal = @backingInt(signal) },
                .dumped => |signal| .{ .signal_core_dumped = @backingInt(signal) },
            },
            .errno => |e| waitidFailed(e),
        };
    }

    fn waitidFailed(e: std.os.linux.E) noreturn {
        if (e == .CHILD) assertApiMisuse(
            "waitid sop failed with ECHILD: something else in the app reaped sop, " ++
                "such as a waitpid(-1), or SIGCHLD set to SIG_IGN",
            .{},
        );
        std.debug.panic("waitid sop failed, errno {d}", .{e});
    }

    pub fn attachWindow(
        gpu: *Gpu,
        storage: Storage,
        err: *AttachWindowError,
        id: u32,
        window: Window,
        options: RequestOptions,
    ) error{AttachWindowError}!void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("attachWindow"),
        }
        if (storage.windows[id] != null) assertApiMisuse(
            "attachWindow of window {s}, which is attached",
            .{gpu.config.window_names[id]},
        );
        if (window.width == 0 or window.height == 0) assertApiMisuse(
            "attachWindow of window {s} at {d}x{d}, with no pixels",
            .{ gpu.config.window_names[id], window.width, window.height },
        );
        if (!proto.framesFit(window.width, window.height, proto.window_buffer_count)) {
            return err.set(.{ .too_large = .{
                .width = window.width,
                .height = window.height,
                .frame_count = proto.window_buffer_count,
            } });
        }
        {
            var message: proto.ErrorMessage = undefined;
            gpu.newImages(storage, id, window.width, window.height, &message) catch
                return err.set(message);
        }
        gpu.send(storage, .{ .attach_window = .{
            .index = id,
            .handle = switch (window.handle) {
                inline else => |handle| handle,
            },
            .width = window.width,
            .height = window.height,
        } }, &.{}, options.timeout) catch |e| return err.set(gpu.socketFailure(storage, e));
        gpu.awaitReply(storage) catch |e| return err.set(gpu.socketFailure(storage, e));
        const reply = proto.AttachWindowReply.read(&gpu.reader.interface) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        switch (reply) {
            .success => |path| {
                storage.windows[id] = .{ .presenting = path };
            },
            .err => |failed| {
                if (storage.wayland_windows) |windows| {
                    windows[id].setBuffers(.none);
                }
                err.* = failed;
                return error.AttachWindowError;
            },
        }
    }

    pub const DetachOptions = struct {
        /// X11 only: display reported the window destroyed. sop drops the frame in
        /// flight, because display never reports it shown.
        destroyed: bool = false,
        /// As RequestOptions's.
        timeout: Timeout = default_timeout,
    };

    pub fn detachWindow(
        gpu: *Gpu,
        storage: Storage,
        err: *DetachWindowError,
        id: u32,
        options: DetachOptions,
    ) error{DetachWindowError}!void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("detachWindow"),
        }
        const attached = gpu.attachedWindow(storage, id, "detachWindow");
        if (options.destroyed and storage.wayland_windows != null) assertApiMisuse(
            "detachWindow of window {s} as destroyed, on Wayland",
            .{gpu.config.window_names[id]},
        );
        if (!options.destroyed and attached.frame == .in_flight) assertApiMisuse(
            "detachWindow of window {s} while its frame is in flight",
            .{gpu.config.window_names[id]},
        );
        const request: proto.Request = if (options.destroyed)
            .{ .detach_destroyed_window = id }
        else
            .{ .detach_window = id };
        storage.window_retire_timeouts[id] = options.timeout;
        gpu.send(storage, request, &.{}, options.timeout) catch |e| {
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
        gpu.awaitReply(storage) catch |e| {
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
        gpu.takeBufferedMessages(storage);
        storage.windows[id] = null;
        if (storage.wayland_windows) |windows| windows[id].setBuffers(.none);
    }

    pub fn resizeWindow(
        gpu: *Gpu,
        storage: Storage,
        err: *ResizeWindowError,
        id: u32,
        width: u16,
        height: u16,
        options: RequestOptions,
    ) error{ResizeWindowError}!void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("resizeWindow"),
        }
        const attached = gpu.attachedWindow(storage, id, "resizeWindow");
        if (width == 0 or height == 0) assertApiMisuse(
            "resizeWindow of window {s} to {d}x{d}, with no pixels",
            .{ gpu.config.window_names[id], width, height },
        );
        if (!proto.framesFit(width, height, proto.window_buffer_count)) {
            return err.set(.{ .too_large = .{
                .width = width,
                .height = height,
                .frame_count = proto.window_buffer_count,
            } });
        }
        {
            var message: proto.ErrorMessage = undefined;
            gpu.newImages(storage, id, width, height, &message) catch
                return err.set(message);
        }
        storage.window_retire_timeouts[id] = options.timeout;
        gpu.send(storage, .{ .resize_window = .{
            .index = id,
            .width = width,
            .height = height,
        } }, &.{}, options.timeout) catch |e| return err.set(gpu.socketFailure(storage, e));
        gpu.awaitReply(storage) catch |e| return err.set(gpu.socketFailure(storage, e));
        const reply = proto.ResizeWindowReply.read(&gpu.reader.interface) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        const slot = &attached.frame;
        switch (reply) {
            .success => switch (slot.*) {
                // sop made the window's renderer again
                .failed, .resize_failed => slot.* = .idle,
                .idle, .in_flight => {},
            },
            .err => |failed| {
                // sop dropped any frame it had pending
                slot.* = .resize_failed;
                if (storage.wayland_windows) |windows| {
                    windows[id].setBuffers(.none);
                }
                err.* = failed;
                return error.ResizeWindowError;
            },
        }
    }

    /// Wayland: lays out the window's frames at its new size, growing its
    /// memfd to hold them. It never shrinks, since the compositor maps all
    /// of it.
    fn newImages(
        gpu: *Gpu,
        storage: Storage,
        id: u32,
        width: u16,
        height: u16,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!void {
        const windows = if (storage.wayland_windows) |windows| windows else return;
        const window = &windows[id];
        window.width = width;
        window.height = height;
        window.setBuffers(.{ .new_images = .pending });
        // sop makes them
        if (gpu.state.created.dmabuf_window_images) return;
        const frame_size = proto.frameSize(width, height);
        for (&window.offsets, 0..) |*offset, index| {
            offset.* = frame_size * @as(u32, @intCast(index));
        }
        // sop's renderer has the frames' memory
        if (gpu.state.created.host_memory == .dma_buf) return;
        const size = proto.framesMemfdSize(width, height, proto.window_buffer_count);
        if (size > window.memfd_size) {
            const truncate_errno = linux.ftruncate(storage.window_memfds[id], size);
            if (truncate_errno != .SUCCESS) {
                window.setBuffers(.none);
                return message.set(.{ .ftruncate_window_memfd = .{
                    .process = .vow,
                    .size = size,
                    .errno = @backingInt(truncate_errno),
                } });
            }
            window.memfd_size = size;
        }
    }

    pub fn newWindowImages(
        gpu: *Gpu,
        storage: Storage,
        err: *NewWindowImagesError,
        id: u32,
        options: RequestOptions,
    ) error{NewWindowImagesError}!?WindowImages {
        const device = switch (gpu.deviceState()) {
            .created => &gpu.state.created,
            .unloaded, .no_device, .creating, .destroying => {
                gpu.assertStateMisuse("newWindowImages");
            },
        };
        const windows = if (storage.wayland_windows) |windows| windows else return null;
        const window = &windows[id];
        const new_images = switch (window.buffers) {
            .new_images => |*new_images| new_images,
            .none, .set => return null,
        };
        if (!device.dmabuf_window_images) {
            const memfd, const size = switch (device.host_memory) {
                .memfd => .{ storage.window_memfds[id], window.memfd_size },
                .dma_buf => .{
                    switch (new_images.*) {
                        .pending => try gpu.receiveWindowFrames(
                            storage,
                            err,
                            id,
                            window,
                            options.timeout,
                        ),
                        .frames_fd => |frames_fd| frames_fd,
                        .dmabufs => unreachable,
                    },
                    proto.framesMemfdSize(
                        window.width,
                        window.height,
                        proto.window_buffer_count,
                    ),
                },
            };
            return .{
                .width = window.width,
                .height = window.height,
                .memory = .{ .shm = .{
                    .memfd = memfd,
                    .size = size,
                    .stride = proto.frameStride(window.width),
                    .offsets = &window.offsets,
                } },
            };
        }
        switch (new_images.*) {
            .pending => try gpu.receiveWindowImages(
                storage,
                err,
                id,
                window,
                device.explicit_sync,
                options.timeout,
            ),
            .dmabufs => {},
            .frames_fd => unreachable,
        }
        const dmabufs = &new_images.dmabufs;
        return .{
            .width = window.width,
            .height = window.height,
            .memory = .{ .dmabuf = .{
                .fds = &dmabufs.fds,
                .modifiers = &dmabufs.images.modifiers,
                .offsets = &dmabufs.images.offsets,
                .strides = &dmabufs.images.strides,
                .timelines = if (dmabufs.timelines) |*timelines| timelines else &.{},
            } },
        };
    }

    fn receiveWindowImages(
        gpu: *Gpu,
        storage: Storage,
        err: *NewWindowImagesError,
        id: u32,
        window: *WaylandWindow,
        explicit_sync: bool,
        timeout: Timeout,
    ) error{NewWindowImagesError}!void {
        gpu.send(storage, .{ .window_images = id }, &.{}, timeout) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        const count = proto.window_buffer_count;
        var fds: [2 * count]std.os.linux.fd_t = undefined;
        const fds_count = gpu.awaitReplyWithFds(storage, &fds) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        const reply = proto.WindowImagesReply.read(&gpu.reader.interface) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        const expected_fds: usize = switch (reply) {
            .success => if (explicit_sync) 2 * count else count,
            .err => 0,
        };
        if (fds_count != expected_fds) std.debug.panic(
            "sop sent {d} fds with a window's images reply, not {d}",
            .{ fds_count, expected_fds },
        );
        switch (reply) {
            .success => |images| window.buffers = .{ .new_images = .{ .dmabufs = .{
                .images = images,
                .fds = fds[0..count].*,
                .timelines = if (explicit_sync) fds[count..].* else null,
            } } },
            .err => |failed| {
                err.* = failed;
                return error.NewWindowImagesError;
            },
        }
    }

    /// Wayland, with host_memory dma_buf and no dma-buf images: the fd of the
    /// dma-buf sop's renderer copies the window's frames into, kept in the
    /// window's new images.
    fn receiveWindowFrames(
        gpu: *Gpu,
        storage: Storage,
        err: *NewWindowImagesError,
        id: u32,
        window: *WaylandWindow,
        timeout: Timeout,
    ) error{NewWindowImagesError}!std.os.linux.fd_t {
        gpu.send(storage, .{ .window_frames = id }, &.{}, timeout) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        var fds: [1]std.os.linux.fd_t = undefined;
        const fds_count = gpu.awaitReplyWithFds(storage, &fds) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        const reply = proto.WindowFramesReply.read(&gpu.reader.interface) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        const expected_fds: usize = switch (reply) {
            .success => 1,
            .err => 0,
        };
        if (fds_count != expected_fds) std.debug.panic(
            "sop sent {d} fds with a window's frames reply, not {d}",
            .{ fds_count, expected_fds },
        );
        switch (reply) {
            .success => {
                window.buffers = .{ .new_images = .{ .frames_fd = fds[0] } };
                return fds[0];
            },
            .err => |failed| {
                err.* = failed;
                return error.NewWindowImagesError;
            },
        }
    }

    /// Waits for the reply to the last request, after its ack if that's still
    /// to come, taking the events that come before them, and returns how many
    /// fds came attached to its Header, in fds. Its payload is left for the
    /// reader.
    fn awaitReplyWithFds(
        gpu: *Gpu,
        storage: Storage,
        fds: []std.os.linux.fd_t,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }!usize {
        if (gpu.sop_state == .waiting_for_ack) try gpu.awaitAck(storage);
        if (gpu.sop_state != .operating) {
            std.debug.panic("vow awaits a reply with sop {t}", .{gpu.sop_state});
        }
        const request = std.enums.fromInt(
            proto.RequestTag,
            gpu.sop_state.operating.operation.index,
        ).?;
        const fds_count = try gpu.awaitHeader(
            storage,
            fds,
            .{ .header = .ofRequest(.reply, request) },
        );
        gpu.sop_state = .{ .serving = request };
        return fds_count;
    }

    /// Waits for the last request's ack, from which sop takes the request's
    /// timeout. No timeout bounds the ack: vow claimed sop in its main loop,
    /// so it acks at once.
    fn awaitAck(gpu: *Gpu, storage: Storage) error{ ReadFailed, EndOfStream, SopTimedOut }!void {
        const request = gpu.sop_state.waiting_for_ack;
        var fds: [1]std.os.linux.fd_t = undefined;
        if (try gpu.awaitHeader(storage, &fds, .{ .header = .ofRequest(.ack, request) }) != 0) {
            std.debug.panic("sop sent fds with an ack", .{});
        }
        gpu.sop_state = .{ .operating = .{
            .operation = .{ .kind = .request, .index = @backingInt(request) },
            .since_ns = monotonicNs(),
        } };
    }

    /// Waits for the wanted ack, reply, released, or returned, taking the events
    /// before it, and returns how many fds came attached to its Header, in fds.
    /// A read that reached a Header with fds through the reader would close
    /// them, so recvmsgs of their own read up to it, leaving a reply's payload
    /// for the reader.
    fn awaitHeader(
        gpu: *Gpu,
        storage: Storage,
        fds: []std.os.linux.fd_t,
        wanted: Wanted,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }!usize {
        gpu.takeBufferedMessages(storage);
        const partial = gpu.reader.interface.buffered();
        if (partial.len != 0) {
            var event: [proto.event_size]u8 = undefined;
            @memcpy(event[0..partial.len], partial);
            gpu.reader.interface.toss(partial.len);
            try gpu.recvWithoutFds(event[partial.len..]);
            takeEvent(storage, parseHeader(event[0]), event[1..]);
        }
        while (true) {
            try gpu.awaitReadable(storage);
            var header: [1]u8 = undefined;
            const fds_count = try gpu.recvAll(&header, fds);
            const got = parseHeader(header[0]);
            switch (got.kind) {
                .ack, .reply, .released, .returned => {
                    if (!wanted.matches(got)) std.debug.panic(
                        "sop sent {f} where vow waited for {f}",
                        .{ got, wanted },
                    );
                    return fds_count;
                },
                .frame_failed, .image_drawn => {
                    if (fds_count != 0) std.debug.panic("sop sent fds with an event", .{});
                    var event: [proto.event_size - 1]u8 = undefined;
                    try gpu.recvWithoutFds(&event);
                    takeEvent(storage, got, &event);
                },
            }
        }
    }

    /// Fills bytes from the socket past the reader, and returns how many
    /// fds came with them.
    fn recvAll(
        gpu: *Gpu,
        bytes: []u8,
        fds: []std.os.linux.fd_t,
    ) error{ ReadFailed, EndOfStream }!usize {
        var size: usize = 0;
        var fds_count: usize = 0;
        while (size < bytes.len) {
            const received = switch (linux.recvWithFds(
                gpu.reader.fd,
                bytes[size..],
                fds,
                0,
            )) {
                .received => |received| received,
                .errno => |e| {
                    gpu.reader.errno = e;
                    return error.ReadFailed;
                },
            };
            if (received.size == 0) return error.EndOfStream;
            if (received.fds_truncated) {
                std.debug.panic("sop sent more fds than expected", .{});
            }
            if (received.fds_count != 0) {
                if (fds_count != 0) std.debug.panic("sop sent fds twice in a message", .{});
                fds_count = received.fds_count;
            }
            size += received.size;
        }
        return fds_count;
    }

    fn recvWithoutFds(gpu: *Gpu, bytes: []u8) error{ ReadFailed, EndOfStream }!void {
        var fds: [1]std.os.linux.fd_t = undefined;
        if (try gpu.recvAll(bytes, &fds) != 0) {
            std.debug.panic("sop sent fds with a failed frame", .{});
        }
    }

    pub fn setWindowBuffers(
        gpu: *Gpu,
        storage: Storage,
        err: *SetWindowBuffersError,
        id: u32,
        buffers: WindowBuffers,
        options: SendOptions,
    ) error{SetWindowBuffersError}!void {
        const device = switch (gpu.deviceState()) {
            .created => &gpu.state.created,
            .unloaded, .no_device, .creating, .destroying => {
                gpu.assertStateMisuse("setWindowBuffers");
            },
        };
        const window = &storage.wayland_windows.?[id];
        if (window.buffers != .new_images) assertApiMisuse(
            "setWindowBuffers for window {s}, which has no new images",
            .{gpu.config.window_names[id]},
        );
        const count = proto.window_buffer_count;
        if (buffers.ids.len != count) assertApiMisuse(
            "setWindowBuffers with {d} buffers, for {d} images",
            .{ buffers.ids.len, count },
        );
        // only dma-buf images get timelines
        const explicit_sync = device.explicit_sync and device.dmabuf_window_images;
        if ((buffers.explicit_sync != null) != explicit_sync) assertApiMisuse(
            "setWindowBuffers for window {s} {s} explicit sync, but its images came {s} timelines",
            .{
                gpu.config.window_names[id],
                if (buffers.explicit_sync != null) "with" else "without",
                if (explicit_sync) "with" else "without",
            },
        );
        var sync_surface: u32 = 0;
        var timelines: [count]u32 = @splat(0);
        if (buffers.explicit_sync) |*sync| {
            if (sync.timelines.len != count) assertApiMisuse(
                "setWindowBuffers with {d} timelines, for {d} images",
                .{ sync.timelines.len, count },
            );
            sync_surface = sync.surface;
            timelines = sync.timelines[0..count].*;
        }
        window.setBuffers(.set);
        gpu.send(storage, .{ .window_buffers = .{
            .index = id,
            .buffers = buffers.ids[0..count].*,
            .syncobj_surface = sync_surface,
            .timelines = timelines,
        } }, &.{}, options.timeout) catch |e| {
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
    }

    pub fn releaseWindowBuffer(gpu: *Gpu, storage: Storage, id: u32, index: u32) void {
        const device = switch (gpu.deviceState()) {
            .created => &gpu.state.created,
            .unloaded, .no_device, .creating, .destroying => {
                gpu.assertStateMisuse("releaseWindowBuffer");
            },
        };
        if (device.explicit_sync and device.dmabuf_window_images) assertApiMisuse(
            "releaseWindowBuffer of window {s}, whose buffers' release points stand in for it",
            .{gpu.config.window_names[id]},
        );
        if (index >= proto.window_buffer_count) assertApiMisuse(
            "releaseWindowBuffer of window {s}'s buffer {d}, but windows have {d}",
            .{ gpu.config.window_names[id], index, proto.window_buffer_count },
        );
        if (storage.wayland_windows == null) {
            assertApiMisuse(
                "releaseWindowBuffer of window {s} off Wayland",
                .{gpu.config.window_names[id]},
            );
        }
        _ = gpu.attachedWindow(storage, id, "releaseWindowBuffer");
        // seq_cst, with sop's store to release_wanted then load of released:
        // one of the two sees the other's store
        const shared = &gpu.shared.window_syncs[id];
        if (isSet(shared.released[index].swap(.set, .seq_cst))) assertApiMisuse(
            "releaseWindowBuffer of window {s}'s buffer {d}, which isn't in use",
            .{ gpu.config.window_names[id], index },
        );
        if (isSet(shared.release_wanted.swap(.clear, .seq_cst))) gpu.wakeSop();
    }

    pub fn presenting(gpu: *const Gpu, storage: ConstStorage, id: u32) Presenting {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("presenting"),
        }
        return gpu.attachedWindowConst(storage, id, "presenting").presenting;
    }

    pub fn windowReady(_: *const Gpu, storage: ConstStorage, id: u32) bool {
        if (storage.windows[id] == null) return false;
        const windows = if (storage.wayland_windows) |windows| windows else return true;
        return windows[id].buffers == .set;
    }

    pub fn beginFrame(gpu: *Gpu, storage: Storage, id: u32) Frame {
        if (storage.windows[id]) |*window| if (window.frame == .in_flight) {
            assertApiMisuse(
                "beginFrame for window {s} while its last frame is in flight",
                .{gpu.config.window_names[id]},
            );
        };
        return gpu.emptyFrame(storage.frames[id], .{ .window = &storage.windows[id] });
    }

    fn emptyFrame(gpu: *Gpu, shared: proto.Frame, owner: Frame.Owner) Frame {
        shared.counts.* = .{
            .upload_count = 0,
            .pass_count = 0,
            .draw_count = 0,
            .clip_count = 0,
            .push_size = 0,
        };
        return .{ .shared = shared, .config = gpu.config, .owner = owner };
    }

    /// The bytes of the buffer memory from offset, a buffer's.
    pub fn buffer(gpu: *Gpu, offset: usize, size: usize) []u8 {
        const device = switch (gpu.deviceState()) {
            .created => &gpu.state.created,
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("buffer"),
        };
        const memory: []u8 = switch (device.host_memory) {
            .memfd => gpu.shared.buffer_memory,
            .dma_buf => |mapping| mapping,
        };
        return memory[offset..][0..size];
    }

    pub fn bufferAddress(gpu: *const Gpu, offset: usize) u64 {
        const device = switch (gpu.deviceState()) {
            .created => &gpu.state.created,
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("bufferAddress"),
        };
        return device.buffer_address + offset;
    }

    pub fn submit(gpu: *Gpu, storage: Storage, id: u32, options: SubmitOptions) void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("submit"),
        }
        const window = gpu.attachedWindow(storage, id, "submit");
        const slot = &window.frame;
        switch (slot.*) {
            .idle => {},
            .in_flight => assertApiMisuse(
                "submit for window {s} while its last frame is in flight",
                .{gpu.config.window_names[id]},
            ),
            .failed => assertApiMisuse(
                "submit for window {s} after its last frame failed, before resizeWindow",
                .{gpu.config.window_names[id]},
            ),
            .resize_failed => assertApiMisuse(
                "submit for window {s} after its resize failed, before one succeeds",
                .{gpu.config.window_names[id]},
            ),
        }
        window.frame_timeout = options.timeout;
        const sync = &gpu.shared.window_syncs[id];
        sync.rendered.store(.clear, .monotonic);
        sync.submitted.store(.set, .release);
        gpu.wakeSop();
        slot.* = .in_flight;
    }

    /// With the frame eventfd.
    fn wakeSop(gpu: *Gpu) void {
        const add_errno = linux.eventfd.add(gpu.frame_eventfd, 1);
        if (add_errno != .SUCCESS) {
            std.debug.panic("eventfd write failed, errno {d}", .{add_errno});
        }
    }

    pub fn frameRendered(gpu: *const Gpu, storage: ConstStorage, id: u32) bool {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("frameRendered"),
        }
        switch (gpu.attachedWindowConst(storage, id, "frameRendered").frame) {
            .in_flight, .resize_failed => {},
            .idle, .failed => assertApiMisuse(
                "frameRendered for window {s}, which has no frame in flight",
                .{gpu.config.window_names[id]},
            ),
        }
        return isSet(gpu.shared.window_syncs[id].rendered.load(.monotonic));
    }

    pub fn frameShown(gpu: *Gpu, storage: Storage, id: u32) void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("frameShown"),
        }
        const slot = &gpu.attachedWindow(storage, id, "frameShown").frame;
        switch (slot.*) {
            .in_flight => slot.* = .idle,
            // one sop presented before a resize failed
            .resize_failed => {},
            .idle, .failed => assertApiMisuse(
                "frameShown for window {s}, which has no frame in flight",
                .{gpu.config.window_names[id]},
            ),
        }
    }

    pub fn frameFailure(_: *const Gpu, storage: ConstStorage, id: u32) ?*const FrameError {
        const window = if (storage.windows[id]) |*window| window else return null;
        return switch (window.frame) {
            .failed => |*failed| failed,
            .idle, .in_flight, .resize_failed => null,
        };
    }

    pub fn createImage(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateImageError,
        id: u32,
        width: u16,
        height: u16,
        options: RequestOptions,
    ) error{CreateImageError}!void {
        const device = switch (gpu.deviceState()) {
            .created => &gpu.state.created,
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("createImage"),
        };
        if (storage.images[id] != null) assertApiMisuse(
            "createImage of image {s}, which is created",
            .{gpu.config.image_names[id]},
        );
        if (width == 0 or height == 0) assertApiMisuse(
            "createImage of image {s} at {d}x{d}, with no pixels",
            .{ gpu.config.image_names[id], width, height },
        );
        if (!proto.framesFit(width, height, 1)) return err.set(.{ .too_large = .{
            .width = width,
            .height = height,
            .frame_count = 1,
        } });
        const memfd = &storage.image_memfds[id];
        const size = proto.framesMemfdSize(width, height, 1);
        const mapped_size = if (memfd.mapped) |mapped| mapped.len else 0;
        // with host_memory dma_buf, sop's renderer has the pixels' memory
        if (device.host_memory == .memfd and size > mapped_size) {
            const truncate_errno = linux.ftruncate(memfd.fd, size);
            if (truncate_errno != .SUCCESS) return err.set(.{ .ftruncate_image_memfd = .{
                .size = size,
                .errno = @backingInt(truncate_errno),
            } });
            if (memfd.mapped) |mapped| linux.munmap(mapped);
            memfd.mapped = null;
            memfd.mapped = switch (linux.mmap(.shared_read, memfd.fd, size)) {
                .mapped => |mapped| mapped,
                .errno => |e| return err.set(.{ .mmap_image_memfd = .{
                    .process = .vow,
                    .errno = @backingInt(e),
                } }),
            };
        }
        gpu.send(storage, .{ .create_image = .{
            .index = id,
            .width = width,
            .height = height,
        } }, &.{}, options.timeout) catch |e| return err.set(gpu.socketFailure(storage, e));
        var fds: [1]std.os.linux.fd_t = undefined;
        const fds_count = gpu.awaitReplyWithFds(storage, &fds) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        const reply = proto.CreateImageReply.read(&gpu.reader.interface) catch |e|
            return err.set(gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        const expected_fds: usize = switch (reply) {
            .success => @intFromBool(device.host_memory == .dma_buf),
            .err => 0,
        };
        if (fds_count != expected_fds) std.debug.panic(
            "sop sent {d} fds with an image's reply, not {d}",
            .{ fds_count, expected_fds },
        );
        switch (reply) {
            .success => {},
            .err => |failed| {
                err.* = failed;
                return error.CreateImageError;
            },
        }
        const pixels: @FieldType(Image, "pixels") = if (fds_count == 0) .memfd else blk: {
            defer linux.close(.flush_unreachable, fds[0]);
            break :blk .{ .dma_buf = switch (linux.mmap(.shared_read, fds[0], size)) {
                .mapped => |mapped| mapped,
                .errno => |e| {
                    const request: proto.Request = .{ .destroy_image = id };
                    gpu.send(storage, request, &.{}, options.timeout) catch |send_error|
                        return err.set(gpu.socketFailure(storage, send_error));
                    gpu.awaitReply(storage) catch |reply_error|
                        return err.set(gpu.socketFailure(storage, reply_error));
                    gpu.takeBufferedMessages(storage);
                    return err.set(.{ .mmap_dma_buf = .{
                        .memory = .image_pixels,
                        .errno = @backingInt(e),
                    } });
                },
            } };
        };
        storage.images[id] = .{
            .width = width,
            .height = height,
            .pixels = pixels,
        };
    }

    pub fn destroyImage(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyImageError,
        id: u32,
        options: RequestOptions,
    ) error{DestroyImageError}!void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("destroyImage"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "destroyImage of image {s}, which isn't created",
            .{gpu.config.image_names[id]},
        );
        if (image.draw == .drawing) assertApiMisuse(
            "destroyImage of image {s} while it's drawing",
            .{gpu.config.image_names[id]},
        );
        switch (image.pixels) {
            .memfd => {},
            .dma_buf => |mapped| linux.munmap(mapped),
        }
        storage.images[id] = null;
        storage.image_retire_timeouts[id] = options.timeout;
        gpu.send(storage, .{ .destroy_image = id }, &.{}, options.timeout) catch |e|
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        gpu.awaitReply(storage) catch |e| {
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        };
        gpu.takeBufferedMessages(storage);
    }

    pub fn beginImageFrame(gpu: *Gpu, storage: Storage, id: u32) Frame {
        if (storage.images[id]) |*image| if (image.draw == .drawing) {
            assertApiMisuse(
                "beginImageFrame for image {s} while it's drawing",
                .{gpu.config.image_names[id]},
            );
        };
        return gpu.emptyFrame(
            storage.frames[storage.windows.len + @as(usize, id)],
            .{ .image = &storage.images[id] },
        );
    }

    pub fn drawImage(
        gpu: *Gpu,
        storage: Storage,
        err: *DrawImageError,
        id: u32,
        options: SendOptions,
    ) error{DrawImageError}!void {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("drawImage"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "drawImage of image {s}, which isn't created",
            .{gpu.config.image_names[id]},
        );
        switch (image.draw) {
            .none, .drawn => {},
            .drawing => assertApiMisuse(
                "drawImage of image {s} while it's drawing",
                .{gpu.config.image_names[id]},
            ),
            .failed => assertApiMisuse(
                "drawImage of image {s} after its last draw failed, before it's " ++
                    "created again",
                .{gpu.config.image_names[id]},
            ),
        }
        storage.draw_timeouts[id] = options.timeout;
        gpu.send(storage, .{ .draw_image = id }, &.{}, options.timeout) catch |e|
            return err.set(&gpu.config.names, gpu.socketFailure(storage, e));
        image.draw = .drawing;
    }

    pub fn imageDrawn(gpu: *const Gpu, storage: ConstStorage, id: u32) bool {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("imageDrawn"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "imageDrawn of image {s}, which isn't created",
            .{gpu.config.image_names[id]},
        );
        return image.draw == .drawn;
    }

    pub fn imageFailure(gpu: *const Gpu, storage: ConstStorage, id: u32) ?*const FrameError {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("imageFailure"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "imageFailure of image {s}, which isn't created",
            .{gpu.config.image_names[id]},
        );
        return switch (image.draw) {
            .failed => |*failed| failed,
            .none, .drawing, .drawn => null,
        };
    }

    pub fn imagePixels(gpu: *const Gpu, storage: ConstStorage, id: u32) []const u8 {
        switch (gpu.deviceState()) {
            .created => {},
            .unloaded,
            .no_device,
            .creating,
            .destroying,
            => gpu.assertStateMisuse("imagePixels"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "imagePixels of image {s}, which isn't created",
            .{gpu.config.image_names[id]},
        );
        if (image.draw != .drawn) assertApiMisuse(
            "imagePixels of image {s} with no draw that succeeded",
            .{gpu.config.image_names[id]},
        );
        const mapped = switch (image.pixels) {
            .memfd => storage.image_memfds[id].mapped.?,
            .dma_buf => |mapped| mapped,
        };
        return mapped[0 .. @as(usize, image.width) * image.height * 4];
    }
};

/// For the app calling vow wrong, where the stack trace shows the bug.
/// Without runtime safety, it's unreachable, as a broken safety check is.
pub fn assertApiMisuse(comptime format: []const u8, args: anytype) noreturn {
    if (std.debug.runtime_safety) {
        std.debug.panic("API misuse: " ++ format, args);
    } else unreachable;
}

fn monotonicNs() u64 {
    var time: std.os.linux.timespec = undefined;
    switch (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &time))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("clock_gettime failed, errno {d}", .{@backingInt(e)}),
    }
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

fn monotonicMs() u64 {
    var time: std.os.linux.timespec = undefined;
    switch (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &time))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("clock_gettime failed, errno {d}", .{@backingInt(e)}),
    }
    return @as(u64, @intCast(time.sec)) * std.time.ms_per_s +
        @as(u64, @intCast(time.nsec)) / std.time.ns_per_ms;
}

fn parseHeader(byte: u8) proto.Header {
    const header: proto.Header = @bitCast(byte);
    const known = switch (header.kind) {
        .ack,
        .reply,
        .released,
        => std.enums.fromInt(proto.RequestTag, header.what) != null,
        .returned => if (std.enums.fromInt(
            proto.Operation.Kind,
            header.what,
        )) |operation|
            switch (operation) {
                .idle, .request, .hang_up => false,
                else => true,
            }
        else
            false,
        .frame_failed, .image_drawn => header.what == 0,
    };
    if (!known) std.debug.panic("sop sent {f}", .{header});
    return header;
}

/// The ack, reply, released, or returned vow waits for.
const Wanted = union(enum) {
    header: proto.Header,
    /// From whichever operation sop did last.
    returned,

    fn matches(wanted: Wanted, got: proto.Header) bool {
        return switch (wanted) {
            .header => |header| header == got,
            .returned => got.kind == .returned,
        };
    }

    pub fn format(wanted: Wanted, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (wanted) {
            .header => |header| try writer.print("{f}", .{header}),
            .returned => try writer.writeAll("returned"),
        }
    }
};

/// sop, which is the same for every configuration.
const sop_bytes = @embedFile("sop");
comptime {
    // writeSop writes the dynamic linker first
    if (sop_layout.interp_offset + placeholders.interp.len > sop_layout.libc_offset) {
        @compileError("sop's libc placeholder comes before its dynamic linker's");
    }
}

/// A program every system has, built with the system's dynamic linker and
/// libc.
const system_elf_path = "/usr/bin/env";

/// The sealed memfd of the configuration, which sop checks and reads.
fn writeConfig(err: *InitError, memory: []const u8) error{InitError}!std.os.linux.fd_t {
    const memfd = switch (linux.memfdCreate("vow config", .{ .ALLOW_SEALING = true })) {
        .fd => |memfd| memfd,
        .errno => |e| return systemError(err, "memfd_create", "the configuration", e),
    };
    errdefer linux.close(.memfd, memfd);
    var iovecs = [_]std.posix.iovec_const{
        .{ .base = memory.ptr, .len = memory.len },
    };
    if (linux.writevAll(memfd, &iovecs)) |incomplete| {
        return systemError(err, "write", "the configuration", incomplete.errno);
    }
    const F = std.os.linux.F;
    const seals = F.SEAL_WRITE | F.SEAL_GROW | F.SEAL_SHRINK | F.SEAL_SEAL;
    switch (std.os.linux.errno(std.os.linux.fcntl(memfd, F.ADD_SEALS, seals))) {
        .SUCCESS => {},
        else => |e| return systemError(err, "fcntl F_ADD_SEALS", "the configuration", e),
    }
    return memfd;
}

/// Writes sop to exe, with the system's dynamic linker and libc in
/// place of its placeholders.
fn writeSop(err: *InitError, exe: std.os.linux.fd_t) error{InitError}!void {
    var linking: SystemLinking = undefined;
    try readSystemLinking(err, &linking);
    // The rest of each placeholder stays after the string's terminator: a
    // PT_INTERP and a DT_NEEDED name end at their first NUL.
    const interp_end = sop_layout.interp_offset + linking.interp_size;
    const libc_end = sop_layout.libc_offset + linking.libc_size;
    var iovecs = [_]std.posix.iovec_const{
        .{ .base = sop_bytes, .len = sop_layout.interp_offset },
        .{ .base = &linking.interp, .len = linking.interp_size },
        .{
            .base = sop_bytes[interp_end..].ptr,
            .len = sop_layout.libc_offset - interp_end,
        },
        .{ .base = &linking.libc, .len = linking.libc_size },
        .{ .base = sop_bytes[libc_end..].ptr, .len = sop_bytes.len - libc_end },
    };
    if (linux.writevAll(exe, &iovecs)) |incomplete| {
        return systemError(err, "write", "sop's executable", incomplete.errno);
    }
}

/// The system's dynamic linker and libc soname, each with its terminator, in
/// buffers as long as sop's placeholders.
const SystemLinking = struct {
    interp: [placeholders.interp.len + 1]u8,
    interp_size: usize,
    libc: [placeholders.libc.len + 1]u8,
    libc_size: usize,
};

fn readSystemLinking(err: *InitError, linking: *SystemLinking) error{InitError}!void {
    const fd = switch (linux.open(undefined, system_elf_path, .{ .ACCMODE = .RDONLY }, 0)) {
        .fd => |fd| fd,
        .errno => |e| return systemElfCallError(err, "open", e),
    };
    defer linux.close(.ignore_flush_error, fd);
    const size = switch (linux.fileSize(fd)) {
        .size => |size| size,
        .errno => |e| return systemElfCallError(err, "statx", e),
    };
    const elf = switch (linux.mmap(.private_read, fd, @intCast(size))) {
        .mapped => |mapped| mapped,
        .errno => |e| return systemElfCallError(err, "mmap", e),
    };
    defer linux.munmap(elf);
    const found = try readLinking(err, elf);
    if (found.interp.len + 1 > linking.interp.len) {
        return elfError(err, "system dynamic linker is too long");
    }
    linking.interp_size = found.interp.len + 1;
    @memcpy(linking.interp[0..linking.interp_size], found.interp.ptr);
    if (found.libc.len + 1 > linking.libc.len) {
        return elfError(err, "system libc is too long");
    }
    linking.libc_size = found.libc.len + 1;
    @memcpy(linking.libc[0..linking.libc_size], found.libc.ptr);
}

/// An ELF's dynamic linker and the soname of its libc, pointing into it.
const Linking = struct { interp: [:0]const u8, libc: [:0]const u8 };

fn readLinking(err: *InitError, elf: []const u8) error{InitError}!Linking {
    const Ehdr = std.elf.ElfN.Ehdr;
    const Phdr = std.elf.ElfN.Phdr;
    if (elf.len < @sizeOf(Ehdr) or !std.mem.eql(u8, elf[0..4], std.elf.MAGIC)) {
        return elfError(err, "not an ELF");
    }
    const ehdr = std.mem.bytesAsValue(Ehdr, elf[0..@sizeOf(Ehdr)]);
    if (ehdr.phentsize != @sizeOf(Phdr)) {
        return elfError(err, "program headers of another size");
    }
    const phdrs = std.mem.bytesAsSlice(
        Phdr,
        elfRange(elf, ehdr.phoff, @as(usize, ehdr.phnum) * @sizeOf(Phdr)) orelse
            return elfError(err, "truncated program headers"),
    );

    var interp: ?[:0]const u8 = null;
    var dynamic: []align(1) const std.elf.Dyn = &.{};
    for (phdrs) |*phdr| switch (phdr.type) {
        .INTERP => interp = terminated(
            elfRange(elf, phdr.offset, phdr.filesz) orelse
                return elfError(err, "truncated PT_INTERP"),
        ) orelse return elfError(err, "unterminated PT_INTERP"),
        .DYNAMIC => {
            const bytes = elfRange(elf, phdr.offset, phdr.filesz) orelse
                return elfError(err, "truncated PT_DYNAMIC");
            dynamic = std.mem.bytesAsSlice(
                std.elf.Dyn,
                bytes[0 .. bytes.len - bytes.len % @sizeOf(std.elf.Dyn)],
            );
        },
        else => {},
    };

    // the string table's address, then its offset in the file
    const strtab_addr = for (dynamic) |*dyn| {
        if (dyn.d_tag == std.elf.DT_STRTAB) break dyn.d_val;
    } else return elfError(err, "no DT_STRTAB");
    const strtab = for (phdrs) |*phdr| {
        if (phdr.type == .LOAD and strtab_addr >= phdr.vaddr and
            strtab_addr < phdr.vaddr + phdr.filesz)
        {
            break elf[@min(elf.len, phdr.offset + (strtab_addr - phdr.vaddr))..];
        }
    } else return elfError(err, "DT_STRTAB outside its segments");
    // glibc's libc.so.6, musl's libc.musl-x86_64.so.1
    const libc = for (dynamic) |*dyn| {
        if (dyn.d_tag != std.elf.DT_NEEDED or dyn.d_val >= strtab.len) continue;
        const name = terminated(strtab[dyn.d_val..]) orelse
            return elfError(err, "unterminated DT_NEEDED");
        if (std.mem.startsWith(u8, name, "libc.")) break name;
    } else return elfError(err, "no libc in its DT_NEEDED");

    return .{
        .interp = interp orelse return elfError(err, "no PT_INTERP"),
        .libc = libc,
    };
}

/// The string at the start of bytes, if a NUL ends it.
fn terminated(bytes: []const u8) ?[:0]const u8 {
    return bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse return null :0];
}

/// The size bytes of elf at offset, if it has them.
fn elfRange(elf: []const u8, offset: u64, size: u64) ?[]const u8 {
    if (offset > elf.len or size > elf.len - offset) return null;
    return elf[@intCast(offset)..][0..@intCast(size)];
}

fn elfError(err: *InitError, problem: []const u8) error{InitError} {
    err.* = .{ .bad_system_elf = problem };
    return error.InitError;
}

/// In the forked child, without close_range: closes every fd from first up,
/// as /proc/self/fd lists them.
fn closeFrom(first: std.os.linux.fd_t) void {
    const dir = switch (linux.open(
        .cwd,
        "/proc/self/fd",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true },
        0,
    )) {
        .fd => |dir_fd| dir_fd,
        .errno => |e| execFailed("open /proc/self/fd", e),
    };
    var buf: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) =
        undefined;
    var it: linux.DirIterator = .{ .fd = dir, .buf = &buf };
    while (true) switch (it.next()) {
        .entry => |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) {
                continue;
            }
            const listed = std.fmt.parseInt(std.os.linux.fd_t, entry.name, 10) catch
                execFailed("parse /proc/self/fd entry", .INVAL);
            if (listed >= first and listed != dir) linux.close(.ignore_flush_error, listed);
        },
        .end => break,
        .errno => |e| execFailed("getdents64 /proc/self/fd", e),
    };
    linux.close(.ignore_flush_error, dir);
}

/// In the forked child: says why sop couldn't start, then exits, so
/// the app's dispatch reports exit code 127.
fn execFailed(what: []const u8, errno: std.os.linux.E) noreturn {
    var buf: [100]u8 = undefined;
    const message = std.fmt.bufPrint(
        &buf,
        "vow: {s} of sop failed, errno {d}\n",
        .{ what, errno },
    ) catch unreachable;
    // the child exits either way
    _ = linux.writeAll(2, message);
    std.os.linux.exit_group(127);
}

fn systemError(
    err: *InitError,
    call: []const u8,
    object: []const u8,
    errno: std.os.linux.E,
) error{InitError} {
    err.* = .{ .syscall = .{
        .call = call,
        .object = object,
        .errno = @backingInt(errno),
    } };
    return error.InitError;
}

fn systemElfCallError(
    err: *InitError,
    what: []const u8,
    errno: std.os.linux.E,
) error{InitError} {
    err.* = .{ .system_elf_syscall = .{ .what = what, .errno = @backingInt(errno) } };
    return error.InitError;
}

// What vow derives from the app's configuration at compile time: the
// configuration sop reads from its memfd, the shared memory's layout,
// and the ids apps name slots with.

fn formatUint(buffer: *[24]u8, value: u64) [:0]const u8 {
    return std.mem.printSentinel(buffer, "{d}", .{value}, 0) catch unreachable;
}

/// In the forked child: dups fd to the lowest free number from min up.
fn moveAbove(fd: std.os.linux.fd_t, min: std.os.linux.fd_t) std.os.linux.fd_t {
    return switch (linux.dup(fd, .{ .min = min })) {
        .fd => |dup_fd| dup_fd,
        .errno => |e| execFailed("dup", e),
    };
}

/// In the forked child: dups fd to target, without close-on-exec.
fn moveTo(fd: std.os.linux.fd_t, target: std.os.linux.fd_t) void {
    const dup_errno = linux.dup2(fd, target);
    if (dup_errno != .SUCCESS) execFailed("dup2", dup_errno);
}

const log = std.log.scoped(.vow);

const builtin = @import("builtin");
const std = @import("std");
const linux = @import("linux");
const proto = @import("proto");
const placeholders = @import("placeholders");
const sop_layout = @import("sop_layout");
const stuck_sop = @import("stuck_sop.zig");
