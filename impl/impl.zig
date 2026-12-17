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

/// A configuration before it's serialized into the memory sop reads.
pub const ConfigSource = struct {
    /// Without a NUL, which the serialized name ends in.
    application_name: []const u8,
    application_version: u32,
    windows: []const proto.Config.FrameLimits,
    window_buffering: proto.WindowBuffering,
    images: []const proto.Config.FrameLimits,
    pipelines: []const Pipeline,
    textures: []const proto.Config.Texture,
    samplers: []const proto.Config.Sampler,
    buffers: []const proto.Config.Buffer,
    /// Each window's, image's, pipeline's, texture's and sampler's name, in
    /// its table's order.
    names: std.EnumArray(proto.Record.Kind, []const []const u8),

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
                .flags = .{ .window_buffering = source.window_buffering },
                .images = writer.table(proto.Config.FrameLimits, source.images),
                .pipelines = .{ .offset = 0, .count = @intCast(source.pipelines.len) },
                .textures = writer.table(proto.Config.Texture, source.textures),
                .samplers = writer.table(proto.Config.Sampler, source.samplers),
                .buffers = writer.table(proto.Config.Buffer, source.buffers),
                .names = .{
                    .window = writer.names(source.names.get(.window)),
                    .image = writer.names(source.names.get(.image)),
                    .pipeline = writer.names(source.names.get(.pipeline)),
                    .texture = writer.names(source.names.get(.texture)),
                    .sampler = writer.names(source.names.get(.sampler)),
                },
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

        fn names(writer: *Writer, list: []const []const u8) proto.Config.Table(proto.Config.Name) {
            const offset = writer.reserve(
                @alignOf(proto.Config.Name),
                @sizeOf(proto.Config.Name) * list.len,
            );
            for (list, 0..) |name, index| {
                const bytes: proto.Config.Name = .{
                    .offset = writer.put(1, name),
                    .count = @intCast(name.len),
                };
                writer.write(offset + index * @sizeOf(proto.Config.Name), std.mem.asBytes(&bytes));
            }
            return .{ .offset = offset, .count = @intCast(list.len) };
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
    config: *const proto.ConfigView,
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
        const view = frame.config;
        const buffer_size = view.buffers[buffer].size;
        const texture_config = &view.textures[texture];
        const texture_size = texture_config.size();
        const texel_size = texture_config.format.texelSize();
        if (offset % texel_size != 0 or offset > buffer_size or
            buffer_size - offset < texture_size) assertApiMisuse(
            "an upload of texture {s}, {d} bytes of {d} byte texels, from offset {d} " ++
                "in a {d} byte buffer",
            .{
                frame.config.name(.texture, texture),
                texture_size,
                texel_size,
                offset,
                buffer_size,
            },
        );
        frame.shared.uploads[index] = .{ .buffer = buffer, .texture = texture, .offset = offset };
        counts.upload_count = index + 1;
    }

    pub fn pass(frame: *const Frame, load: Load) void {
        frame.assertWritable();
        const counts = frame.shared.counts;
        const index = counts.pass_count;
        if (index == frame.shared.passes.len) assertApiMisuse(
            "a frame with room for {d} passes, by its max_passes, got another",
            .{index},
        );
        frame.shared.passes[index] = .{
            .clear = switch (load) {
                .clear => |color| color,
                .load, .dont_care => .{ 0, 0, 0, 0 },
            },
            .first_draw = counts.draw_count,
            .load_op = load,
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
        return @fromBackingInt(index);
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
        if (counts.pass_count == 0) assertApiMisuse("a frame got a draw before any pass", .{});
        const index = counts.draw_count;
        if (index == frame.shared.draws.len) assertApiMisuse(
            "a frame with room for {d} draws, by its max_draws, got another",
            .{index},
        );
        if (draw_clip != .none and @backingInt(draw_clip) >= counts.clip_count) assertApiMisuse(
            "a draw used clip {d}, but its frame has {d} clips",
            .{ @backingInt(draw_clip), counts.clip_count },
        );
        const push_offset = @as(usize, index) * frame.config.layout.largest_push_size;
        @memcpy(frame.shared.push[push_offset..][0..push.len], push);
        frame.shared.draws[index] = .{
            .pipeline = pipeline,
            .clip = draw_clip,
            .vertex_count = vertex_count,
            .instance_count = instance_count,
        };
        counts.draw_count = index + 1;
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
        /// The app's connection. sop gets a dup of it, writes requests on it, and
        /// never reads it. The app sends each message whole in one send, so
        /// that sop's messages can't land in the middle of the app's. The app
        /// also makes every Wayland object, and never attaches a buffer to a
        /// window's surface or commits it, since sop does both. The socket
        /// must stay blocking. sop's copy shares its O_NONBLOCK flag, and a
        /// send that fails with EAGAIN ends sop.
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

/// What a pass starts its target with, as VkAttachmentLoadOp. In a window's
/// first pass, load gives undefined contents: an older frame or the last one,
/// depending on how sop presents the window.
pub const Load = union(proto.Pass.LoadOp) {
    clear: [4]f32,
    load,
    /// Undefined contents, for a pass that draws every pixel.
    dont_care,
};

/// XRGB8888 images of one size for a window's buffers. Its slices stay valid
/// until the window's next newWindowImages, or Gpu.deinit.
///
/// vow owns every fd in the images, and the app must not close them. vow
/// closes the dma-buf and timeline fds at setWindowBuffers, at the window's
/// next resize or detach, or at Gpu.deinit. It closes the memfd at Gpu.deinit.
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
        dmabuf: struct {
            fds: []const std.os.linux.fd_t,
            modifiers: []const u64,
            offsets: []const u32,
            strides: []const u32,
            /// With explicit sync, a DRM syncobj timeline per image, for
            /// wp_linux_drm_syncobj_manager_v1, else empty.
            timelines: []const std.os.linux.fd_t,
        },
    },
};

pub const InitError = union(enum) {
    syscall: struct { call: []const u8, object: []const u8, errno: u16 },
    /// What's wrong with system_elf_path.
    bad_system_elf: []const u8,
    /// system_elf_path is for another architecture than the app.
    foreign_system_elf: ElfTarget,
    system_elf_syscall: struct { what: []const u8, errno: u16 },
    /// sop runs from a memfd, which vm.memfd_noexec at 2 forbids.
    memfd_noexec_enforced,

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
            .foreign_system_elf => |*found| try writer.print(
                "{s} is for {f}, and the app for {f}, as when another " ++
                    "architecture's app runs under emulation",
                .{ system_elf_path, found, &ElfTarget.native },
            ),
            .system_elf_syscall => |s| try writer.print(
                "{s} {s} failed, errno {d}",
                .{ s.what, system_elf_path, s.errno },
            ),
            .memfd_noexec_enforced => try writer.writeAll(
                "vm.memfd_noexec is 2, which keeps any memfd from running, and sop " ++
                    "runs from one",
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
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
    };

    pub fn set(
        err: *DispatchError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{DispatchError} {
        err.* = .{
            .kind = switch (message) {
                .sop_exited => .sop_exited,
                else => std.debug.panic("dispatch failed with {f}", .{&message}),
            },
            .message = message,
            .config = config,
        };
        return error.DispatchError;
    }

    pub fn format(
        err: *const DispatchError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const LoadVulkanError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call loadVulkanResume. To give up,
        /// call deinit, which logs where sop is stuck, then start a new Gpu.
        timed_out,
        /// The system has no Vulkan. The app can only continue without the GPU.
        no_vulkan,
        /// Nothing to do but report it.
        other,
    };

    pub fn set(
        err: *LoadVulkanError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{LoadVulkanError} {
        err.* = .{
            .kind = switch (message) {
                .dlopen_vulkan, .find_vulkan, .dlsym_get_instance_proc_addr => .no_vulkan,
                .vkCreateInstance => |result| if (result == .error_incompatible_driver)
                    .no_vulkan
                else
                    errorKind(Kind, message),
                else => errorKind(Kind, message),
            },
            .message = message,
            .config = config,
        };
        return error.LoadVulkanError;
    }

    pub fn format(err: *const LoadVulkanError, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const AllocDeviceListError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call allocDeviceListResume. To
        /// give up, call deinit, which logs where sop is stuck, then start a new
        /// Gpu.
        timed_out,
        /// Nothing to do but report it.
        other,
    };

    pub fn set(
        err: *AllocDeviceListError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{AllocDeviceListError} {
        err.* = .{ .kind = errorKind(Kind, message), .message = message, .config = config };
        return error.AllocDeviceListError;
    }

    pub fn format(
        err: *const AllocDeviceListError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const DeallocDeviceListError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call deallocDeviceListResume. To
        /// give up, call deinit, which logs where sop is stuck, then start a new
        /// Gpu.
        timed_out,
    };

    pub fn set(
        err: *DeallocDeviceListError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{DeallocDeviceListError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .config = config,
        };
        return error.DeallocDeviceListError;
    }

    pub fn format(
        err: *const DeallocDeviceListError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const ReadDeviceError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't send the rest of a message within the call's timeout. To
        /// wait longer, call readDevice again. To give up, call deinit, which logs
        /// where sop is stuck, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *ReadDeviceError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{ReadDeviceError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .config = config,
        };
        return error.ReadDeviceError;
    }

    pub fn format(
        err: *const ReadDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const CreateDeviceError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// The device was lost. Create it again.
        device_lost,
        /// sop didn't take the request within the call's timeout, or the driver
        /// is still creating the device, and might never finish. To wait longer,
        /// call createDeviceResume. To give up, call deinit, which logs where sop
        /// is stuck, then start a new Gpu.
        timed_out,
        /// Another device might have enough memory.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn set(
        err: *CreateDeviceError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{CreateDeviceError} {
        err.* = .{
            .kind = errorKind(Kind, message),
            .message = message,
            .config = config,
        };
        return error.CreateDeviceError;
    }

    pub fn format(
        err: *const CreateDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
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
};

pub const ResizeWindowOptions = struct {
    /// How long sop can take to free the window's old renderer once the GPU is
    /// done with it. A call that waits for sop to free it fails with timed_out
    /// once it passes.
    retire_timeout: Timeout = .default,
};

pub const SubmitOptions = struct {
    /// How long sop can take on the frame each time it's out of its main loop
    /// for it: taking the frame, and finishing it once the GPU is done. It
    /// doesn't bound the GPU. A call that waits for sop to return from the
    /// frame fails with timed_out once it passes.
    frame_timeout: Timeout = .default,
};

pub const DestroyImageOptions = struct {
    /// How long sop can take to free the image's renderer once the GPU is done
    /// with it. A call that waits for sop to free it fails with timed_out once
    /// it passes.
    retire_timeout: Timeout = .default,
};

pub const DrawImageOptions = struct {
    /// How long sop can take on the draw each time it's out of its main loop
    /// for it: drawing, and finishing once the GPU is done. It doesn't bound
    /// the GPU. A call that waits for sop to return from the draw fails with
    /// timed_out once it passes.
    draw_timeout: Timeout = .default,
};

/// How long a call blocks. Past it, the call fails with timed_out, and its
/// request is still out, which its Resume waits for. With 0, the call takes only
/// what sop has sent and never blocks. With infinite, a hang blocks the call
/// and vow logs nothing.
pub const Timeout = union(enum) {
    millis: u32,
    infinite,

    pub const default: Timeout = .{ .millis = 5000 };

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

pub const DestroyDeviceError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request within the call's timeout, or the GPU or
        /// the driver is still destroying the device, and might never finish. To
        /// wait longer, call destroyDeviceResume. To give up, call deinit,
        /// which logs where sop is stuck.
        timed_out,
    };

    pub fn set(
        err: *DestroyDeviceError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{DestroyDeviceError} {
        err.* = .{
            .kind = socketKind(DestroyDeviceError.Kind, message),
            .message = message,
            .config = config,
        };
        return error.DestroyDeviceError;
    }

    pub fn format(
        err: *const DestroyDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

/// A flag of sop's in the shared memory.
fn isSet(flag: proto.Flag) bool {
    return switch (flag) {
        .clear => false,
        .set => true,
        _ => std.debug.panic("sop wrote {d} to a window's flag", .{@backingInt(flag)}),
    };
}

/// The kind of Kind's an error message falls under: memory running out
/// is one of the out_of_*_memory kinds, a lost device device_lost, and so
/// on, each where Kind has it, and other where it doesn't.
fn errorKind(comptime Kind: type, message: proto.ErrorMessage) Kind {
    return switch (message) {
        .sop_exited => kindNamed(Kind, "sop_exited"),
        .timed_out, .sop_timed_out => kindNamed(Kind, "timed_out"),
        .alloc, .realloc_dmabuf_modifiers => kindNamed(Kind, "out_of_host_memory"),
        .too_large, .over_max_image_dimension => kindNamed(Kind, "too_large"),
        .ftruncate_window_memfd => |f| errnoKind(Kind, f.errno),
        .mmap_window_memfd => |errno| errnoKind(Kind, errno),
        .import_probe => |p| errnoKind(Kind, p.errno),
        .ftruncate_image_memfd => |f| errnoKind(Kind, f.errno),
        .mmap_image_memfd => |m| errnoKind(Kind, m.errno),
        .mmap_dma_buf => |m| errnoKind(Kind, m.errno),
        .drm => |d| errnoKind(Kind, d.errno),
        .access_vulkan_candidate => |candidate| errnoKind(Kind, candidate.errno),
        .dlopen_vulkan,
        .find_vulkan,
        .dlsym_get_instance_proc_addr,
        .no_memory_type,
        .host_import_requirement,
        .no_shared_memory,
        .linear_layout,
        .x11_refused,
        => .other,
        inline else => |payload| {
            const Payload = @TypeOf(payload);
            const result = if (@typeInfo(Payload) == .@"struct") payload.result else payload;
            return switch (result) {
                .error_out_of_host_memory => kindNamed(Kind, "out_of_host_memory"),
                .error_out_of_device_memory => kindNamed(Kind, "out_of_device_memory"),
                .error_device_lost => kindNamed(Kind, "device_lost"),
                else => .other,
            };
        },
    };
}

/// For a failed ftruncate or mmap of a memfd.
fn errnoKind(comptime Kind: type, errno: u16) Kind {
    return switch (@as(std.os.linux.E, @fromBackingInt(errno))) {
        .NOMEM, .NOSPC => kindNamed(Kind, "out_of_host_memory"),
        else => .other,
    };
}

fn kindNamed(comptime Kind: type, comptime name: []const u8) Kind {
    return if (@hasField(Kind, name)) @field(Kind, name) else .other;
}

/// The kind of a failure to talk to sop.
fn socketKind(comptime Kind: type, message: proto.ErrorMessage) Kind {
    return switch (message) {
        .sop_exited => .sop_exited,
        // timed_out is destroyDevice's driver timeout
        .sop_timed_out, .timed_out => .timed_out,
        else => std.debug.panic("{f} isn't a failure to talk to sop", .{&message}),
    };
}

pub const AttachWindowError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call attachWindowResume. To give
        /// up, call deinit, which logs where sop is stuck, then start a new Gpu.
        timed_out,
        /// The window's frames take over max_frames_size. A smaller window fits.
        too_large,
        /// A smaller window might fit.
        out_of_host_memory,
        /// A smaller window might fit.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn set(
        err: *AttachWindowError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{AttachWindowError} {
        err.* = .{ .kind = errorKind(Kind, message), .message = message, .config = config };
        return error.AttachWindowError;
    }

    pub fn format(err: *const AttachWindowError, writer: *std.Io.Writer) error{WriteFailed}!void {
        const message = err.message.named(err.config);
        switch (err.message) {
            .sop_exited => try writer.print("{f}", .{message}),
            else => try writer.print("attaching a window: {f}", .{message}),
        }
    }
};

pub const DetachWindowError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call detachWindowResume. To give
        /// up, call deinit, which logs where sop is stuck, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DetachWindowError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{DetachWindowError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .config = config,
        };
        return error.DetachWindowError;
    }

    pub fn format(
        err: *const DetachWindowError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const ResizeWindowError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call resizeWindowResume. To give
        /// up, call deinit, which logs where sop is stuck, then start a new Gpu.
        timed_out,
        /// The size's frames take over max_frames_size. A smaller size fits.
        too_large,
        /// A smaller size might fit.
        out_of_host_memory,
        /// A smaller size might fit.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn set(
        err: *ResizeWindowError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{ResizeWindowError} {
        err.* = .{ .kind = errorKind(Kind, message), .message = message, .config = config };
        return error.ResizeWindowError;
    }

    pub fn format(err: *const ResizeWindowError, writer: *std.Io.Writer) error{WriteFailed}!void {
        const message = err.message.named(err.config);
        switch (err.message) {
            .sop_exited => try writer.print("{f}", .{message}),
            else => try writer.print("resizing a window: {f}", .{message}),
        }
    }
};

pub const NewWindowImagesError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call newWindowImagesResume. To
        /// give up, call deinit, which logs where sop is stuck, then start a new
        /// Gpu.
        timed_out,
        /// Nothing to do but report it.
        other,
    };

    pub fn set(
        err: *NewWindowImagesError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{NewWindowImagesError} {
        err.* = .{ .kind = errorKind(Kind, message), .message = message, .config = config };
        return error.NewWindowImagesError;
    }

    pub fn format(
        err: *const NewWindowImagesError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const SetWindowBuffersError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call setWindowBuffersResume. To
        /// give up, call deinit, which logs where sop is stuck, then start a new
        /// Gpu.
        timed_out,
    };

    pub fn set(
        err: *SetWindowBuffersError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{SetWindowBuffersError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .config = config,
        };
        return error.SetWindowBuffersError;
    }

    pub fn format(
        err: *const SetWindowBuffersError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

/// Why a window's frame, or an image's draw, failed.
pub const FrameError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// The device was lost. To recover, detach every window, destroy every
        /// image, and destroy the device, then create them all again. Or call deinit
        /// and start a new Gpu.
        device_lost,
        /// Nothing to do but report it.
        other,
    };

    fn init(config: *const proto.ConfigView, message: *const proto.ErrorMessage) FrameError {
        return .{ .kind = errorKind(Kind, message.*), .message = message.*, .config = config };
    }

    pub fn format(err: *const FrameError, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const CreateImageError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call createImageResume. To give
        /// up, call deinit, which logs where sop is stuck, then start a new Gpu.
        timed_out,
        /// The image's pixels take over max_frames_size. A smaller image fits.
        too_large,
        /// A smaller image might fit.
        out_of_host_memory,
        /// A smaller image might fit.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn set(
        err: *CreateImageError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{CreateImageError} {
        err.* = .{ .kind = errorKind(Kind, message), .message = message, .config = config };
        return error.CreateImageError;
    }

    pub fn format(err: *const CreateImageError, writer: *std.Io.Writer) error{WriteFailed}!void {
        const message = err.message.named(err.config);
        switch (err.message) {
            .sop_exited => try writer.print("{f}", .{message}),
            else => try writer.print("creating an image: {f}", .{message}),
        }
    }
};

pub const DestroyImageError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call destroyImageResume. To give
        /// up, call deinit, which logs where sop is stuck, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DestroyImageError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{DestroyImageError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .config = config,
        };
        return error.DestroyImageError;
    }

    pub fn format(
        err: *const DestroyImageError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
    }
};

pub const DrawImageError = struct {
    kind: Kind,
    message: proto.ErrorMessage,
    /// For the message to name pipelines, textures and samplers.
    config: *const proto.ConfigView,

    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't take the request or reply within the call's timeout, and the
        /// request is still out. To wait longer, call drawImageResume. To give up,
        /// call deinit, which logs where sop is stuck, then start a new Gpu.
        timed_out,
    };

    pub fn set(
        err: *DrawImageError,
        config: *const proto.ConfigView,
        message: proto.ErrorMessage,
    ) error{DrawImageError} {
        err.* = .{
            .kind = socketKind(Kind, message),
            .message = message,
            .config = config,
        };
        return error.DrawImageError;
    }

    pub fn format(
        err: *const DrawImageError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{err.message.named(err.config)});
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
    /// Wayland only: twice the window buffering's count per window, for the
    /// fds of its new dma-buf images then of their timelines.
    wayland_image_fds: []std.os.linux.fd_t,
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
    /// The memory sop maps too, laid out by gpu.config.layout.
    shared_memory: []align(std.heap.page_size_min) u8,
    shared: proto.Shared,
    config: *const proto.ConfigView,
    /// On the app's end of the socketpair to sop, which hangs up when sop
    /// exits, as is writer.
    reader: linux.FdReader,
    writer: linux.FdWriter,
    frame_eventfd: std.os.linux.fd_t,
    /// vow reaps sop only in deinit, so until then sop_pid is still sop's.
    sop_pid: std.os.linux.pid_t,
    /// The current call's timeout, and when the call started, which bound its
    /// wait for the rest of what sop is sending.
    call: Timed = undefined,
    /// The fds that came with what the reader holds: a reply's, which sop
    /// sends with the reply's header.
    reply_fds: ReplyFds = .{ .fds = undefined, .count = 0 },
    sop_state: SopState = .idle,
    /// The out call's, which bounds its wait for the reply from sop's ack, and
    /// which its Resume extends.
    request_timeout: Timeout = .default,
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
        serving: proto.Request,
        /// A call's request. Between calls, the call timed out, and only its
        /// Resume, or deinit, can follow.
        out: Out,
        /// sop exited, which every later call that sends to it reports again.
        exited,
    };

    /// A call's request, written to the writer at the call, and sent once vow
    /// claims sop.
    const Pending = struct {
        call: Call,
        request: proto.Request,
        /// What createDevice or createImage fails with, once sop destroys what
        /// vow couldn't map.
        then: ?MmapDmaBuf = null,
    };

    const Out = struct {
        pending: Pending,
        wait: Wait,
    };

    const Wait = union(enum) {
        /// Only inside claimSop: the request sop serves, if any.
        unclaimed: ?proto.Request,
        /// For sop to return to its main loop.
        claiming: Claiming,
        waiting_for_ack,
        /// For the reply, since the ack, in CLOCK_MONOTONIC nanoseconds.
        operating: u64,
        /// For the rest of the reply.
        replying,
    };

    const MmapDmaBuf = @FieldType(proto.ErrorMessage, "mmap_dma_buf");

    /// The calls whose request can time out.
    const Call = enum {
        loadVulkan,
        allocDeviceList,
        deallocDeviceList,
        createDevice,
        destroyDevice,
        attachWindow,
        detachWindow,
        resizeWindow,
        newWindowImages,
        setWindowBuffers,
        createImage,
        destroyImage,
        drawImage,

        /// The name of the function that resumes it.
        pub fn format(call: Call, writer: *std.Io.Writer) error{WriteFailed}!void {
            try writer.print("{t}Resume", .{call});
        }
    };

    const Claiming = struct {
        wanted: Wanted,
        /// A claim that a call resumed after it timed out, which waits the call's
        /// timeout, whatever sop is doing.
        resumed: bool = false,
        operating: Operating,
        /// The request vow sent last.
        served: ?proto.Request,

        /// The timeout that ends the claim first, and when it started: the
        /// call's own, or, unless the call resumed, sop's operation's.
        fn ending(claiming: *const Claiming, storage: Storage, own: Timed) Timed {
            if (claiming.resumed) return own;
            const operation_timeout = operationTimeout(
                storage,
                claiming.operating.operation,
                claiming.served,
            ) orelse return own;
            const operation_ns = operation_timeout.deadlineNs(claiming.operating.since_ns) orelse
                return own;
            if (own.timeout.deadlineNs(own.since_ns)) |own_ns| {
                if (own_ns < operation_ns) return own;
            }
            return .{ .timeout = operation_timeout, .since_ns = claiming.operating.since_ns };
        }
    };

    const Operating = struct {
        operation: proto.Operation,
        /// When sop started it, in CLOCK_MONOTONIC nanoseconds.
        since_ns: u64,
    };

    const Timed = struct { timeout: Timeout, since_ns: u64 };

    const ReplyFds = struct {
        fds: [linux.max_fds_per_message]std.os.linux.fd_t,
        count: usize,
    };

    const State = union(enum) {
        /// Until loadVulkan succeeds.
        unloaded,
        /// Also while createDevice or destroyDevice has its request out.
        no_device,
        created: CreatedDevice,
    };

    fn requestOperation(request: proto.Request) proto.Operation {
        return .{ .kind = .request, .index = @backingInt(std.meta.activeTag(request)) };
    }

    const CreatedDevice = struct {
        host_memory: union(proto.HostMemory) {
            memfd,
            /// The dma-buf of the app's buffers, mapped.
            dma_buf: BufferMapping,
        },
        /// The device address of the app's buffers, 0 with none.
        buffer_address: u64,
        /// Wayland: what the windows get their frames in.
        window_images: proto.CreateDeviceReply.WindowImageKind,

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
            failed: proto.ErrorMessage,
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
        frame_timeout: Timeout = .default,
    };

    const FrameSlot = union(enum) {
        idle,
        /// Submitted, until frameShown or sop says it failed.
        in_flight,
        /// No frame until resizeWindow.
        failed: proto.ErrorMessage,
        /// No frame until a resizeWindow succeeds.
        resize_failed,
    };

    /// Its memfd is storage.window_memfds' at the same index.
    pub const WaylandWindow = struct {
        memfd_size: u32 = 0,
        width: u16 = 0,
        height: u16 = 0,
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
            /// The images' fds then, with explicit sync, their timelines', in
            /// the window's storage.wayland_image_fds.
            dmabufs: []std.os.linux.fd_t,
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
                    .dmabufs => |fds| for (fds) |dmabuf_fd| {
                        linux.close(.flush_unreachable, dmabuf_fd);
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
    pub const sop_write_buffer_size = proto.request_buffer_size +
        proto.max_modifier_count * @sizeOf(u64);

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
        config: *const proto.ConfigView,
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

        // with vm.memfd_noexec at 1, a memfd made without MFD_EXEC can't run
        const exe = switch (linux.memfdCreate("sop", .{ .EXEC = true })) {
            .fd => |memfd| memfd,
            .errno => |e| switch (e) {
                // Linux before 6.3, which has no MFD_EXEC, and runs any memfd
                .INVAL => switch (linux.memfdCreate("sop", .{})) {
                    .fd => |memfd| memfd,
                    .errno => |e2| return systemError(err, "memfd_create", "sop's executable", e2),
                },
                .ACCES => {
                    err.* = .memfd_noexec_enforced;
                    return error.InitError;
                },
                else => return systemError(err, "memfd_create", "sop's executable", e),
            },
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
        const layout = &config.layout;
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
        const shared = config.shared(shared_memory);
        config.mapFrames(shared_memory.ptr, storage.frames);
        // sop starts out of its main loop, in its start, timed from here
        shared.status.operation_since_ns.store(monotonicNs(), .monotonic);

        var arg_buffers: [9][24]u8 = undefined;
        const argv: [12:null]?[*:0]const u8 = switch (options.display) {
            .x11 => |*x11| .{
                "sop",
                @tagName(options.sop_log_level),
                "x11",
                formatUint(&arg_buffers[0], x11.resource_id_base),
                formatUint(&arg_buffers[1], x11.resource_id_mask),
                formatUint(&arg_buffers[2], x11.depth),
                formatUint(&arg_buffers[3], x11.shm_opcode),
                formatUint(&arg_buffers[4], x11.present_opcode),
                // extension opcodes start at 128, so 0 is none
                formatUint(&arg_buffers[5], if (x11.dri3) |dri3| dri3.opcode else 0),
                formatUint(
                    &arg_buffers[6],
                    @intFromBool(if (x11.dri3) |dri3| dri3.modifiers else false),
                ),
                formatUint(&arg_buffers[7], x11.root),
                formatUint(&arg_buffers[8], x11.present_serial_base),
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
            },
        };
        const app_pid = std.os.linux.getpid();
        const sop_pid = switch (linux.fork()) {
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
                // /dev/null for stdin or stderr if the app has closed it, so
                // that none of sop's own opens takes the number and gets its
                // writes. Stdout becomes a copy of stderr below. One of
                // vow's fds, moved above, can still hold the number, with
                // close-on-exec.
                for ([_]std.os.linux.fd_t{ 0, 2 }) |std_fd| {
                    const flags = std.os.linux.fcntl(std_fd, std.os.linux.F.GETFD, 0);
                    switch (std.os.linux.errno(flags)) {
                        .SUCCESS => if (flags & std.os.linux.FD_CLOEXEC == 0) continue,
                        .BADF => {},
                        else => |e| execFailed("fcntl F_GETFD", e),
                    }
                    const null_fd = switch (linux.open(
                        .cwd,
                        "/dev/null",
                        .{ .ACCMODE = .RDWR, .CLOEXEC = false },
                        0,
                    )) {
                        .fd => |null_fd| null_fd,
                        .errno => |e| execFailed("open of /dev/null", e),
                    };
                    moveTo(null_fd, std_fd);
                    if (null_fd != std_fd) {
                        switch (std.os.linux.errno(std.os.linux.close(null_fd))) {
                            .SUCCESS => {},
                            else => |e| execFailed("close", e),
                        }
                    }
                }
                // what the libraries sop loads print goes to sop's stderr, not
                // into the app's stdout, which can be the app's own data
                moveTo(2, 1);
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
            .parent => |pid| pid,
            .parent_errno => |e| return systemError(err, "fork", "sop", e),
        };
        for (storage.windows) |*window| window.* = null;
        for (storage.images) |*image| image.* = null;
        for (storage.window_retire_timeouts) |*timeout| timeout.* = .default;
        for (storage.draw_timeouts) |*timeout| timeout.* = .default;
        for (storage.image_retire_timeouts) |*timeout| timeout.* = .default;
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
            .sop_pid = sop_pid,
        };
    }

    pub fn deinit(gpu: *Gpu, storage: Storage, timeout: Timeout) void {
        if (gpu.sop_state == .out) {
            // what the call waited for, in the call's own timeout
            const message = gpu.timeOutMessage(storage);
            gpu.finishTimedOut(storage);
            if (gpu.sop_state == .out) {
                gpu.logTimedOut(message);
                return gpu.killStuckSop(storage);
            }
        }
        // a call already reported how sop exited
        if (gpu.sop_state != .exited) {
            gpu.shared.status.driver_step.store(.none, .monotonic);
            // sop destroys its device and exits when it reads the end of what the
            // app sends. vow's end stays open, to see sop's end hang up.
            switch (linux.shutdown(gpu.reader.fd, .write)) {
                .SUCCESS => {},
                else => |e| std.debug.panic("shutdown of sop's socket failed, errno {d}", .{
                    @backingInt(e),
                }),
            }
            if (!gpu.awaitSopDestroyDevice(timeout)) {
                gpu.logDriverStep("deinit");
                return gpu.killStuckSop(storage);
            }
            const exit = gpu.sopExit();
            if (exit == .not_exited_ms) {
                log.err("{f} of Gpu.deinit", .{exit});
                return gpu.killStuckSop(storage);
            }
            if (exit != .code or exit.code != 0) {
                log.err("{f} at Gpu.deinit; sop's log says why", .{exit});
            }
        } else if (gpu.awaitExitAfterHangUp() == null) {
            log.err("sop hadn't exited {d} ms after it closed its end of the socket", .{
                exit_wait_ms,
            });
            return gpu.killStuckSop(storage);
        }
        reapSop(gpu.sop_pid);
        gpu.closeAll(storage);
    }

    /// Reaps sop, which has exited.
    fn reapSop(pid: std.os.linux.pid_t) void {
        switch (linux.waitidPid(.block, pid, .reap)) {
            .exit => {},
            .errno => |e| waitidFailed(e),
        }
    }

    /// Takes what sop sent for a timed-out call since it timed out, without
    /// blocking, so that deinit kills sop only if it's still stuck.
    fn finishTimedOut(gpu: *Gpu, storage: Storage) void {
        switch (gpu.sop_state.out.pending.call) {
            inline else => |timed_out| {
                const resumeCall = @field(Gpu, @tagName(timed_out) ++ "Resume");
                const ErrPtr = @typeInfo(@TypeOf(resumeCall)).@"fn".param_types[2].?;
                var err: @typeInfo(ErrPtr).pointer.child = undefined;
                // closeAll closes any images' fds that the result holds
                _ = resumeCall(gpu, storage, &err, .{ .millis = 0 }) catch {
                    if (err.kind != .timed_out) log.info(
                        "{t} timed out, and failed with {t} by Gpu.deinit",
                        .{ timed_out, err.kind },
                    );
                    return;
                };
            },
        }
    }

    /// Where sop is stuck, for deinit after a call timed out.
    fn logTimedOut(
        gpu: *const Gpu,
        timed_out: proto.ErrorMessage,
    ) void {
        const out = &gpu.sop_state.out;
        const call = out.pending.call;
        const in_driver = out.wait == .operating and switch (out.pending.request) {
            .create_device, .destroy_device => true,
            else => false,
        };
        if (in_driver) gpu.logDriverStep(@tagName(call)) else {
            const message = timed_out.sop_timed_out;
            switch (message.wait) {
                .return_for_request => log.err(
                    "killing sop, which has been {f} for over {d} ms, holding up {t}",
                    .{ message.operation.named(gpu.config), message.ms, out.pending.request },
                ),
                .reply => log.err(
                    "killing sop, which didn't reply within {d} ms, {f}",
                    .{ message.ms, message.operation.named(gpu.config) },
                ),
                .rest_of_message => log.err(
                    "killing sop, which didn't send the rest of a message within {d} " ++
                        "ms, {f}",
                    .{ message.ms, message.operation.named(gpu.config) },
                ),
            }
            gpu.logX11Wait();
        }
        log.err("{t} timed out, and {f} wasn't called", .{ call, call });
    }

    fn logDriverStep(gpu: *const Gpu, stuck_in: []const u8) void {
        switch (gpu.shared.status.driver_step.load(.monotonic)) {
            // sop is stuck before its device's steps, or outside them
            .none => log.err("killing sop, stuck in {s} before a driver step, {f}", .{
                stuck_in,
                gpu.shared.status.operation.load(.monotonic).named(gpu.config),
            }),
            else => |step| log.err("killing sop, stuck in {s} at the driver step {t}", .{
                stuck_in,
                step,
            }),
        }
        gpu.logX11Wait();
    }

    fn logX11Wait(gpu: *const Gpu) void {
        switch (gpu.shared.status.x11_wait.load(.monotonic)) {
            .none => {},
            else => |wait| log.err("sop is waiting for the X server's reply to {f}", .{wait}),
        }
    }

    /// The socket stays open until sop exits, so that sop, if it gets free,
    /// doesn't start destroying its device while it prints its stack.
    fn killStuckSop(gpu: *Gpu, storage: Storage) void {
        gpu.awaitSopStack();
        gpu.killSop();
        gpu.awaitSopExit();
        gpu.closeAll(storage);
    }

    /// Whether sop exited within timeout of the app's shutdown.
    fn awaitSopDestroyDevice(gpu: *Gpu, timeout: Timeout) bool {
        const exited = gpu.awaitSopHangUp(timeout.pollMs());
        if (!exited) log.err(
            "sop didn't destroy its device and exit within {d} ms of Gpu.deinit",
            .{timeout.millis},
        );
        return exited;
    }

    /// Whether sop exited within timeout_ms, or forever with -1. sop's end of the
    /// socket hangs up when sop exits, unless something else holds it, such as a
    /// child the driver forked, so at the timeout vow checks sop's exit status.
    /// It discards what sop sends meanwhile, so that sop doesn't block on a full
    /// socket.
    fn awaitSopHangUp(gpu: *Gpu, timeout_ms: i32) bool {
        const deadline_ns: ?u64 = if (timeout_ms < 0)
            null
        else
            monotonicNs() + @as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms;
        while (true) {
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.reader.fd, .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            const poll_ms = if (deadline_ns) |deadline| msUntil(deadline) else -1;
            switch (linux.poll(&fds, poll_ms)) {
                .ready => |ready| if (ready == 0) return gpu.sopExitedYet() != null,
                .errno => |e| std.debug.panic("poll of sop's socket failed, errno {d}", .{
                    @backingInt(e),
                }),
            }
            if (fds[0].revents & std.os.linux.POLL.HUP != 0) return true;
            var bytes: [4096]u8 = undefined;
            var received_fds: [linux.max_fds_per_message]std.os.linux.fd_t = undefined;
            switch (linux.recvWithFds(
                gpu.reader.fd,
                &bytes,
                &received_fds,
                std.os.linux.MSG.DONTWAIT,
            )) {
                .received => |received| {
                    for (received_fds[0..received.fds_count]) |received_fd| {
                        linux.close(.flush_unreachable, received_fd);
                    }
                    if (received.size == 0) return true;
                },
                .errno => |e| switch (e) {
                    .AGAIN => {},
                    // sop's end closed with what vow sent unread
                    .CONNRESET => return true,
                    else => std.debug.panic("read from sop failed, errno {d}", .{
                        @backingInt(e),
                    }),
                },
            }
        }
    }

    /// The fds of a reply partway in.
    fn closeReplyFds(gpu: *Gpu) void {
        for (gpu.reply_fds.fds[0..gpu.reply_fds.count]) |fd_| {
            linux.close(.flush_unreachable, fd_);
        }
        gpu.reply_fds.count = 0;
    }

    /// Everything of sop's but its socket, once sop exited or vow left it.
    fn closeAll(gpu: *Gpu, storage: Storage) void {
        gpu.closeReplyFds();
        linux.close(.socket, gpu.reader.fd);
        linux.close(.eventfd, gpu.frame_eventfd);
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
        switch (gpu.state) {
            .unloaded, .no_device => {},
            .created => gpu.state.created.unmap(),
        }
        linux.munmap(gpu.shared_memory);
    }

    pub const stack_wait_ms = 2000;
    pub const exit_wait_ms = 2000;
    /// How often a wait with no deadline, for what sop does at once, checks
    /// whether sop exited with its socket held.
    const exit_check_ms = 1000;
    pub const scan_wait_ms = stuck_sop.scan_wait_ms;

    pub fn logSopStacks(gpu: *const Gpu) void {
        log.err("the app asked for sop's stacks, and the kernel shows this of sop:", .{});
        stuck_sop.logStuckSop(gpu.sop_pid);
    }

    /// A thread stuck in the kernel can keep sop from exiting even after
    /// SIGKILL, so vow waits up to exit_wait_ms and then leaves it.
    fn awaitSopExit(gpu: *Gpu) void {
        if (!gpu.awaitSopHangUp(exit_wait_ms) or gpu.awaitExitAfterHangUp() == null) {
            log.err(
                "sop didn't exit within {d} ms of SIGKILL, so vow leaves it; the " ++
                    "kernel shows this of it:",
                .{exit_wait_ms},
            );
            stuck_sop.logThreads(gpu.sop_pid);
            return;
        }
        reapSop(gpu.sop_pid);
    }

    /// Asks sop to print its stack and exit, and waits up to stack_wait_ms for
    /// it to. A thread stuck in the kernel runs no signal handler, so if sop is
    /// still there, it logs what the kernel shows of sop instead.
    fn awaitSopStack(gpu: *Gpu) void {
        switch (linux.kill(gpu.sop_pid, proto.stack_signal)) {
            .SUCCESS => {},
            .SRCH => return,
            .PERM => return log.err(
                "vow can't ask sop for its stack: the app's credentials changed since " ++
                    "Gpu.init, or a security module denies the signal",
                .{},
            ),
            else => |e| std.debug.panic("kill failed, errno {d}", .{@backingInt(e)}),
        }
        if (!gpu.awaitSopHangUp(stack_wait_ms)) {
            log.err(
                "sop didn't print its stack within {d} ms, and the kernel shows " ++
                    "this of it:",
                .{stack_wait_ms},
            );
            stuck_sop.logStuckSop(gpu.sop_pid);
        }
    }

    fn killSop(gpu: *const Gpu) void {
        switch (linux.kill(gpu.sop_pid, .KILL)) {
            .SUCCESS => {},
            // it exited already
            .SRCH => {},
            .PERM => log.err(
                "vow can't kill sop: the app's credentials changed since Gpu.init, or a " ++
                    "security module denies the signal",
                .{},
            ),
            else => |e| std.debug.panic("kill failed, errno {d}", .{@backingInt(e)}),
        }
    }

    pub fn fd(gpu: *const Gpu) std.os.linux.fd_t {
        return gpu.reader.fd;
    }

    pub fn dispatch(
        gpu: *Gpu,
        storage: Storage,
        err: *DispatchError,
    ) error{DispatchError}!void {
        // sop's late reply would read as an event
        gpu.assertNotTimedOut("dispatch");
        // they'd read as events
        if (gpu.devices_unread != 0) assertApiMisuse(
            "dispatch with {d} of allocDeviceList's devices unread",
            .{gpu.devices_unread},
        );
        // the app's poll saw the fd readable, but a call since can have read what
        // sop sent
        const received = nonBlockingRead(&gpu.reader, &gpu.reply_fds) catch |e| {
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        };
        if (received) gpu.takeBufferedMessages(storage);
    }

    /// Has what vow waits for in the request that's out take up to timeout more.
    fn waitLonger(gpu: *Gpu, timeout: Timeout) void {
        gpu.call = .{ .timeout = timeout, .since_ns = monotonicNs() };
        switch (gpu.sop_state.out.wait) {
            .claiming => |*claiming| claiming.resumed = true,
            .operating => |since_ns| gpu.request_timeout = switch (timeout) {
                .millis => |ms| blk: {
                    const elapsed_ms = (monotonicNs() - since_ns) / std.time.ns_per_ms;
                    break :blk .{ .millis = std.math.cast(u32, elapsed_ms + ms) orelse
                        std.math.maxInt(u32) };
                },
                .infinite => .infinite,
            },
            .waiting_for_ack, .replying => {},
            .unclaimed => unreachable,
        }
    }

    /// The reply to the last request, which comes without fds.
    fn awaitReply(
        gpu: *Gpu,
        storage: Storage,
        comptime Reply: type,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }!Reply {
        const reply, const fds = try gpu.awaitReplyWithFds(storage, Reply);
        if (fds.count != 0) std.debug.panic("sop sent fds with a reply", .{});
        return reply;
    }

    /// Takes the events the reader has whole, after a reply or with none
    /// expected. One cut short has the rest still in the socket, so polling
    /// fd sees it.
    fn takeBufferedMessages(gpu: *Gpu, storage: Storage) void {
        if (gpu.reply_fds.count != 0) std.debug.panic(
            "sop sent {d} fds with no reply",
            .{gpu.reply_fds.count},
        );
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
        timeout: Timeout,
    ) error{LoadVulkanError}!void {
        gpu.assertNotTimedOut("loadVulkan");
        switch (gpu.state) {
            .unloaded => {},
            .no_device, .created => assertApiMisuse("loadVulkan with Vulkan loaded", .{}),
        }
        return gpu.loadVulkanReply(storage, err, .{
            .call = .loadVulkan,
            .request = .load_vulkan,
        }, timeout);
    }

    pub fn loadVulkanResume(
        gpu: *Gpu,
        storage: Storage,
        err: *LoadVulkanError,
        timeout: Timeout,
    ) error{LoadVulkanError}!void {
        const call = gpu.resumes(.loadVulkan, timeout);
        return gpu.loadVulkanReply(storage, err, call, timeout);
    }

    fn loadVulkanReply(
        gpu: *Gpu,
        storage: Storage,
        err: *LoadVulkanError,
        call: Pending,
        timeout: Timeout,
    ) error{LoadVulkanError}!void {
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const reply = gpu.awaitReply(storage, proto.LoadVulkanReply) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        switch (reply) {
            .success => gpu.state = .no_device,
            .err => |failed| {
                return err.set(gpu.config, failed);
            },
        }
    }

    pub fn allocDeviceList(
        gpu: *Gpu,
        storage: Storage,
        err: *AllocDeviceListError,
        timeout: Timeout,
    ) error{AllocDeviceListError}!u32 {
        gpu.assertNotTimedOut("allocDeviceList");
        switch (gpu.state) {
            .no_device, .created => {},
            .unloaded => gpu.assertStateMisuse("allocDeviceList"),
        }
        return gpu.allocDeviceListReply(storage, err, .{
            .call = .allocDeviceList,
            .request = .alloc_device_list,
        }, timeout);
    }

    pub fn allocDeviceListResume(
        gpu: *Gpu,
        storage: Storage,
        err: *AllocDeviceListError,
        timeout: Timeout,
    ) error{AllocDeviceListError}!u32 {
        const call = gpu.resumes(.allocDeviceList, timeout);
        return gpu.allocDeviceListReply(storage, err, call, timeout);
    }

    fn allocDeviceListReply(
        gpu: *Gpu,
        storage: Storage,
        err: *AllocDeviceListError,
        call: Pending,
        timeout: Timeout,
    ) error{AllocDeviceListError}!u32 {
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const reply = gpu.awaitReply(storage, proto.AllocDeviceListReply) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        switch (reply) {
            .success => |count| {
                // the devices follow the reply
                gpu.devices_unread = count;
                if (count == 0) gpu.takeBufferedMessages(storage);
                return count;
            },
            .err => |failed| {
                gpu.takeBufferedMessages(storage);
                return err.set(gpu.config, failed);
            },
        }
    }

    pub fn deallocDeviceList(
        gpu: *Gpu,
        storage: Storage,
        err: *DeallocDeviceListError,
        timeout: Timeout,
    ) error{DeallocDeviceListError}!void {
        gpu.assertNotTimedOut("deallocDeviceList");
        switch (gpu.state) {
            .no_device, .created => {},
            .unloaded => gpu.assertStateMisuse("deallocDeviceList"),
        }
        return gpu.deallocDeviceListSend(storage, err, .{
            .call = .deallocDeviceList,
            .request = .dealloc_device_list,
        }, timeout);
    }

    pub fn deallocDeviceListResume(
        gpu: *Gpu,
        storage: Storage,
        err: *DeallocDeviceListError,
        timeout: Timeout,
    ) error{DeallocDeviceListError}!void {
        const call = gpu.resumes(.deallocDeviceList, timeout);
        return gpu.deallocDeviceListSend(storage, err, call, timeout);
    }

    fn deallocDeviceListSend(
        gpu: *Gpu,
        storage: Storage,
        err: *DeallocDeviceListError,
        call: Pending,
        timeout: Timeout,
    ) error{DeallocDeviceListError}!void {
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
    }

    pub fn readDevice(
        gpu: *Gpu,
        storage: Storage,
        err: *ReadDeviceError,
        timeout: Timeout,
    ) error{ReadDeviceError}!Device {
        gpu.assertNotTimedOut("readDevice");
        gpu.call = .{ .timeout = timeout, .since_ns = monotonicNs() };
        switch (gpu.state) {
            .no_device, .created => {},
            .unloaded => gpu.assertStateMisuse("readDevice"),
        }
        if (gpu.devices_unread == 0) assertApiMisuse("readDevice with every device read", .{});
        const device = gpu.receive(storage, Device) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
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
        timeout: Timeout,
    ) error{CreateDeviceError}!void {
        if (dmabuf_modifiers.len > proto.max_modifier_count) assertApiMisuse(
            "{d} dma-buf modifiers, vow takes at most {d}",
            .{ dmabuf_modifiers.len, proto.max_modifier_count },
        );
        const request: proto.Request = .{ .create_device = .{
            .index = index,
            .modifier_count = @intCast(dmabuf_modifiers.len),
            .explicit_sync = options.explicit_sync,
        } };
        gpu.assertNotTimedOut("createDevice");
        switch (gpu.state) {
            .no_device => {},
            .unloaded, .created => gpu.assertStateMisuse("createDevice"),
        }
        return gpu.createDeviceReply(
            storage,
            err,
            .{ .call = .createDevice, .request = request },
            std.mem.sliceAsBytes(dmabuf_modifiers),
            timeout,
        );
    }

    pub fn createDeviceResume(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateDeviceError,
        timeout: Timeout,
    ) error{CreateDeviceError}!void {
        const call = gpu.resumes(.createDevice, timeout);
        return gpu.createDeviceReply(storage, err, call, &.{}, timeout);
    }

    fn createDeviceReply(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateDeviceError,
        call: Pending,
        body: []const u8,
        timeout: Timeout,
    ) error{CreateDeviceError}!void {
        // a device vow can't map, sop destroys before createDevice fails
        const failure = call.then orelse failure: {
            const reply, const reply_fds = gpu.awaitDeviceReply(
                storage,
                call,
                body,
                timeout,
                proto.CreateDeviceReply,
            ) catch |e| return err.set(gpu.config, gpu.deviceFailure(storage, e));
            const created = switch (reply) {
                .success => |*created| created,
                .err => |failed| {
                    if (reply_fds.count != 0) std.debug.panic(
                        "sop sent {d} fds with a device's failure",
                        .{reply_fds.count},
                    );
                    return err.set(gpu.config, failed);
                },
            };
            break :failure gpu.mapDevice(created, reply_fds) orelse return;
        };
        _ = gpu.awaitDeviceReply(storage, .{
            .call = .createDevice,
            .request = .destroy_device,
            .then = failure,
        }, &.{}, timeout, void) catch |e|
            return err.set(gpu.config, gpu.deviceFailure(storage, e));
        return err.set(gpu.config, .{ .mmap_dma_buf = failure });
    }

    /// Sends a device request, or goes on with the one a call that timed out
    /// left, and returns its reply once the driver is done with it.
    fn awaitDeviceReply(
        gpu: *Gpu,
        storage: Storage,
        call: Pending,
        body: []const u8,
        timeout: Timeout,
        comptime Reply: type,
    ) error{ ReadFailed, WriteFailed, EndOfStream, SopTimedOut, DriverTimedOut }!struct {
        Reply,
        ReplyFds,
    } {
        try gpu.send(storage, call, body, timeout);
        if (gpu.waitingFor() == .waiting_for_ack) try gpu.awaitAck(storage);
        // A timeout here is the driver's, whose step the error names. The
        // receive that took the ack can have taken the reply's start too.
        if (gpu.waitingFor() == .operating and gpu.reader.interface.bufferedLen() == 0) {
            gpu.awaitReadable(storage) catch |e| switch (e) {
                error.SopTimedOut => return error.DriverTimedOut,
                error.EndOfStream => return error.EndOfStream,
            };
        }
        const reply = try gpu.awaitReplyWithFds(storage, Reply);
        gpu.takeBufferedMessages(storage);
        if (Reply == void and reply[1].count != 0) std.debug.panic(
            "sop sent {d} fds with {t}'s reply",
            .{ reply[1].count, call.request },
        );
        return reply;
    }

    fn deviceFailure(
        gpu: *Gpu,
        storage: Storage,
        e: error{ ReadFailed, WriteFailed, EndOfStream, SopTimedOut, DriverTimedOut },
    ) proto.ErrorMessage {
        return switch (e) {
            error.DriverTimedOut => .{ .timed_out = .{
                .ms = gpu.request_timeout.millis,
                .driver_step = gpu.shared.status.driver_step.load(.monotonic),
            } },
            else => |socket_error| gpu.socketFailure(storage, socket_error),
        };
    }

    /// Takes the created device into state, or returns why vow can't map its
    /// buffers.
    fn mapDevice(
        gpu: *Gpu,
        created: *const @FieldType(proto.CreateDeviceReply, "success"),
        reply_fds: ReplyFds,
    ) ?MmapDmaBuf {
        const expected_fds: usize = switch (created.host_memory) {
            .memfd => 0,
            .dma_buf => @intFromBool(gpu.config.layout.buffer_memory_size != 0),
        };
        if (reply_fds.count != expected_fds) std.debug.panic(
            "sop sent {d} fds with a device's reply, not {d}",
            .{ reply_fds.count, expected_fds },
        );
        var buffer_mapping: CreatedDevice.BufferMapping = &.{};
        if (reply_fds.count != 0) {
            defer linux.close(.flush_unreachable, reply_fds.fds[0]);
            buffer_mapping = switch (linux.mmap(
                .shared_rw,
                reply_fds.fds[0],
                gpu.config.layout.buffer_memory_size,
            )) {
                .mapped => |mapped| mapped,
                .errno => |e| return .{ .memory = .buffers, .errno = @backingInt(e) },
            };
        }
        gpu.state = .{ .created = .{
            .host_memory = switch (created.host_memory) {
                .memfd => .memfd,
                .dma_buf => .{ .dma_buf = buffer_mapping },
            },
            .buffer_address = created.buffer_address,
            .window_images = created.window_images,
        } };
        return null;
    }

    pub fn destroyDevice(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyDeviceError,
        timeout: Timeout,
    ) error{DestroyDeviceError}!void {
        gpu.assertNotTimedOut("destroyDevice");
        switch (gpu.state) {
            .created => {},
            .unloaded, .no_device => gpu.assertStateMisuse("destroyDevice"),
        }
        for (storage.windows, 0..) |window, index| if (window != null) assertApiMisuse(
            "destroyDevice while window {s}, which renders with it, is attached",
            .{gpu.config.name(.window, index)},
        );
        for (storage.images, 0..) |image, index| if (image != null) assertApiMisuse(
            "destroyDevice while image {s}, which renders with it, is created",
            .{gpu.config.name(.image, index)},
        );
        gpu.state.created.unmap();
        gpu.state = .no_device;
        return gpu.destroyDeviceReply(storage, err, .{
            .call = .destroyDevice,
            .request = .destroy_device,
        }, timeout);
    }

    pub fn destroyDeviceResume(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyDeviceError,
        timeout: Timeout,
    ) error{DestroyDeviceError}!void {
        const call = gpu.resumes(.destroyDevice, timeout);
        return gpu.destroyDeviceReply(storage, err, call, timeout);
    }

    fn destroyDeviceReply(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyDeviceError,
        call: Pending,
        timeout: Timeout,
    ) error{DestroyDeviceError}!void {
        _ = gpu.awaitDeviceReply(storage, call, &.{}, timeout, void) catch |e|
            return err.set(gpu.config, gpu.deviceFailure(storage, e));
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
            .{gpu.config.name(.window, id)},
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
            .{gpu.config.name(.window, id)},
        );
    }

    /// After a call times out, only its Resume, or deinit, can follow.
    fn assertNotTimedOut(gpu: *const Gpu, comptime call: []const u8) void {
        const out = switch (gpu.sop_state) {
            .out => |*out| out,
            .idle, .serving, .exited => return,
        };
        assertApiMisuse(
            call ++ " after {t} timed out, which only {f}, or deinit, can follow",
            .{ out.pending.call, out.pending.call },
        );
    }

    /// The request of call, which timed out, given up to timeout more.
    fn resumes(gpu: *Gpu, comptime call: Call, timeout: Timeout) Pending {
        const name = std.fmt.comptimePrint("{f}", .{call});
        const out = switch (gpu.sop_state) {
            .out => |*out| out,
            .idle, .serving, .exited => assertApiMisuse(name ++ " with no call timed out", .{}),
        };
        if (out.pending.call != call) assertApiMisuse(
            name ++ " after {t} timed out, which only {f}, or deinit, can follow",
            .{ out.pending.call, out.pending.call },
        );
        gpu.waitLonger(timeout);
        return out.pending;
    }

    /// Whether window id's detach timed out, so it takes no frame.
    fn detaching(gpu: *const Gpu, id: u32) bool {
        const out = switch (gpu.sop_state) {
            .out => |*out| out,
            .idle, .serving, .exited => return false,
        };
        return switch (out.pending.request) {
            .detach_window, .detach_destroyed_window => |detached| detached == id,
            else => false,
        };
    }

    fn waitingFor(gpu: *const Gpu) ?std.meta.Tag(Wait) {
        return switch (gpu.sop_state) {
            .out => |out| out.wait,
            .idle, .serving, .exited => null,
        };
    }

    /// For a call made in a state it isn't valid in.
    fn assertStateMisuse(gpu: *const Gpu, comptime call: []const u8) noreturn {
        switch (gpu.state) {
            .unloaded => assertApiMisuse(call ++ " before loadVulkan", .{}),
            .no_device => assertApiMisuse(call ++ " with no device", .{}),
            .created => assertApiMisuse(call ++ " with a device created", .{}),
        }
    }

    /// Writes the request and body to the writer, then sends them once vow
    /// claims sop. For the request that's out, goes on where it stopped.
    fn send(
        gpu: *Gpu,
        storage: Storage,
        call: Pending,
        body: []const u8,
        timeout: Timeout,
    ) error{ WriteFailed, ReadFailed, EndOfStream, SopTimedOut }!void {
        // they'd read as the request's ack
        if (gpu.devices_unread != 0) assertApiMisuse(
            "the request {t} with {d} of allocDeviceList's devices unread",
            .{ call.request, gpu.devices_unread },
        );
        gpu.call = .{ .timeout = timeout, .since_ns = monotonicNs() };
        switch (gpu.sop_state) {
            .idle => gpu.start(call, body, null),
            .serving => |last| gpu.start(call, body, last),
            .out => |*out| if (std.meta.activeTag(out.pending.request) !=
                std.meta.activeTag(call.request) or body.len != 0) std.debug.panic(
                "vow sent {t} with {t} out",
                .{ call.request, out.pending.request },
            ),
            // Shared.owner can still have sop in what it was doing
            .exited => return error.EndOfStream,
        }
        const out = &gpu.sop_state.out;
        switch (out.wait) {
            .unclaimed, .claiming => {},
            .waiting_for_ack, .operating, .replying => return,
        }
        try gpu.claimSop(storage);
        gpu.request_timeout = timeout;
        try gpu.writer.interface.flush();
        if (proto.Request.replies(out.pending.request)) {
            out.wait = .waiting_for_ack;
        } else {
            const served = out.pending.request;
            gpu.sop_state = .{ .serving = served };
        }
    }

    /// Copies the request and body to the writer, so the app's body can go
    /// once the call returns.
    fn start(gpu: *Gpu, call: Pending, body: []const u8, serving: ?proto.Request) void {
        const writer = &gpu.writer.interface;
        if (writer.end != 0) std.debug.panic("vow's writer has {d} bytes unsent", .{writer.end});
        // sop_write_buffer_size fits them, so neither drains
        call.request.write(writer) catch unreachable;
        writer.writeAll(body) catch unreachable;
        gpu.sop_state = .{ .out = .{ .pending = call, .wait = .{ .unclaimed = serving } } };
    }

    /// Moves Shared.owner from idle to request, once sop returns to its main
    /// loop from what it's doing. A claim that timed out goes on where it was.
    fn claimSop(gpu: *Gpu, storage: Storage) error{ ReadFailed, EndOfStream, SopTimedOut }!void {
        const owner = &gpu.shared.status.owner;
        const wait = &gpu.sop_state.out.wait;
        while (true) {
            switch (wait.*) {
                .unclaimed => |serving| switch (owner.load(.acquire)) {
                    .idle => {
                        if (owner.cmpxchgStrong(.idle, .request, .acq_rel, .acquire) == null) {
                            return;
                        }
                        continue;
                    },
                    // sop sends returned once it sees the wanted mark, even if it
                    // sets idle before vow loads the owner again
                    inline .operating, .request => |from| {
                        if (owner.cmpxchgStrong(
                            from,
                            if (from == .operating)
                                .operating_return_wanted
                            else
                                .request_return_wanted,
                            .acq_rel,
                            .acquire,
                        ) != null) continue;
                        wait.* = .{ .claiming = .{
                            .wanted = if (from == .operating) .returned else .{
                                .header = .ofRequest(.released, std.meta.activeTag(
                                    serving orelse std.debug.panic(
                                        "sop serves a request with vow serving none",
                                        .{},
                                    ),
                                )),
                            },
                            .operating = gpu.sopOperating(),
                            .served = serving,
                        } };
                    },
                    .operating_return_wanted, .request_return_wanted, _ => |wanted| {
                        std.debug.panic("sop's owner is {f} with vow waiting for nothing", .{wanted});
                    },
                },
                .claiming => {},
                .waiting_for_ack, .operating, .replying => unreachable,
            }
            try gpu.awaitHeader(storage, wait.claiming.wanted);
            wait.* = .{ .unclaimed = null };
        }
    }

    fn sopOperating(gpu: *const Gpu) Operating {
        const operation = gpu.shared.status.operation.load(.acquire);
        return .{
            .operation = operation,
            .since_ns = gpu.shared.status.operation_since_ns.load(.monotonic),
        };
    }

    /// The timeout of what sop is doing, which counts from when sop started
    /// it, or null if it has none. served is the request vow sent last.
    fn operationTimeout(
        storage: Storage,
        operation: proto.Operation,
        served: ?proto.Request,
    ) ?Timeout {
        return switch (operation.kind) {
            // about to take a request vow sent, or starting
            .idle, .start => null,
            .request => {
                const request = std.enums.fromInt(proto.RequestTag, operation.index) orelse
                    std.debug.panic("sop is in unknown request {d}", .{operation.index});
                const last = served orelse std.debug.panic(
                    "sop is {f} with vow serving none",
                    .{operation},
                );
                if (std.meta.activeTag(last) != request) std.debug.panic(
                    "sop is {f}, but vow sent {t} last",
                    .{ operation, last },
                );
                return switch (last) {
                    // sop can finish the draw in its request
                    .draw_image => |id| storage.draw_timeouts[id],
                    // vow has its reply, or it's done fast
                    else => null,
                };
            },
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
            .free_retired_window => indexedTimeout(storage.window_retire_timeouts, operation),
            .finish_image_draw => indexedTimeout(storage.draw_timeouts, operation),
            .free_retired_image => indexedTimeout(storage.image_retire_timeouts, operation),
            // the display server's, or before sop knows which windows' submits
            // it's for
            .display_messages, .read_frame_eventfd, .read_release_eventfd => null,
            .hang_up => std.debug.panic(
                "sop is destroying its device with vow claiming it",
                .{},
            ),
        };
    }

    fn indexedTimeout(timeouts: []const Timeout, operation: proto.Operation) Timeout {
        if (operation.index >= timeouts.len) std.debug.panic(
            "sop is {f}, but the configuration has {d}",
            .{ operation, timeouts.len },
        );
        return timeouts[operation.index];
    }

    /// Polls sop's socket until it's readable, or until what vow waits for sop
    /// to finish times out, which leaves sop_state as it is, for the call to
    /// resume. sop's end of the socket hangs up when sop exits, unless
    /// something else holds it, such as a child the driver forked, so a wait
    /// that ends checks whether sop exited, and if so ends as if the socket
    /// had hung up.
    fn awaitReadable(gpu: *Gpu, storage: Storage) error{ SopTimedOut, EndOfStream }!void {
        while (true) {
            const deadline_ns: ?u64 = switch (gpu.sop_state) {
                // the rest of what sop is sending
                .idle, .serving, .exited => gpu.call.timeout.deadlineNs(gpu.call.since_ns),
                .out => |*out| switch (out.wait) {
                    // sop acks from its main loop, at once
                    .unclaimed, .waiting_for_ack => null,
                    .claiming => |*claiming| deadline: {
                        const ending = claiming.ending(storage, gpu.call);
                        break :deadline ending.timeout.deadlineNs(ending.since_ns);
                    },
                    .operating => |since_ns| gpu.request_timeout.deadlineNs(since_ns),
                    .replying => gpu.call.timeout.deadlineNs(gpu.call.since_ns),
                },
            };
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.reader.fd, .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            const poll_ms: i32 = if (deadline_ns) |deadline|
                msUntil(deadline)
            else
                exit_check_ms;
            switch (linux.poll(&fds, poll_ms)) {
                .ready => |ready| if (ready != 0) return,
                .errno => |e| std.debug.panic("poll failed, errno {d}", .{@backingInt(e)}),
            }
            if (deadline_ns) |deadline| if (monotonicNs() < deadline) continue;
            if (gpu.sopExitedYet() != null) return error.EndOfStream;
            if (deadline_ns == null) continue;
            if (gpu.sop_state == .out) switch (gpu.sop_state.out.wait) {
                .unclaimed, .waiting_for_ack => unreachable,
                .operating, .replying => {},
                // sop can go from one operation to the next before it returns
                .claiming => |*claiming| if (claiming.resumed) {
                    claiming.operating = gpu.sopOperating();
                } else {
                    const now = gpu.sopOperating();
                    // sop stores the time before the operation, so an earlier
                    // load can pair the last operation with the next one's time
                    if (now.since_ns != claiming.operating.since_ns or
                        now.operation != claiming.operating.operation)
                    {
                        claiming.operating = now;
                        continue;
                    }
                },
            };
            return error.SopTimedOut;
        }
    }

    /// Takes a T once all of it came, so that a wait that times out leaves what
    /// came of it in the reader, for a later call to take.
    fn receive(
        gpu: *Gpu,
        storage: Storage,
        comptime T: type,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }!T {
        comptime std.debug.assert(proto.maxPayloadSize(T) == @sizeOf(T));
        var fixed: std.Io.Reader = .fixed(try gpu.peek(storage, @sizeOf(T)));
        const value = proto.readPayload(T, &fixed) catch unreachable;
        gpu.reader.interface.toss(@sizeOf(T));
        return value;
    }

    /// The next size bytes from sop, once they all came.
    fn peek(
        gpu: *Gpu,
        storage: Storage,
        size: usize,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }![]const u8 {
        while (gpu.reader.interface.bufferedLen() < size) try gpu.receiveMore(storage);
        return gpu.reader.interface.buffered()[0..size];
    }

    /// Receives more from sop, polling to the wait's deadline while sop's
    /// socket is empty.
    fn receiveMore(gpu: *Gpu, storage: Storage) error{ ReadFailed, EndOfStream, SopTimedOut }!void {
        while (!try nonBlockingRead(&gpu.reader, &gpu.reply_fds)) try gpu.awaitReadable(storage);
    }

    /// Whether e is a timeout, which leaves the request out, or sop's end of
    /// the socket closing, which happens only when sop exits, and how.
    fn socketFailure(
        gpu: *Gpu,
        storage: Storage,
        e: error{ ReadFailed, WriteFailed, EndOfStream, SopTimedOut },
    ) proto.ErrorMessage {
        const exit = switch (e) {
            error.EndOfStream => gpu.sopExit(),
            error.SopTimedOut => return gpu.timeOutMessage(storage),
            error.ReadFailed => switch (gpu.reader.errno) {
                // with what the app sent still unread
                .CONNRESET => gpu.sopExit(),
                else => |errno| std.debug.panic(
                    "read from sop failed, errno {d}",
                    .{errno},
                ),
            },
            error.WriteFailed => switch (gpu.writer.errno) {
                .PIPE, .CONNRESET => gpu.sopExit(),
                else => |errno| std.debug.panic("send to sop failed, errno {d}", .{errno}),
            },
        };
        gpu.closeReplyFds();
        gpu.sop_state = .exited;
        return .{ .sop_exited = exit };
    }

    /// What vow waits for sop to finish, which took longer than its timeout.
    /// Part of an event in the reader, or a reply partway in, is the rest of a
    /// message, which only the receive timeout bounds.
    fn timeOutMessage(gpu: *const Gpu, storage: Storage) proto.ErrorMessage {
        if (gpu.reader.interface.bufferedLen() != 0) return gpu.restOfMessageTimedOut();
        const out = switch (gpu.sop_state) {
            .out => |*out| out,
            .idle, .serving => return gpu.restOfMessageTimedOut(),
            .exited => std.debug.panic("sop timed out after it exited", .{}),
        };
        return switch (out.wait) {
            .claiming => |*claiming| .{ .sop_timed_out = .{
                .operation = claiming.operating.operation,
                .ms = claiming.ending(storage, gpu.call).timeout.millis,
                .wait = .return_for_request,
            } },
            .operating => .{ .sop_timed_out = .{
                .operation = requestOperation(out.pending.request),
                .ms = gpu.request_timeout.millis,
                .wait = .reply,
            } },
            .waiting_for_ack, .replying => gpu.restOfMessageTimedOut(),
            .unclaimed => unreachable,
        };
    }

    /// Only for a wait that the call's own timeout ended, which is finite. A
    /// call with an infinite timeout can still time out claiming sop, at its
    /// operation's timeout.
    fn restOfMessageTimedOut(gpu: *const Gpu) proto.ErrorMessage {
        return .{ .sop_timed_out = .{
            .operation = gpu.shared.status.operation.load(.monotonic),
            .ms = gpu.call.timeout.millis,
            .wait = .rest_of_message,
        } };
    }

    /// How sop exited, once its end of the socket closed. deinit reaps it.
    fn sopExit(gpu: *const Gpu) SopExit {
        return gpu.awaitExitAfterHangUp() orelse .{ .not_exited_ms = exit_wait_ms };
    }

    /// How sop exited, waiting up to exit_wait_ms, since sop's end of the
    /// socket closes as sop exits. A thread stuck in the kernel can keep sop
    /// from exiting.
    fn awaitExitAfterHangUp(gpu: *const Gpu) ?SopExit {
        const deadline_ns = monotonicNs() + exit_wait_ms * std.time.ns_per_ms;
        while (true) {
            if (gpu.sopExitedYet()) |exit| return exit;
            if (monotonicNs() >= deadline_ns) return null;
            const interval: std.os.linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
            switch (std.os.linux.errno(std.os.linux.nanosleep(&interval, null))) {
                .SUCCESS, .INTR => {},
                else => |e| std.debug.panic("nanosleep failed, errno {d}", .{@backingInt(e)}),
            }
        }
    }

    /// How sop exited, without blocking, or null if it hasn't.
    fn sopExitedYet(gpu: *const Gpu) ?SopExit {
        return switch (linux.waitidPid(.nohang, gpu.sop_pid, .keep)) {
            .exit => |exit| sopExitOf(exit),
            .running => null,
            .errno => |e| waitidFailed(e),
        };
    }

    fn sopExitOf(exit: linux.ProcessExit) SopExit {
        return switch (exit) {
            .exited => |code| .{ .code = code },
            .killed => |signal| .{ .signal = @backingInt(signal) },
            .dumped => |signal| .{ .signal_core_dumped = @backingInt(signal) },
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
        timeout: Timeout,
    ) error{AttachWindowError}!void {
        const request: proto.Request = .{ .attach_window = .{
            .index = id,
            .handle = switch (window.handle) {
                inline else => |handle| handle,
            },
            .width = window.width,
            .height = window.height,
        } };
        gpu.assertNotTimedOut("attachWindow");
        try gpu.prepareAttach(storage, err, id, window);
        return gpu.attachWindowReply(storage, err, .{
            .call = .attachWindow,
            .request = request,
        }, timeout);
    }

    pub fn attachWindowResume(
        gpu: *Gpu,
        storage: Storage,
        err: *AttachWindowError,
        timeout: Timeout,
    ) error{AttachWindowError}!void {
        const call = gpu.resumes(.attachWindow, timeout);
        return gpu.attachWindowReply(storage, err, call, timeout);
    }

    fn attachWindowReply(
        gpu: *Gpu,
        storage: Storage,
        err: *AttachWindowError,
        call: Pending,
        timeout: Timeout,
    ) error{AttachWindowError}!void {
        const id = call.request.attach_window.index;
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const reply = gpu.awaitReply(storage, proto.AttachWindowReply) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        switch (reply) {
            .success => |path| {
                storage.windows[id] = .{ .presenting = path };
            },
            .err => |failed| {
                if (storage.wayland_windows) |windows| {
                    windows[id].setBuffers(.none);
                }
                return err.set(gpu.config, failed);
            },
        }
    }

    fn prepareAttach(
        gpu: *Gpu,
        storage: Storage,
        err: *AttachWindowError,
        id: u32,
        window: Window,
    ) error{AttachWindowError}!void {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("attachWindow"),
        }
        if (storage.windows[id] != null) assertApiMisuse(
            "attachWindow of window {s}, which is attached",
            .{gpu.config.name(.window, id)},
        );
        if (window.width == 0 or window.height == 0) assertApiMisuse(
            "attachWindow of window {s} at {d}x{d}, with no pixels",
            .{ gpu.config.name(.window, id), window.width, window.height },
        );
        if (!proto.framesFit(window.width, window.height, gpu.config.window_buffering.count(u8))) {
            return err.set(gpu.config, .{ .too_large = .{
                .width = window.width,
                .height = window.height,
                .frame_count = gpu.config.window_buffering.count(u8),
            } });
        }
        var message: proto.ErrorMessage = undefined;
        gpu.newImages(storage, id, window.width, window.height, &message) catch
            return err.set(gpu.config, message);
    }

    pub const DetachOptions = struct {
        /// X11 only: display reported the window destroyed. sop drops the frame in
        /// flight, because display never reports it shown.
        destroyed: bool = false,
        /// How long sop can take to free the window's renderer once the GPU is
        /// done with it. A call that waits for sop to free it fails with
        /// timed_out once it passes.
        retire_timeout: Timeout = .default,
    };

    pub fn detachWindow(
        gpu: *Gpu,
        storage: Storage,
        err: *DetachWindowError,
        id: u32,
        options: DetachOptions,
        timeout: Timeout,
    ) error{DetachWindowError}!void {
        const request: proto.Request = if (options.destroyed)
            .{ .detach_destroyed_window = id }
        else
            .{ .detach_window = id };
        gpu.assertNotTimedOut("detachWindow");
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("detachWindow"),
        }
        const attached = gpu.attachedWindow(storage, id, "detachWindow");
        if (options.destroyed and storage.wayland_windows != null) assertApiMisuse(
            "detachWindow of window {s} as destroyed, on Wayland",
            .{gpu.config.name(.window, id)},
        );
        if (!options.destroyed and attached.frame == .in_flight) assertApiMisuse(
            "detachWindow of window {s} while its frame is in flight",
            .{gpu.config.name(.window, id)},
        );
        storage.window_retire_timeouts[id] = options.retire_timeout;
        return gpu.detachWindowReply(storage, err, .{
            .call = .detachWindow,
            .request = request,
        }, timeout);
    }

    pub fn detachWindowResume(
        gpu: *Gpu,
        storage: Storage,
        err: *DetachWindowError,
        timeout: Timeout,
    ) error{DetachWindowError}!void {
        const call = gpu.resumes(.detachWindow, timeout);
        return gpu.detachWindowReply(storage, err, call, timeout);
    }

    fn detachWindowReply(
        gpu: *Gpu,
        storage: Storage,
        err: *DetachWindowError,
        call: Pending,
        timeout: Timeout,
    ) error{DetachWindowError}!void {
        const id = switch (call.request) {
            .detach_window, .detach_destroyed_window => |id| id,
            else => unreachable,
        };
        gpu.send(storage, call, &.{}, timeout) catch |e| {
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        };
        gpu.awaitReply(storage, void) catch |e| {
            return err.set(gpu.config, gpu.socketFailure(storage, e));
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
        options: ResizeWindowOptions,
        timeout: Timeout,
    ) error{ResizeWindowError}!void {
        const request: proto.Request = .{ .resize_window = .{
            .index = id,
            .width = width,
            .height = height,
        } };
        gpu.assertNotTimedOut("resizeWindow");
        try gpu.prepareResize(storage, err, id, width, height, options.retire_timeout);
        return gpu.resizeWindowReply(storage, err, .{
            .call = .resizeWindow,
            .request = request,
        }, timeout);
    }

    pub fn resizeWindowResume(
        gpu: *Gpu,
        storage: Storage,
        err: *ResizeWindowError,
        timeout: Timeout,
    ) error{ResizeWindowError}!void {
        const call = gpu.resumes(.resizeWindow, timeout);
        return gpu.resizeWindowReply(storage, err, call, timeout);
    }

    fn resizeWindowReply(
        gpu: *Gpu,
        storage: Storage,
        err: *ResizeWindowError,
        call: Pending,
        timeout: Timeout,
    ) error{ResizeWindowError}!void {
        const id = call.request.resize_window.index;
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const reply = gpu.awaitReply(storage, proto.ResizeWindowReply) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        const slot = &storage.windows[id].?.frame;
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
                return err.set(gpu.config, failed);
            },
        }
    }

    fn prepareResize(
        gpu: *Gpu,
        storage: Storage,
        err: *ResizeWindowError,
        id: u32,
        width: u16,
        height: u16,
        timeout: Timeout,
    ) error{ResizeWindowError}!void {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("resizeWindow"),
        }
        _ = gpu.attachedWindow(storage, id, "resizeWindow");
        if (width == 0 or height == 0) assertApiMisuse(
            "resizeWindow of window {s} to {d}x{d}, with no pixels",
            .{ gpu.config.name(.window, id), width, height },
        );
        if (!proto.framesFit(width, height, gpu.config.window_buffering.count(u8))) {
            return err.set(gpu.config, .{ .too_large = .{
                .width = width,
                .height = height,
                .frame_count = gpu.config.window_buffering.count(u8),
            } });
        }
        var message: proto.ErrorMessage = undefined;
        gpu.newImages(storage, id, width, height, &message) catch
            return err.set(gpu.config, message);
        storage.window_retire_timeouts[id] = timeout;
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
        if (gpu.state.created.window_images != .shm) return;
        // sop's renderer has the frames' memory
        if (gpu.state.created.host_memory == .dma_buf) return;
        const size = proto.framesMemfdSize(width, height, gpu.config.window_buffering.count(u8));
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
        timeout: Timeout,
    ) error{NewWindowImagesError}!?WindowImages {
        gpu.assertNotTimedOut("newWindowImages");
        const device = switch (gpu.state) {
            .created => &gpu.state.created,
            .unloaded, .no_device => {
                gpu.assertStateMisuse("newWindowImages");
            },
        };
        return gpu.windowImages(storage, err, .{
            .call = .newWindowImages,
            .request = if (device.window_images != .shm)
                .{ .window_images = id }
            else
                .{ .window_frames = id },
        }, timeout);
    }

    pub fn newWindowImagesResume(
        gpu: *Gpu,
        storage: Storage,
        err: *NewWindowImagesError,
        timeout: Timeout,
    ) error{NewWindowImagesError}!?WindowImages {
        const call = gpu.resumes(.newWindowImages, timeout);
        return gpu.windowImages(storage, err, call, timeout);
    }

    /// The window's buffers stay new_images.pending until the reply, so a call
    /// that resumes gets to its request again.
    fn windowImages(
        gpu: *Gpu,
        storage: Storage,
        err: *NewWindowImagesError,
        call: Pending,
        timeout: Timeout,
    ) error{NewWindowImagesError}!?WindowImages {
        const device = &gpu.state.created;
        const id = switch (call.request) {
            .window_images, .window_frames => |id| id,
            else => unreachable,
        };
        const windows = if (storage.wayland_windows) |windows| windows else return null;
        const window = &windows[id];
        const new_images = switch (window.buffers) {
            .new_images => |*new_images| new_images,
            .none, .set => return null,
        };
        if (device.window_images == .shm) {
            const memfd, const size = switch (device.host_memory) {
                .memfd => .{ storage.window_memfds[id], window.memfd_size },
                .dma_buf => .{
                    switch (new_images.*) {
                        .pending => try gpu.receiveWindowFrames(
                            storage,
                            err,
                            call,
                            window,
                            timeout,
                        ),
                        .frames_fd => |frames_fd| frames_fd,
                        .dmabufs => unreachable,
                    },
                    proto.framesMemfdSize(
                        window.width,
                        window.height,
                        gpu.config.window_buffering.count(u8),
                    ),
                },
            };
            const offsets = gpu.shared.windowImages(id).offsets;
            const frame_size = proto.frameSize(window.width, window.height);
            for (offsets, 0..) |*offset, index| offset.* = frame_size * @as(u32, @intCast(index));
            return .{
                .width = window.width,
                .height = window.height,
                .memory = .{ .shm = .{
                    .memfd = memfd,
                    .size = size,
                    .stride = proto.frameStride(window.width),
                    .offsets = offsets,
                } },
            };
        }
        const fds = switch (new_images.*) {
            .pending => try gpu.receiveWindowImages(
                storage,
                err,
                call,
                id,
                timeout,
            ),
            .dmabufs => |fds| fds,
            .frames_fd => unreachable,
        };
        const slots = gpu.shared.windowImages(id);
        return .{
            .width = window.width,
            .height = window.height,
            .memory = .{ .dmabuf = .{
                .fds = fds[0..gpu.config.window_buffering.count(u8)],
                .modifiers = slots.modifiers,
                .offsets = slots.offsets,
                .strides = slots.strides,
                .timelines = fds[gpu.config.window_buffering.count(u8)..],
            } },
        };
    }

    /// The images' fds then their timelines', which the window's new images
    /// keep.
    fn receiveWindowImages(
        gpu: *Gpu,
        storage: Storage,
        err: *NewWindowImagesError,
        call: Pending,
        id: u32,
        timeout: Timeout,
    ) error{NewWindowImagesError}![]std.os.linux.fd_t {
        const explicit_sync = gpu.state.created.window_images == .dmabuf_explicit_sync;
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const count = gpu.config.window_buffering.count(u8);
        const reply, const reply_fds = gpu.awaitReplyWithFds(storage, proto.WindowImagesReply) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const received = reply_fds.fds[0..reply_fds.count];
        gpu.takeBufferedMessages(storage);
        const expected_fds: usize = switch (reply) {
            .success => if (explicit_sync) 2 * count else count,
            .err => 0,
        };
        if (received.len != expected_fds) std.debug.panic(
            "sop sent {d} fds with a window's images reply, not {d}",
            .{ received.len, expected_fds },
        );
        switch (reply) {
            .success => {
                const fds = storage.wayland_image_fds[2 * count * id ..][0..received.len];
                @memcpy(fds, received);
                storage.wayland_windows.?[id].buffers = .{ .new_images = .{ .dmabufs = fds } };
                return fds;
            },
            .err => |failed| {
                return err.set(gpu.config, failed);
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
        call: Pending,
        window: *WaylandWindow,
        timeout: Timeout,
    ) error{NewWindowImagesError}!std.os.linux.fd_t {
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const reply, const reply_fds = gpu.awaitReplyWithFds(storage, proto.WindowFramesReply) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const fds = reply_fds.fds;
        const fds_count = reply_fds.count;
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
                return err.set(gpu.config, failed);
            },
        }
    }

    /// Waits for the reply to the last request, after its ack if that's still
    /// to come, taking the events that come before them, and returns it with
    /// the fds that came with it, which the caller then owns. Until the rest of
    /// a reply comes, what came of it stays in the reader, and its fds in
    /// reply_fds, for a call that resumes to take.
    fn awaitReplyWithFds(
        gpu: *Gpu,
        storage: Storage,
        comptime Reply: type,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }!struct { Reply, ReplyFds } {
        const out = &gpu.sop_state.out;
        switch (out.wait) {
            .waiting_for_ack => try gpu.awaitAck(storage),
            .operating, .replying => {},
            .unclaimed, .claiming => std.debug.panic("vow awaits a reply with sop {t}", .{out.wait}),
        }
        const request = std.meta.activeTag(out.pending.request);
        if (out.wait == .operating) {
            try gpu.awaitHeader(storage, .{ .header = .ofRequest(.reply, request) });
            out.wait = .replying;
        }
        const reply = while (true) {
            var buffered: std.Io.Reader = .fixed(gpu.reader.interface.buffered());
            const reply = proto.readPayload(Reply, &buffered) catch |e| switch (e) {
                error.EndOfStream => {
                    try gpu.receiveMore(storage);
                    continue;
                },
                error.ReadFailed => unreachable,
            };
            gpu.reader.interface.toss(buffered.seek);
            break reply;
        };
        const fds = gpu.reply_fds;
        gpu.reply_fds.count = 0;
        const served = out.pending.request;
        gpu.sop_state = .{ .serving = served };
        return .{ reply, fds };
    }

    /// Waits for the last request's ack, from which sop takes the request's
    /// timeout. No timeout bounds the ack: vow claimed sop in its main loop,
    /// so it acks at once.
    fn awaitAck(gpu: *Gpu, storage: Storage) error{ ReadFailed, EndOfStream, SopTimedOut }!void {
        const out = &gpu.sop_state.out;
        const ack: proto.Header = .ofRequest(.ack, std.meta.activeTag(out.pending.request));
        try gpu.awaitHeader(storage, .{ .header = ack });
        out.wait = .{ .operating = monotonicNs() };
    }

    /// Waits for the wanted ack, reply, released, or returned, taking the events
    /// before it. A reply's fds come with its header, into reply_fds.
    fn awaitHeader(
        gpu: *Gpu,
        storage: Storage,
        wanted: Wanted,
    ) error{ ReadFailed, EndOfStream, SopTimedOut }!void {
        const reader = &gpu.reader.interface;
        while (true) {
            const header = parseHeader((try gpu.peek(storage, 1))[0]);
            switch (header.kind) {
                .ack, .reply, .released, .returned => {
                    if (!wanted.matches(header)) std.debug.panic(
                        "sop sent {f} where vow waited for {f}",
                        .{ header, wanted },
                    );
                    reader.toss(1);
                    return;
                },
                .frame_failed, .image_drawn => {
                    const event = try gpu.peek(storage, proto.event_size);
                    takeEvent(storage, header, event[1..proto.event_size]);
                    reader.toss(proto.event_size);
                },
            }
        }
    }

    pub fn setWindowBuffers(
        gpu: *Gpu,
        storage: Storage,
        err: *SetWindowBuffersError,
        id: u32,
        buffers: WindowBuffers,
        timeout: Timeout,
    ) error{SetWindowBuffersError}!void {
        gpu.assertNotTimedOut("setWindowBuffers");
        const count = gpu.config.window_buffering.count(u8);
        if (buffers.ids.len != count) assertApiMisuse(
            "setWindowBuffers with {d} buffers, for {d} images",
            .{ buffers.ids.len, count },
        );
        if (buffers.explicit_sync) |*sync| if (sync.timelines.len != count) assertApiMisuse(
            "setWindowBuffers with {d} timelines, for {d} images",
            .{ sync.timelines.len, count },
        );
        gpu.prepareWindowBuffers(storage, id, buffers);
        const slots = gpu.shared.windowImages(id);
        @memcpy(slots.buffers, buffers.ids);
        if (buffers.explicit_sync) |*sync| @memcpy(slots.timelines, sync.timelines);
        return gpu.windowBuffersSend(storage, err, .{
            .call = .setWindowBuffers,
            .request = .{ .window_buffers = .{
                .index = id,
                .syncobj_surface = if (buffers.explicit_sync) |*sync| sync.surface else 0,
            } },
        }, timeout);
    }

    pub fn setWindowBuffersResume(
        gpu: *Gpu,
        storage: Storage,
        err: *SetWindowBuffersError,
        timeout: Timeout,
    ) error{SetWindowBuffersError}!void {
        const call = gpu.resumes(.setWindowBuffers, timeout);
        return gpu.windowBuffersSend(storage, err, call, timeout);
    }

    fn windowBuffersSend(
        gpu: *Gpu,
        storage: Storage,
        err: *SetWindowBuffersError,
        call: Pending,
        timeout: Timeout,
    ) error{SetWindowBuffersError}!void {
        gpu.send(storage, call, &.{}, timeout) catch |e| {
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        };
    }

    fn prepareWindowBuffers(gpu: *Gpu, storage: Storage, id: u32, buffers: WindowBuffers) void {
        const device = switch (gpu.state) {
            .created => &gpu.state.created,
            .unloaded, .no_device => {
                gpu.assertStateMisuse("setWindowBuffers");
            },
        };
        const windows = storage.wayland_windows orelse assertApiMisuse(
            "setWindowBuffers of window {s} off Wayland",
            .{gpu.config.name(.window, id)},
        );
        const window = &windows[id];
        if (window.buffers != .new_images) assertApiMisuse(
            "setWindowBuffers for window {s}, which has no new images",
            .{gpu.config.name(.window, id)},
        );
        const explicit_sync = device.window_images == .dmabuf_explicit_sync;
        if ((buffers.explicit_sync != null) != explicit_sync) assertApiMisuse(
            "setWindowBuffers for window {s} {s} explicit sync, but its images came {s} timelines",
            .{
                gpu.config.name(.window, id),
                if (buffers.explicit_sync != null) "with" else "without",
                if (explicit_sync) "with" else "without",
            },
        );
        window.setBuffers(.set);
    }

    /// Whether windows' images come with timelines, so that setWindowBuffers
    /// takes explicit_sync. False until createDevice succeeds.
    pub fn windowImagesHaveTimelines(gpu: *const Gpu) bool {
        return switch (gpu.state) {
            .created => |*device| device.window_images == .dmabuf_explicit_sync,
            .unloaded, .no_device => false,
        };
    }

    pub fn releaseWindowBuffer(gpu: *Gpu, storage: Storage, id: u32, index: u32) void {
        const device = switch (gpu.state) {
            .created => &gpu.state.created,
            .unloaded, .no_device => {
                gpu.assertStateMisuse("releaseWindowBuffer");
            },
        };
        if (device.window_images == .dmabuf_explicit_sync) assertApiMisuse(
            "releaseWindowBuffer of window {s}, whose buffers' release points stand in for it",
            .{gpu.config.name(.window, id)},
        );
        if (index >= gpu.config.window_buffering.count(u8)) assertApiMisuse(
            "releaseWindowBuffer of window {s}'s buffer {d}, but windows have {d}",
            .{ gpu.config.name(.window, id), index, gpu.config.window_buffering.count(u8) },
        );
        if (storage.wayland_windows == null) assertApiMisuse(
            "releaseWindowBuffer of window {s} off Wayland",
            .{gpu.config.name(.window, id)},
        );
        _ = gpu.attachedWindow(storage, id, "releaseWindowBuffer");
        // seq_cst, with sop's store to release_wanted then load of released:
        // one of the two sees the other's store
        const released = &gpu.shared.windowImages(id).released[index];
        if (isSet(released.swap(.set, .seq_cst))) assertApiMisuse(
            "releaseWindowBuffer of window {s}'s buffer {d}, which isn't in use",
            .{ gpu.config.name(.window, id), index },
        );
        const sync = &gpu.shared.window_syncs[id];
        if (isSet(sync.release_wanted.swap(.clear, .seq_cst))) gpu.wakeSop();
    }

    pub fn presenting(gpu: *const Gpu, storage: ConstStorage, id: u32) Presenting {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("presenting"),
        }
        return gpu.attachedWindowConst(storage, id, "presenting").presenting;
    }

    pub fn windowReady(gpu: *const Gpu, storage: ConstStorage, id: u32) bool {
        const window = if (storage.windows[id]) |*window| window else return false;
        if (gpu.detaching(id)) return false;
        switch (window.frame) {
            .in_flight, .failed, .resize_failed => return false,
            .idle => {},
        }
        const windows = if (storage.wayland_windows) |windows| windows else return true;
        return windows[id].buffers == .set;
    }

    pub fn beginFrame(gpu: *Gpu, storage: Storage, id: u32) Frame {
        if (storage.windows[id]) |*window| if (window.frame == .in_flight) assertApiMisuse(
            "beginFrame for window {s} while its last frame is in flight",
            .{gpu.config.name(.window, id)},
        );
        return gpu.emptyFrame(storage.frames[id], .{ .window = &storage.windows[id] });
    }

    fn emptyFrame(gpu: *Gpu, shared: proto.Frame, owner: Frame.Owner) Frame {
        shared.counts.* = .{
            .upload_count = 0,
            .pass_count = 0,
            .draw_count = 0,
            .clip_count = 0,
        };
        return .{ .shared = shared, .config = gpu.config, .owner = owner };
    }

    /// The bytes of the buffer memory from offset, a buffer's.
    pub fn buffer(gpu: *Gpu, offset: usize, size: usize) []u8 {
        const device = switch (gpu.state) {
            .created => &gpu.state.created,
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("buffer"),
        };
        const memory: []u8 = switch (device.host_memory) {
            .memfd => gpu.shared.buffer_memory,
            .dma_buf => |mapping| mapping,
        };
        return memory[offset..][0..size];
    }

    pub fn bufferAddress(gpu: *const Gpu, offset: usize) u64 {
        const device = switch (gpu.state) {
            .created => &gpu.state.created,
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("bufferAddress"),
        };
        return device.buffer_address + offset;
    }

    pub fn submit(gpu: *Gpu, storage: Storage, id: u32, options: SubmitOptions) void {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("submit"),
        }
        const window = gpu.attachedWindow(storage, id, "submit");
        if (gpu.detaching(id)) assertApiMisuse(
            "submit for window {s} while its detachWindow timed out",
            .{gpu.config.name(.window, id)},
        );
        const slot = &window.frame;
        switch (slot.*) {
            .idle => {},
            .in_flight => assertApiMisuse(
                "submit for window {s} while its last frame is in flight",
                .{gpu.config.name(.window, id)},
            ),
            .failed => assertApiMisuse(
                "submit for window {s} after its last frame failed, before resizeWindow",
                .{gpu.config.name(.window, id)},
            ),
            .resize_failed => assertApiMisuse(
                "submit for window {s} after its resize failed, before one succeeds",
                .{gpu.config.name(.window, id)},
            ),
        }
        window.frame_timeout = options.frame_timeout;
        const sync = &gpu.shared.window_syncs[id];
        sync.rendered.store(.clear, .monotonic);
        sync.submitted.store(.set, .release);
        gpu.wakeSop();
        slot.* = .in_flight;
    }

    /// With the frame eventfd.
    fn wakeSop(gpu: *Gpu) void {
        const add_errno = linux.eventfd.add(gpu.frame_eventfd, 1);
        if (add_errno != .SUCCESS) std.debug.panic("eventfd write failed, errno {d}", .{add_errno});
    }

    pub fn frameRendered(gpu: *const Gpu, storage: ConstStorage, id: u32) bool {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("frameRendered"),
        }
        switch (gpu.attachedWindowConst(storage, id, "frameRendered").frame) {
            .in_flight, .resize_failed => {},
            .idle, .failed => assertApiMisuse(
                "frameRendered for window {s}, which has no frame in flight",
                .{gpu.config.name(.window, id)},
            ),
        }
        return isSet(gpu.shared.window_syncs[id].rendered.load(.monotonic));
    }

    pub fn frameShown(gpu: *Gpu, storage: Storage, id: u32) void {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("frameShown"),
        }
        const slot = &gpu.attachedWindow(storage, id, "frameShown").frame;
        switch (slot.*) {
            .in_flight => slot.* = .idle,
            // one sop presented before a resize failed
            .resize_failed => {},
            .idle, .failed => assertApiMisuse(
                "frameShown for window {s}, which has no frame in flight",
                .{gpu.config.name(.window, id)},
            ),
        }
    }

    pub fn frameFailure(gpu: *const Gpu, storage: ConstStorage, id: u32) ?FrameError {
        const window = if (storage.windows[id]) |*window| window else return null;
        return switch (window.frame) {
            .failed => |*failed| .init(gpu.config, failed),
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
        timeout: Timeout,
    ) error{CreateImageError}!void {
        const request: proto.Request = .{ .create_image = .{
            .index = id,
            .width = width,
            .height = height,
        } };
        gpu.assertNotTimedOut("createImage");
        try gpu.prepareImage(storage, err, id, width, height);
        return gpu.createImageReply(storage, err, .{
            .call = .createImage,
            .request = request,
        }, timeout);
    }

    pub fn createImageResume(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateImageError,
        timeout: Timeout,
    ) error{CreateImageError}!void {
        const call = gpu.resumes(.createImage, timeout);
        if (call.then) |failure| {
            return gpu.destroyUnmappedImage(
                storage,
                err,
                call.request.destroy_image,
                failure,
                timeout,
            );
        }
        return gpu.createImageReply(storage, err, call, timeout);
    }

    fn createImageReply(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateImageError,
        call: Pending,
        timeout: Timeout,
    ) error{CreateImageError}!void {
        const id = call.request.create_image.index;
        const width = call.request.create_image.width;
        const height = call.request.create_image.height;
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        const reply, const reply_fds = gpu.awaitReplyWithFds(storage, proto.CreateImageReply) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        const expected_fds: usize = switch (reply) {
            .success => @intFromBool(gpu.state.created.host_memory == .dma_buf),
            .err => 0,
        };
        if (reply_fds.count != expected_fds) std.debug.panic(
            "sop sent {d} fds with an image's reply, not {d}",
            .{ reply_fds.count, expected_fds },
        );
        switch (reply) {
            .success => {},
            .err => |failed| {
                return err.set(gpu.config, failed);
            },
        }
        const size = proto.framesMemfdSize(width, height, 1);
        const pixels: @FieldType(Image, "pixels") = if (reply_fds.count == 0) .memfd else blk: {
            defer linux.close(.flush_unreachable, reply_fds.fds[0]);
            break :blk .{ .dma_buf = switch (linux.mmap(.shared_read, reply_fds.fds[0], size)) {
                .mapped => |mapped| mapped,
                .errno => |e| return gpu.destroyUnmappedImage(
                    storage,
                    err,
                    id,
                    .{ .memory = .image_pixels, .errno = @backingInt(e) },
                    timeout,
                ),
            } };
        };
        storage.images[id] = .{
            .width = width,
            .height = height,
            .pixels = pixels,
        };
    }

    /// Has sop destroy the image, which vow couldn't map, then returns failure.
    fn destroyUnmappedImage(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateImageError,
        id: u32,
        failure: MmapDmaBuf,
        timeout: Timeout,
    ) error{CreateImageError} {
        const call: Pending = .{
            .call = .createImage,
            .request = .{ .destroy_image = id },
            .then = failure,
        };
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        gpu.awaitReply(storage, void) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        gpu.takeBufferedMessages(storage);
        return err.set(gpu.config, .{ .mmap_dma_buf = failure });
    }

    fn prepareImage(
        gpu: *Gpu,
        storage: Storage,
        err: *CreateImageError,
        id: u32,
        width: u16,
        height: u16,
    ) error{CreateImageError}!void {
        const device = switch (gpu.state) {
            .created => &gpu.state.created,
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("createImage"),
        };
        if (storage.images[id] != null) assertApiMisuse(
            "createImage of image {s}, which is created",
            .{gpu.config.name(.image, id)},
        );
        if (width == 0 or height == 0) assertApiMisuse(
            "createImage of image {s} at {d}x{d}, with no pixels",
            .{ gpu.config.name(.image, id), width, height },
        );
        if (!proto.framesFit(width, height, 1)) return err.set(gpu.config, .{ .too_large = .{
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
            if (truncate_errno != .SUCCESS) return err.set(gpu.config, .{ .ftruncate_image_memfd = .{
                .size = size,
                .errno = @backingInt(truncate_errno),
            } });
            if (memfd.mapped) |mapped| linux.munmap(mapped);
            memfd.mapped = null;
            memfd.mapped = switch (linux.mmap(.shared_read, memfd.fd, size)) {
                .mapped => |mapped| mapped,
                .errno => |e| return err.set(gpu.config, .{ .mmap_image_memfd = .{
                    .process = .vow,
                    .errno = @backingInt(e),
                } }),
            };
        }
    }

    pub fn destroyImage(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyImageError,
        id: u32,
        options: DestroyImageOptions,
        timeout: Timeout,
    ) error{DestroyImageError}!void {
        gpu.assertNotTimedOut("destroyImage");
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("destroyImage"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "destroyImage of image {s}, which isn't created",
            .{gpu.config.name(.image, id)},
        );
        if (image.draw == .drawing) assertApiMisuse(
            "destroyImage of image {s} while it's drawing",
            .{gpu.config.name(.image, id)},
        );
        switch (image.pixels) {
            .memfd => {},
            .dma_buf => |mapped| linux.munmap(mapped),
        }
        storage.images[id] = null;
        storage.image_retire_timeouts[id] = options.retire_timeout;
        return gpu.destroyImageReply(storage, err, .{
            .call = .destroyImage,
            .request = .{ .destroy_image = id },
        }, timeout);
    }

    pub fn destroyImageResume(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyImageError,
        timeout: Timeout,
    ) error{DestroyImageError}!void {
        const call = gpu.resumes(.destroyImage, timeout);
        return gpu.destroyImageReply(storage, err, call, timeout);
    }

    fn destroyImageReply(
        gpu: *Gpu,
        storage: Storage,
        err: *DestroyImageError,
        call: Pending,
        timeout: Timeout,
    ) error{DestroyImageError}!void {
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        gpu.awaitReply(storage, void) catch |e| {
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        };
        gpu.takeBufferedMessages(storage);
    }

    pub fn beginImageFrame(gpu: *Gpu, storage: Storage, id: u32) Frame {
        if (storage.images[id]) |*image| if (image.draw == .drawing) assertApiMisuse(
            "beginImageFrame for image {s} while it's drawing",
            .{gpu.config.name(.image, id)},
        );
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
        options: DrawImageOptions,
        timeout: Timeout,
    ) error{DrawImageError}!void {
        gpu.assertNotTimedOut("drawImage");
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("drawImage"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "drawImage of image {s}, which isn't created",
            .{gpu.config.name(.image, id)},
        );
        switch (image.draw) {
            .none, .drawn => {},
            .drawing => assertApiMisuse(
                "drawImage of image {s} while it's drawing",
                .{gpu.config.name(.image, id)},
            ),
            .failed => assertApiMisuse(
                "drawImage of image {s} after its last draw failed, before it's " ++
                    "created again",
                .{gpu.config.name(.image, id)},
            ),
        }
        storage.draw_timeouts[id] = options.draw_timeout;
        return gpu.drawImageSend(storage, err, .{
            .call = .drawImage,
            .request = .{ .draw_image = id },
        }, timeout);
    }

    pub fn drawImageResume(
        gpu: *Gpu,
        storage: Storage,
        err: *DrawImageError,
        timeout: Timeout,
    ) error{DrawImageError}!void {
        const call = gpu.resumes(.drawImage, timeout);
        return gpu.drawImageSend(storage, err, call, timeout);
    }

    fn drawImageSend(
        gpu: *Gpu,
        storage: Storage,
        err: *DrawImageError,
        call: Pending,
        timeout: Timeout,
    ) error{DrawImageError}!void {
        gpu.send(storage, call, &.{}, timeout) catch |e|
            return err.set(gpu.config, gpu.socketFailure(storage, e));
        storage.images[call.request.draw_image].?.draw = .drawing;
    }

    pub fn imageDrawn(gpu: *const Gpu, storage: ConstStorage, id: u32) bool {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("imageDrawn"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "imageDrawn of image {s}, which isn't created",
            .{gpu.config.name(.image, id)},
        );
        return image.draw == .drawn;
    }

    pub fn imageFailure(gpu: *const Gpu, storage: ConstStorage, id: u32) ?FrameError {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("imageFailure"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "imageFailure of image {s}, which isn't created",
            .{gpu.config.name(.image, id)},
        );
        return switch (image.draw) {
            .failed => |*failed| .init(gpu.config, failed),
            .none, .drawing, .drawn => null,
        };
    }

    pub fn imagePixels(gpu: *const Gpu, storage: ConstStorage, id: u32) []const u8 {
        switch (gpu.state) {
            .created => {},
            .unloaded,
            .no_device,
            => gpu.assertStateMisuse("imagePixels"),
        }
        const image = if (storage.images[id]) |*image| image else assertApiMisuse(
            "imagePixels of image {s}, which isn't created",
            .{gpu.config.name(.image, id)},
        );
        if (image.draw != .drawn) assertApiMisuse(
            "imagePixels of image {s} with no draw that succeeded",
            .{gpu.config.name(.image, id)},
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

/// Receives what sop sent into the reader's buffer without blocking, and keeps
/// the fds that came with it in fds. Returns false if sop's socket was empty.
fn nonBlockingRead(
    reader: *linux.FdReader,
    fds: *Gpu.ReplyFds,
) error{ ReadFailed, EndOfStream }!bool {
    const r = &reader.interface;
    if (r.seek != 0) {
        const buffered = r.bufferedLen();
        std.mem.copyForwards(u8, r.buffer[0..buffered], r.buffered());
        r.seek = 0;
        r.end = buffered;
    }
    if (r.end == r.buffer.len) std.debug.panic(
        "vow has {d} bytes of sop's buffered, untaken",
        .{r.end},
    );
    var received_fds: [linux.max_fds_per_message]std.os.linux.fd_t = undefined;
    const received = switch (linux.recvWithFds(
        reader.fd,
        r.buffer[r.end..],
        &received_fds,
        std.os.linux.MSG.DONTWAIT,
    )) {
        .received => |received| received,
        .errno => |e| switch (e) {
            .AGAIN => return false,
            else => {
                reader.errno = e;
                return error.ReadFailed;
            },
        },
    };
    if (received.size == 0) return error.EndOfStream;
    if (received.fds_truncated) std.debug.panic(
        "sop sent more than {d} fds",
        .{linux.max_fds_per_message},
    );
    if (received.fds_count != 0) {
        if (fds.count != 0) std.debug.panic("sop sent fds for two replies at once", .{});
        @memcpy(fds.fds[0..received.fds_count], received_fds[0..received.fds_count]);
        fds.count = received.fds_count;
    }
    r.end += received.size;
    return true;
}

/// For poll: 0 once deadline_ns passed.
fn msUntil(deadline_ns: u64) i32 {
    const now_ns = monotonicNs();
    if (now_ns >= deadline_ns) return 0;
    return std.math.cast(i32, std.math.divCeil(
        u64,
        deadline_ns - now_ns,
        std.time.ns_per_ms,
    ) catch unreachable) orelse std.math.maxInt(i32);
}

fn monotonicNs() u64 {
    var time: std.os.linux.timespec = undefined;
    switch (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &time))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("clock_gettime failed, errno {d}", .{@backingInt(e)}),
    }
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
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

/// A string in sop that writeSop replaces.
const Placeholder = struct { offset: u64, size: usize, kind: enum { interp, libdl, libpthread } };

/// sop's placeholders, sorted by offset.
const sop_placeholders = sorted: {
    var list = [_]Placeholder{
        .{ .offset = sop_layout.interp_offset, .size = placeholders.interp.len, .kind = .interp },
        .{ .offset = sop_layout.libdl_offset, .size = placeholders.libdl.len, .kind = .libdl },
        .{
            .offset = sop_layout.libpthread_offset,
            .size = placeholders.libpthread.len,
            .kind = .libpthread,
        },
    };
    std.mem.sort(Placeholder, &list, {}, struct {
        fn lessThan(_: void, a: Placeholder, b: Placeholder) bool {
            return a.offset < b.offset;
        }
    }.lessThan);
    for (list[0 .. list.len - 1], list[1..]) |before, after| {
        if (before.offset + before.size > after.offset) @compileError("sop's placeholders overlap");
    }
    break :sorted list;
};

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

/// Writes sop to exe, with the system's dynamic linker and libraries in
/// place of its placeholders.
fn writeSop(err: *InitError, exe: std.os.linux.fd_t) error{InitError}!void {
    var linking: SystemLinking = undefined;
    try readSystemLinking(err, &linking);
    const libc = linking.libc[0..linking.libc_size];
    const glibc = std.mem.eql(u8, libc, "libc.so.6\x00");
    // The rest of each placeholder stays after the string's terminator: a
    // PT_INTERP and a DT_NEEDED name end at their first NUL.
    var iovecs: [2 * sop_placeholders.len + 1]std.posix.iovec_const = undefined;
    var end: usize = 0;
    for (&sop_placeholders, 0..) |*placeholder, index| {
        const string: []const u8 = switch (placeholder.kind) {
            .interp => linking.interp[0..linking.interp_size],
            .libdl => if (glibc) "libdl.so.2\x00" else libc,
            .libpthread => if (glibc) "libpthread.so.0\x00" else libc,
        };
        iovecs[2 * index] = .{ .base = sop_bytes[end..].ptr, .len = placeholder.offset - end };
        iovecs[2 * index + 1] = .{ .base = string.ptr, .len = string.len };
        end = placeholder.offset + string.len;
    }
    iovecs[2 * sop_placeholders.len] = .{ .base = sop_bytes[end..].ptr, .len = sop_bytes.len - end };
    if (linux.writevAll(exe, &iovecs)) |incomplete| {
        return systemError(err, "write", "sop's executable", incomplete.errno);
    }
}

/// The system's dynamic linker and libc soname, each with its terminator, in
/// buffers as long as sop's placeholders.
const SystemLinking = struct {
    interp: [placeholders.interp.len + 1]u8,
    interp_size: usize,
    libc: [@as(usize, @min(placeholders.libdl.len, placeholders.libpthread.len)) + 1]u8,
    libc_size: usize,
};

fn readSystemLinking(err: *InitError, linking: *SystemLinking) error{InitError}!void {
    const fd = switch (linux.open(.cwd, system_elf_path, .{ .ACCMODE = .RDONLY }, 0)) {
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

/// What an ELF runs on.
pub const ElfTarget = struct {
    class: std.elf.CLASS,
    data: std.elf.DATA,
    machine: std.elf.EM,

    const native: ElfTarget = .{
        .class = switch (@sizeOf(usize)) {
            4 => .@"32",
            8 => .@"64",
            else => @compileError("expected pointer size of 32 or 64"),
        },
        .data = switch (builtin.cpu.arch.endian()) {
            .little => .@"2LSB",
            .big => .@"2MSB",
        },
        .machine = builtin.target.toElfMachine(),
    };

    pub fn format(target: *const ElfTarget, writer: *std.Io.Writer) error{WriteFailed}!void {
        if (std.enums.tagName(std.elf.EM, target.machine)) |name| {
            try writer.print("{s}", .{name});
        } else try writer.print("e_machine {d}", .{@backingInt(target.machine)});
        switch (target.class) {
            .@"32" => try writer.writeAll(" 32-bit"),
            .@"64" => try writer.writeAll(" 64-bit"),
            else => |class| try writer.print(" class {d}", .{@backingInt(class)}),
        }
        switch (target.data) {
            .@"2LSB" => try writer.writeAll(" little-endian"),
            .@"2MSB" => try writer.writeAll(" big-endian"),
            else => |data| try writer.print(" data {d}", .{@backingInt(data)}),
        }
    }
};

/// An ELF's dynamic linker and the soname of its libc, pointing into it.
const Linking = struct { interp: [:0]const u8, libc: [:0]const u8 };

fn readLinking(err: *InitError, elf: []const u8) error{InitError}!Linking {
    const Ehdr = std.elf.ElfN.Ehdr;
    const Phdr = std.elf.ElfN.Phdr;
    if (elf.len < @sizeOf(Ehdr) or !std.mem.eql(u8, elf[0..4], std.elf.MAGIC)) {
        return elfError(err, "not an ELF");
    }
    const ehdr = std.mem.bytesAsValue(Ehdr, elf[0..@sizeOf(Ehdr)]);
    // ident and machine are at the same offsets in every class
    const found: ElfTarget = .{
        .class = ehdr.ident.class,
        .data = ehdr.ident.data,
        .machine = ehdr.machine,
    };
    if (!std.meta.eql(found, ElfTarget.native)) {
        err.* = .{ .foreign_system_elf = found };
        return error.InitError;
    }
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
            strtab_addr - phdr.vaddr < phdr.filesz)
        {
            const offset = std.math.add(u64, phdr.offset, strtab_addr - phdr.vaddr) catch
                return elfError(err, "truncated DT_STRTAB");
            if (offset > elf.len) return elfError(err, "truncated DT_STRTAB");
            break elf[@intCast(offset)..];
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

test "serialize writes each record's name" {
    const shader = std.mem.sliceAsBytes(&[_]u32{ 0x07230203, 0, 0, 0, 0 });
    const limits: proto.Config.FrameLimits = .{
        .max_uploads = 0,
        .max_passes = 1,
        .max_draws = 0,
        .max_clips = 0,
    };
    const sampler: proto.Config.Sampler = .{ .filter = .nearest, .address_mode = .repeat };
    const source: ConfigSource = .{
        .application_name = "names",
        .application_version = 0,
        .windows = &.{ limits, limits },
        .window_buffering = .double_buffered,
        .images = &.{limits},
        .pipelines = &.{.{
            .vertex_spirv = shader,
            .fragment_spirv = shader,
            .push_size = 0,
            .topology = .triangle_list,
            .blend = ConfigSource.no_blend,
        }},
        .textures = &.{.{ .width = 1, .height = 1, .format = .r8_unorm }},
        .samplers = &.{ sampler, sampler, sampler },
        .buffers = &.{},
        .names = .init(.{
            .window = &.{ "main", "popup" },
            .image = &.{"thumbnail"},
            .pipeline = &.{"solid"},
            .texture = &.{"font"},
            .sampler = &.{ "nearest", "linear", "repeat" },
        }),
    };
    var buffer: [4096]u8 align(@alignOf(proto.Config)) = undefined;
    const memory = buffer[0..source.size()];
    source.serialize(memory);
    var err: proto.ConfigError = undefined;
    const view = try proto.ConfigView.init(memory, &err);
    for (std.enums.values(proto.Record.Kind)) |kind| {
        const names = source.names.get(kind);
        try std.testing.expectEqual(names.len, view.names.get(kind).len);
        for (names, 0..) |name, index| {
            try std.testing.expectEqualStrings(name, view.name(kind, index));
        }
    }
}

test "readLinking refuses an ELF for another architecture" {
    const Ehdr = std.elf.ElfN.Ehdr;
    const foreign: []const ElfTarget = &.{
        .{
            .class = ElfTarget.native.class,
            .data = ElfTarget.native.data,
            .machine = if (ElfTarget.native.machine == .X86_64) .AARCH64 else .X86_64,
        },
        .{
            .class = if (ElfTarget.native.class == .@"64") .@"32" else .@"64",
            .data = ElfTarget.native.data,
            .machine = ElfTarget.native.machine,
        },
        .{
            .class = ElfTarget.native.class,
            .data = if (ElfTarget.native.data == .@"2LSB") .@"2MSB" else .@"2LSB",
            .machine = ElfTarget.native.machine,
        },
    };
    for (foreign) |*target| {
        var ehdr = std.mem.zeroes(Ehdr);
        ehdr.ident = .{
            .class = target.class,
            .data = target.data,
            .version = 1,
            .osabi = @fromBackingInt(@intCast(0)),
            .abiversion = 0,
        };
        ehdr.machine = target.machine;
        var err: InitError = undefined;
        try std.testing.expectError(error.InitError, readLinking(&err, std.mem.asBytes(&ehdr)));
        try std.testing.expectEqual(InitError{ .foreign_system_elf = target.* }, err);
    }
}

test "readLinking refuses a DT_STRTAB at the end of the address space" {
    const Elf = extern struct {
        ehdr: std.elf.ElfN.Ehdr,
        phdrs: [2]std.elf.ElfN.Phdr,
        dynamic: [1]std.elf.Dyn,
    };
    var elf = std.mem.zeroes(Elf);
    elf.ehdr.ident = .{
        .class = ElfTarget.native.class,
        .data = ElfTarget.native.data,
        .version = 1,
        .osabi = @fromBackingInt(@intCast(0)),
        .abiversion = 0,
    };
    elf.ehdr.machine = ElfTarget.native.machine;
    elf.ehdr.phoff = @offsetOf(Elf, "phdrs");
    elf.ehdr.phentsize = @sizeOf(std.elf.ElfN.Phdr);
    elf.ehdr.phnum = elf.phdrs.len;
    elf.phdrs[0].type = .DYNAMIC;
    elf.phdrs[0].offset = @offsetOf(Elf, "dynamic");
    elf.phdrs[0].filesz = @sizeOf(@TypeOf(elf.dynamic));
    elf.dynamic[0] = .{ .d_tag = std.elf.DT_STRTAB, .d_val = std.math.maxInt(usize) - 1 };
    const cases = [_]struct { offset: u64, problem: []const u8 }{
        .{ .offset = 0, .problem = "no libc in its DT_NEEDED" },
        .{ .offset = 1 << 40, .problem = "truncated DT_STRTAB" },
        .{ .offset = std.math.maxInt(u64) - 1, .problem = "truncated DT_STRTAB" },
    };
    for (&cases) |*case| {
        elf.phdrs[1] = std.mem.zeroes(std.elf.ElfN.Phdr);
        elf.phdrs[1].type = .LOAD;
        elf.phdrs[1].offset = case.offset;
        elf.phdrs[1].vaddr = std.math.maxInt(usize) - 4;
        elf.phdrs[1].filesz = 16;
        var err: InitError = undefined;
        try std.testing.expectError(error.InitError, readLinking(&err, std.mem.asBytes(&elf)));
        try std.testing.expectEqualStrings(case.problem, err.bad_system_elf);
    }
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

/// The forked child's fallback when close_range fails with ENOSYS or EPERM. It
/// closes every fd from first up that /proc/self/fd lists.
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
