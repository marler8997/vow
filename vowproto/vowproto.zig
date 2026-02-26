//! What vow and sop share: the requests vow sends sop on their
//! SOCK_STREAM socketpair and sop's replies, and the frames in the memory
//! both map. sop does nothing it isn't asked to. The first request is
//! load_vulkan, sent again only after it fails; sop panics on a request out
//! of order.

pub const types = @import("vow_types");

/// The numbers sop's fds have when it starts.
pub const fds = struct {
    pub const socket: std.os.linux.fd_t = 3;
    pub const frame_eventfd: std.os.linux.fd_t = 4;
    /// sop's executable, which its stack traces read debug info from.
    pub const exe: std.os.linux.fd_t = 5;
    /// sop's connection to the display server. X11: its own, which the
    /// app opened. Wayland: the app's, which both write to and only the app
    /// reads, since every event comes to it.
    pub const display: std.os.linux.fd_t = 6;
    /// The memfd of the Shared both map.
    pub const shared: std.os.linux.fd_t = 7;
    /// One memfd per window, in vow_config's WindowId order, from here up,
    /// for frames shown through shared memory.
    pub const window_base: std.os.linux.fd_t = 8;
    pub const end: std.os.linux.fd_t = window_base + window_count;
};

/// Wayland: the XRGB8888 frames in a window's memfd, one for each wl_buffer,
/// frame i at i * frameSize.
pub const window_buffer_count = 2;

const window_count = @typeInfo(config.WindowId).@"enum".field_names.len;

pub fn frameStride(width: u16) u32 {
    return @as(u32, width) * 4;
}

pub fn frameSize(width: u16, height: u16) u32 {
    return frameStride(width) * height;
}

/// Every module's pipelines, textures and samplers in vow_config, in order.
pub const pipeline_configs: []const types.PipelineConfig = blk: {
    var configs: []const types.PipelineConfig = &.{};
    for (config.modules) |module| configs = configs ++ module.pipelines;
    break :blk configs;
};
pub const texture_configs: []const types.TextureConfig = blk: {
    var configs: []const types.TextureConfig = &.{};
    for (config.modules) |module| configs = configs ++ module.textures;
    break :blk configs;
};
pub const sampler_configs: []const types.SamplerConfig = blk: {
    var configs: []const types.SamplerConfig = &.{};
    for (config.modules) |module| configs = configs ++ module.samplers;
    break :blk configs;
};

/// For a message naming a config of a kind the app has none of: sop
/// can't send one.
fn configName(comptime names: []const []const u8, index: u16) []const u8 {
    return if (names.len == 0) unreachable else names[index];
}

fn configNames(comptime Config: type, comptime configs: []const Config) [configs.len][]const u8 {
    var names: [configs.len][]const u8 = undefined;
    for (configs, &names) |item, *name| name.* = item.name;
    return names;
}

pub const Request = union(enum) {
    /// sop loads Vulkan and creates the instance, then replies with a
    /// LoadVulkanReply. sop panics if this is called again after success.
    load_vulkan,
    /// sop lists Vulkan's devices, then replies with an
    /// AllocDeviceListReply. On success it keeps the list until
    /// dealloc_device_list, with one list at a time. sop panics if this is
    /// called before successful load_vulkan.
    alloc_device_list,
    /// sop frees the list. No reply.
    dealloc_device_list,
    /// sop creates the logical device of one in the list that's missing
    /// nothing, with none created before it or the last one destroyed, then
    /// replies with a CreateDeviceReply.
    create_device: CreateDevice,
    /// sop destroys the logical device. No reply.
    destroy_device,
    /// A window the app just created, for sop to present into. sop
    /// replies with an AttachWindowReply; on failure the window isn't
    /// attached.
    attach_window: Window,
    /// The window's index, for sop to stop presenting into it and free
    /// what it has for it, before the app destroys it. No reply.
    detach_window: u32,
    /// sop replies with a ResizeWindowReply. On failure the window stays
    /// attached but takes no frame until a resize succeeds.
    resize_window: Resize,
    /// Wayland: the wl_buffers the app made for the window's frames at its
    /// size, in place of any before. No reply.
    window_buffers: WindowBuffers,
    /// Wayland, when create_device said windows get dma-buf images: the
    /// window's index. sop replies with a WindowImagesReply, of its
    /// images at its size; on success their window_buffer_count fds come
    /// attached to the reply's Message.
    window_images: u32,
    /// An image for frames that aren't shown, which the app reads back. sop
    /// replies with a CreateImageReply; on failure the image isn't created.
    create_image: Image,
    /// The image's index, for sop to free it. No reply.
    destroy_image: u32,
    /// The image's index, for sop to draw its frame in shared and wait for
    /// it. sop replies with a DrawImageReply; on success the image's pixels
    /// follow it, BGRA rows packed at its width.
    draw_image: u32,

    /// modifier_count u64s follow it: on Wayland the XRGB8888 dma-buf
    /// modifiers the compositor takes, of which sop keeps the ones the
    /// device renders window images with.
    pub const CreateDevice = extern struct {
        /// The device's index in the list.
        index: u32,
        modifier_count: u16,
    };

    pub const Window = extern struct {
        /// The window's index in vow_config's WindowId.
        index: u32,
        /// The X11 window id, or the wl_surface's object id.
        handle: u32,
        width: u16,
        height: u16,
    };

    pub const Resize = extern struct {
        index: u32,
        width: u16,
        height: u16,
    };

    pub const WindowBuffers = extern struct {
        index: u32,
        /// The wl_buffers' object ids, buffer i on frame i.
        buffers: [window_buffer_count]u32,
    };

    pub const Image = extern struct {
        /// The image's index in vow_config's ImageId.
        index: u32,
        width: u16,
        height: u16,
    };

    pub fn write(request: *const Request, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.writeByte(@backingInt(request.*));
        switch (request.*) {
            inline else => |*payload| try writer.writeAll(std.mem.asBytes(payload)),
        }
    }

    pub fn parse(bytes: []const u8) union(enum) {
        complete: struct { request: Request, size: usize },
        incomplete,
        unknown_tag: u8,
    } {
        if (bytes.len == 0) return .incomplete;
        switch (std.enums.fromInt(std.meta.Tag(Request), bytes[0]) orelse
            return .{ .unknown_tag = bytes[0] }) {
            inline else => |tag| {
                const Payload = @FieldType(Request, @tagName(tag));
                const size = 1 + @sizeOf(Payload);
                if (bytes.len < size) return .incomplete;
                const payload = std.mem.bytesToValue(Payload, bytes[1..size]);
                return .{ .complete = .{
                    .request = @unionInit(Request, @tagName(tag), payload),
                    .size = size,
                } };
            },
        }
    }
};

/// The first byte of everything sop sends: a reply follows, in the order
/// of the requests, or a FrameFailed, of frame_failed_size bytes in all,
/// which can come before any reply.
pub const Header = enum(u8) { reply, frame_failed };

/// A frame sop couldn't draw. A frame it draws needs no message: the
/// display server tells the app when it's shown.
pub const FrameFailed = struct {
    /// The window's index.
    window: u32,
    err: FrameError,

    /// Writes the Header and the event, padded to frame_failed_size.
    pub fn write(failed: *const FrameFailed, writer: *std.Io.Writer) error{WriteFailed}!void {
        var bytes: [frame_failed_size]u8 = @splat(0);
        var fixed: std.Io.Writer = .fixed(&bytes);
        writePayload(Header, &fixed, .frame_failed) catch unreachable;
        writePayload(FrameFailed, &fixed, failed.*) catch unreachable;
        try writer.writeAll(&bytes);
    }

    /// From the bytes after the Header.
    pub fn parse(bytes: *const [frame_failed_size - 1]u8) FrameFailed {
        var fixed: std.Io.Reader = .fixed(bytes);
        return readPayload(FrameFailed, &fixed) catch unreachable;
    }
};

pub const frame_failed_size = 1 + maxPayloadSize(FrameFailed);

pub const LoadVulkanReply = union(enum) {
    success,
    err: LoadVulkanError,

    pub fn write(reply: *const LoadVulkanReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(LoadVulkanReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!LoadVulkanReply {
        return readPayload(LoadVulkanReply, reader);
    }
};

pub const AllocDeviceListReply = union(enum) {
    /// How many devices there are.
    success: u32,
    err: AllocDeviceListError,

    pub fn write(
        reply: *const AllocDeviceListReply,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writePayload(AllocDeviceListReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!AllocDeviceListReply {
        return readPayload(AllocDeviceListReply, reader);
    }
};

pub const CreateDeviceReply = union(enum) {
    success: CreatedDevice,
    err: CreateDeviceError,

    pub const CreatedDevice = struct {
        /// Whether windows get dma-buf images, of a modifier both the driver
        /// and the compositor take, or sop copies their frames into memfds.
        dmabuf: bool,
        /// The device address of the app's buffers in the shared memory, 0
        /// with no buffers.
        buffer_address: u64,
    };

    pub fn write(reply: *const CreateDeviceReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(CreateDeviceReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!CreateDeviceReply {
        return readPayload(CreateDeviceReply, reader);
    }
};

/// How sop presents a window's frames.
pub const Presenting = enum(u8) {
    /// Images the display server reads without a copy.
    dmabuf,
    /// Copied into shared memory: MIT-SHM on X11, wl_shm on Wayland.
    shm,
};

pub const AttachWindowReply = union(enum) {
    success: Presenting,
    err: AttachWindowError,

    pub fn write(reply: *const AttachWindowReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(AttachWindowReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!AttachWindowReply {
        return readPayload(AttachWindowReply, reader);
    }
};

pub const ResizeWindowReply = union(enum) {
    success,
    err: ResizeWindowError,

    pub fn write(reply: *const ResizeWindowReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(ResizeWindowReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!ResizeWindowReply {
        return readPayload(ResizeWindowReply, reader);
    }
};

pub const WindowImagesReply = union(enum) {
    success: WindowImages,
    err: NewWindowImagesError,

    pub fn write(reply: *const WindowImagesReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(WindowImagesReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!WindowImagesReply {
        return readPayload(WindowImagesReply, reader);
    }
};

pub const CreateImageReply = union(enum) {
    success,
    err: CreateImageError,

    pub fn write(reply: *const CreateImageReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(CreateImageReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!CreateImageReply {
        return readPayload(CreateImageReply, reader);
    }
};

pub const DrawImageReply = union(enum) {
    success,
    err: DrawImageError,

    pub fn write(reply: *const DrawImageReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(DrawImageReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!DrawImageReply {
        return readPayload(DrawImageReply, reader);
    }
};

/// The most bytes a WindowImagesReply takes, after its Header.
pub const window_images_reply_size = maxPayloadSize(WindowImagesReply);

pub const LoadVulkanError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        /// The system has no Vulkan, so the app can only go on without it.
        no_vulkan,
        out_of_host_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) LoadVulkanError {
        const kind: Kind = switch (message) {
            .dlopen_vulkan, .dlsym_get_instance_proc_addr => .no_vulkan,
            .vkCreateInstance => |result| if (result == .error_incompatible_driver)
                .no_vulkan
            else
                errorKind(Kind, message),
            else => errorKind(Kind, message),
        };
        return .{ .kind = kind, .message = message };
    }

    pub fn set(err: *LoadVulkanError, message: ErrorMessage) error{LoadVulkanError} {
        err.* = .init(message);
        return error.LoadVulkanError;
    }

    pub fn format(err: *const LoadVulkanError, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const AllocDeviceListError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        out_of_host_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) AllocDeviceListError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn set(err: *AllocDeviceListError, message: ErrorMessage) error{AllocDeviceListError} {
        err.* = .init(message);
        return error.AllocDeviceListError;
    }

    pub fn format(
        err: *const AllocDeviceListError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const CreateDeviceError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        /// Create it again.
        device_lost,
        out_of_host_memory,
        /// Another device might have the memory.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) CreateDeviceError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn set(err: *CreateDeviceError, message: ErrorMessage) error{CreateDeviceError} {
        err.* = .init(message);
        return error.CreateDeviceError;
    }

    pub fn format(err: *const CreateDeviceError, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const AttachWindowError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        /// A smaller window might fit.
        out_of_host_memory,
        /// A smaller window might fit.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) AttachWindowError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn set(err: *AttachWindowError, message: ErrorMessage) error{AttachWindowError} {
        err.* = .init(message);
        return error.AttachWindowError;
    }

    pub fn format(err: *const AttachWindowError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err.message) {
            .sop_exited => try writer.print("{f}", .{&err.message}),
            else => try writer.print("attaching a window: {f}", .{&err.message}),
        }
    }
};

pub const ResizeWindowError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        /// A smaller size might fit.
        out_of_host_memory,
        /// A smaller size might fit.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) ResizeWindowError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn set(err: *ResizeWindowError, message: ErrorMessage) error{ResizeWindowError} {
        err.* = .init(message);
        return error.ResizeWindowError;
    }

    pub fn format(err: *const ResizeWindowError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err.message) {
            .sop_exited => try writer.print("{f}", .{&err.message}),
            else => try writer.print("resizing a window: {f}", .{&err.message}),
        }
    }
};

pub const NewWindowImagesError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        out_of_host_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) NewWindowImagesError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn set(err: *NewWindowImagesError, message: ErrorMessage) error{NewWindowImagesError} {
        err.* = .init(message);
        return error.NewWindowImagesError;
    }

    pub fn format(
        err: *const NewWindowImagesError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const CreateImageError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        /// A smaller image might fit.
        out_of_host_memory,
        /// A smaller image might fit.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) CreateImageError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn set(err: *CreateImageError, message: ErrorMessage) error{CreateImageError} {
        err.* = .init(message);
        return error.CreateImageError;
    }

    pub fn format(err: *const CreateImageError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err.message) {
            .sop_exited => try writer.print("{f}", .{&err.message}),
            else => try writer.print("creating an image: {f}", .{&err.message}),
        }
    }
};

pub const DrawImageError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
        /// The device has to be made again: destroy every image and detach
        /// every window, destroy the device, and create them all again.
        device_lost,
        out_of_host_memory,
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) DrawImageError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn set(err: *DrawImageError, message: ErrorMessage) error{DrawImageError} {
        err.* = .init(message);
        return error.DrawImageError;
    }

    pub fn format(err: *const DrawImageError, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const FrameError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// The device has to be made again: detach every window and destroy
        /// every image, destroy the device, and create them all again.
        device_lost,
        out_of_host_memory,
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) FrameError {
        return .{ .kind = errorKind(Kind, message), .message = message };
    }

    pub fn format(err: *const FrameError, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

/// What failed, for formatting into an error message. Every error has one,
/// next to the kind an app can act on; anything an app should act on goes
/// in a kind instead. A failed call's field is named after the call.
pub const ErrorMessage = union(enum) {
    sop_exited: SopExit,
    dlopen_vulkan: Dlerror,
    /// Of libvulkan.so.1 in vulkan_search_dirs[dir].
    access_vulkan_candidate: struct { dir: u8, errno: u16 },
    dlsym_get_instance_proc_addr: Dlerror,
    /// sop's memory for the device list or the dma-buf modifiers.
    alloc: enum(u8) { device_list, dmabuf_modifiers },
    realloc_dmabuf_modifiers,
    /// Of a window's memfd for its frames: vow grows it on Wayland, sop
    /// on X11.
    ftruncate_window_memfd: struct { process: enum(u8) { vow, sop }, size: u64, errno: u16 },
    /// sop's.
    mmap_window_memfd: u16,
    no_memory_type: Memory,
    /// The size the device needs to import the app's buffers, which is
    /// more than buffer_memory_size.
    buffer_memory_requirement: u64,

    vkCreateInstance: vk.Result,
    vkEnumeratePhysicalDevices: vk.Result,
    vkEnumerateDeviceExtensionProperties: vk.Result,
    vkCreateDevice: vk.Result,
    vkCreateDescriptorSetLayout: vk.Result,
    /// pipeline is its index in pipeline_configs.
    vkCreatePipelineLayout: struct {
        pipeline: u16,
        result: vk.Result,
    },
    vkCreateShaderModule: struct {
        pipeline: u16,
        stage: enum(u8) { vertex, fragment },
        result: vk.Result,
    },
    vkCreateGraphicsPipelines: struct {
        pipeline: u16,
        result: vk.Result,
    },
    vkCreateImage: struct {
        image: Image,
        result: vk.Result,
    },
    vkAllocateMemory: struct {
        memory: Memory,
        result: vk.Result,
    },
    vkBindImageMemory: struct {
        image: Image,
        result: vk.Result,
    },
    vkCreateImageView: struct {
        image: Image,
        result: vk.Result,
    },
    /// sampler is its index in sampler_configs.
    vkCreateSampler: struct {
        sampler: u16,
        result: vk.Result,
    },
    vkCreateDescriptorPool: vk.Result,
    vkAllocateDescriptorSets: vk.Result,
    vkCreateBuffer: struct {
        buffer: Buffer,
        result: vk.Result,
    },
    vkBindBufferMemory: struct {
        buffer: Buffer,
        result: vk.Result,
    },
    vkMapMemory: struct {
        buffer: Buffer,
        result: vk.Result,
    },
    vkCreateCommandPool: struct {
        work: Work,
        result: vk.Result,
    },
    vkAllocateCommandBuffers: struct {
        work: Work,
        result: vk.Result,
    },
    vkBeginCommandBuffer: struct {
        work: Work,
        result: vk.Result,
    },
    vkEndCommandBuffer: struct {
        work: Work,
        result: vk.Result,
    },
    vkCreateFence: struct {
        work: Work,
        result: vk.Result,
    },
    vkQueueSubmit: struct {
        work: Work,
        result: vk.Result,
    },
    vkWaitForFences: struct {
        work: Work,
        result: vk.Result,
    },
    /// A window's frame fence.
    vkResetFences: vk.Result,
    /// A window's frame semaphore.
    vkCreateSemaphore: vk.Result,
    /// A window's frame semaphore, as a sync file.
    vkGetSemaphoreFdKHR: vk.Result,
    /// Of a window's dma-buf.
    vkGetMemoryFdKHR: vk.Result,
    /// Of a window's dma-buf.
    vkGetImageDrmFormatModifierPropertiesEXT: vk.Result,
    /// Of the app's buffers in the shared memory.
    vkGetMemoryHostPointerPropertiesEXT: vk.Result,

    /// An image sop makes. texture is its index in texture_configs.
    pub const Image = union(enum) {
        texture: u16,
        /// One a window's frames are rendered straight into, exported as a
        /// dma-buf.
        dmabuf,
        /// The one an image's frames, or a window's without dma-bufs, are
        /// rendered into, then copied into a frame buffer.
        frame,

        pub fn format(image: Image, writer: *std.Io.Writer) error{WriteFailed}!void {
            switch (image) {
                .texture => |texture| try writer.print(
                    "texture {s}",
                    .{configName(&texture_names, texture)},
                ),
                .dmabuf => try writer.writeAll("a window's dma-buf"),
                .frame => try writer.writeAll("the image frames are rendered into"),
            }
        }
    };

    pub const Memory = union(enum) {
        texture: u16,
        buffers,
        dmabuf,
        frame_image,
        frame_buffer,

        pub fn format(memory: Memory, writer: *std.Io.Writer) error{WriteFailed}!void {
            switch (memory) {
                .texture => |texture| try writer.print(
                    "texture {s}",
                    .{configName(&texture_names, texture)},
                ),
                .buffers => try writer.writeAll("the app's buffers"),
                .dmabuf => try writer.writeAll("a window's dma-buf"),
                .frame_image => try writer.writeAll("the image frames are rendered into"),
                .frame_buffer => try writer.writeAll("the buffer frames are read back into"),
            }
        }
    };

    pub const Buffer = enum(u8) {
        buffers,
        /// The one the CPU reads an image's frames, or a window's without
        /// dma-bufs, from.
        frame,

        pub fn format(buffer: Buffer, writer: *std.Io.Writer) error{WriteFailed}!void {
            try writer.writeAll(switch (buffer) {
                .buffers => "the app's buffers",
                .frame => "the buffer frames are read back into",
            });
        }
    };

    /// What commands are recorded for.
    pub const Work = enum(u8) {
        /// The textures' first layout change, in createDevice.
        texture_layout,
        /// A window's or an image's frames.
        frames,

        pub fn format(work: Work, writer: *std.Io.Writer) error{WriteFailed}!void {
            try writer.writeAll(switch (work) {
                .texture_layout => "the textures' first layout",
                .frames => "frames",
            });
        }
    };

    pub fn set(message: *ErrorMessage, failed: ErrorMessage) error{ErrorMessage} {
        message.* = failed;
        return error.ErrorMessage;
    }

    /// The configs' names: the configs are comptime only.
    const pipeline_names = configNames(types.PipelineConfig, pipeline_configs);
    const texture_names = configNames(types.TextureConfig, texture_configs);
    const sampler_names = configNames(types.SamplerConfig, sampler_configs);

    pub fn format(message: *const ErrorMessage, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (message.*) {
            .sop_exited => |exit| try writer.print("{f}", .{exit}),
            .dlopen_vulkan => |*text| try writer.print(
                "sop couldn't load {s}: {f}",
                .{ vulkan_name, text },
            ),
            .access_vulkan_candidate => |candidate| try writer.print(
                "access {s}/{s} failed, errno {d}",
                .{ vulkan_search_dirs[candidate.dir], vulkan_name, candidate.errno },
            ),
            .dlsym_get_instance_proc_addr => |*text| try writer.print(
                "{s} has no vkGetInstanceProcAddr: {f}",
                .{ vulkan_name, text },
            ),
            .alloc => |what| try writer.print(
                "sop ran out of memory for {s}",
                .{switch (what) {
                    .device_list => "the device list",
                    .dmabuf_modifiers => "the dma-buf modifiers",
                }},
            ),
            .realloc_dmabuf_modifiers => try writer.writeAll(
                "sop's realloc of the dma-buf modifiers failed",
            ),
            .ftruncate_window_memfd => |f| try writer.print(
                "{t}'s ftruncate of a window's memfd to {d} bytes failed, errno {d}",
                .{ f.process, f.size, f.errno },
            ),
            .mmap_window_memfd => |errno| try writer.print(
                "sop's mmap of a window's memfd failed, errno {d}",
                .{errno},
            ),
            .no_memory_type => |memory| try writer.print(
                "the device has no memory type for {f}",
                .{memory},
            ),
            .buffer_memory_requirement => |size| try writer.print(
                "the device needs {d} bytes to import the app's {d} bytes of buffers",
                .{ size, buffer_memory_size },
            ),
            inline .vkCreatePipelineLayout, .vkCreateGraphicsPipelines => |f| try writer.print(
                "{t} for pipeline {s} failed with {f}",
                .{ message.*, configName(&pipeline_names, f.pipeline), fmtVkResult(f.result) },
            ),
            .vkCreateShaderModule => |f| try writer.print(
                "vkCreateShaderModule for the {t} shader of pipeline {s} failed with {f}",
                .{ f.stage, configName(&pipeline_names, f.pipeline), fmtVkResult(f.result) },
            ),
            .vkCreateSampler => |f| try writer.print(
                "vkCreateSampler for sampler {s} failed with {f}",
                .{ configName(&sampler_names, f.sampler), fmtVkResult(f.result) },
            ),
            inline .vkCreateImage, .vkBindImageMemory, .vkCreateImageView => |f| try writer.print(
                "{t} for {f} failed with {f}",
                .{ message.*, f.image, fmtVkResult(f.result) },
            ),
            .vkAllocateMemory => |f| try writer.print(
                "vkAllocateMemory for {f} failed with {f}",
                .{ f.memory, fmtVkResult(f.result) },
            ),
            inline .vkCreateBuffer, .vkBindBufferMemory, .vkMapMemory => |f| try writer.print(
                "{t} for {f} failed with {f}",
                .{ message.*, f.buffer, fmtVkResult(f.result) },
            ),
            inline .vkCreateCommandPool,
            .vkAllocateCommandBuffers,
            .vkBeginCommandBuffer,
            .vkEndCommandBuffer,
            .vkCreateFence,
            .vkQueueSubmit,
            .vkWaitForFences,
            => |f| try writer.print(
                "{t} for {f} failed with {f}",
                .{ message.*, f.work, fmtVkResult(f.result) },
            ),
            inline .vkCreateInstance,
            .vkEnumeratePhysicalDevices,
            .vkEnumerateDeviceExtensionProperties,
            .vkCreateDevice,
            .vkCreateDescriptorSetLayout,
            .vkCreateDescriptorPool,
            .vkAllocateDescriptorSets,
            .vkResetFences,
            .vkCreateSemaphore,
            .vkGetSemaphoreFdKHR,
            .vkGetMemoryFdKHR,
            .vkGetImageDrmFormatModifierPropertiesEXT,
            .vkGetMemoryHostPointerPropertiesEXT,
            => |result| try writer.print(
                "{t} failed with {f}",
                .{ message.*, fmtVkResult(result) },
            ),
        }
    }
};

/// The kind of Kind's an error message falls under: memory running out
/// is one of the out_of_*_memory kinds, a lost device device_lost, and so
/// on, each where Kind has it, and other where it doesn't.
fn errorKind(comptime Kind: type, message: ErrorMessage) Kind {
    return switch (message) {
        .sop_exited => kindNamed(Kind, "sop_exited"),
        .alloc, .realloc_dmabuf_modifiers => kindNamed(Kind, "out_of_host_memory"),
        .ftruncate_window_memfd => |f| errnoKind(Kind, f.errno),
        .mmap_window_memfd => |errno| errnoKind(Kind, errno),
        .access_vulkan_candidate => |candidate| errnoKind(Kind, candidate.errno),
        .dlopen_vulkan,
        .dlsym_get_instance_proc_addr,
        .no_memory_type,
        .buffer_memory_requirement,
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

/// How sop ended, when it ended while vow was talking to it.
pub const SopExit = union(enum) {
    code: u8,
    signal: u32,
    signal_core_dumped: u32,

    pub fn format(exit: SopExit, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (exit) {
            .code => |code| try writer.print("sop exited with code {d}", .{code}),
            .signal => |signal| try writer.print(
                "sop was killed by signal {d}",
                .{signal},
            ),
            .signal_core_dumped => |signal| try writer.print(
                "sop was killed by signal {d} and dumped core",
                .{signal},
            ),
        }
    }
};

/// A VkResult by its name, or its number if vulkan-zig has no name for it.
pub fn fmtVkResult(result: vk.Result) std.fmt.Alt(vk.Result, formatVkResult) {
    return .{ .data = result };
}

fn formatVkResult(result: vk.Result, writer: *std.Io.Writer) error{WriteFailed}!void {
    if (std.enums.tagName(vk.Result, result)) |name| return writer.writeAll(name);
    try writer.print("VkResult {d}", .{@backingInt(result)});
}

/// Writes a reply field by field in native byte order: ints widened to
/// whole bytes, enums as their backing int, and a union's tag before its
/// payload.
fn writePayload(comptime T: type, writer: *std.Io.Writer, value: T) error{WriteFailed}!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try writer.writeByte(@intFromBool(value)),
        .int => {
            const wire: std.math.ByteAlignedInt(T) = value;
            try writer.writeAll(std.mem.asBytes(&wire));
        },
        .@"enum" => |info| try writePayload(info.tag_type, writer, @backingInt(value)),
        .array => |info| for (value) |item| try writePayload(info.child, writer, item),
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| {
            try writePayload(Field, writer, @field(value, name));
        },
        .@"union" => |info| {
            try writePayload(info.tag_type.?, writer, value);
            switch (value) {
                inline else => |payload| try writePayload(@TypeOf(payload), writer, payload),
            }
        },
        else => @compileError("no payload encoding for " ++ @typeName(T)),
    }
}

/// The most bytes writePayload writes for a T.
fn maxPayloadSize(comptime T: type) usize {
    // ErrorMessage has a field for every call that can fail
    @setEvalBranchQuota(10_000);
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => @sizeOf(std.math.ByteAlignedInt(T)),
        .@"enum" => |info| maxPayloadSize(info.tag_type),
        .array => |info| info.len * maxPayloadSize(info.child),
        .@"struct" => |info| blk: {
            var size: usize = 0;
            for (info.field_types) |Field| size += maxPayloadSize(Field);
            break :blk size;
        },
        .@"union" => |info| blk: {
            var size: usize = 0;
            for (info.field_types) |Field| size = @max(size, maxPayloadSize(Field));
            break :blk maxPayloadSize(info.tag_type.?) + size;
        },
        else => @compileError("no payload encoding for " ++ @typeName(T)),
    };
}

fn readPayload(comptime T: type, reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!T {
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return switch (try readPayload(u8, reader)) {
            0 => false,
            1 => true,
            else => |byte| std.debug.panic("sop sent bool {d}", .{byte}),
        },
        .int => {
            var wire: std.math.ByteAlignedInt(T) = undefined;
            try reader.readSliceAll(std.mem.asBytes(&wire));
            return std.math.cast(T, wire) orelse
                std.debug.panic("sop sent {d} for a {s}", .{ wire, @typeName(T) });
        },
        .@"enum" => |info| {
            const value = try readPayload(info.tag_type, reader);
            return std.enums.fromInt(T, value) orelse
                std.debug.panic("sop sent unknown {s} {d}", .{ @typeName(T), value });
        },
        .array => |info| {
            var value: T = undefined;
            for (&value) |*item| item.* = try readPayload(info.child, reader);
            return value;
        },
        .@"struct" => |info| {
            var value: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(value, name) = try readPayload(Field, reader);
            }
            return value;
        },
        .@"union" => |info| switch (try readPayload(info.tag_type.?, reader)) {
            inline else => |tag| return @unionInit(
                T,
                @tagName(tag),
                try readPayload(@FieldType(T, @tagName(tag)), reader),
            ),
        },
        else => @compileError("no payload encoding for " ++ @typeName(T)),
    }
}

/// The reply to window_images.
pub const WindowImages = extern struct {
    /// Each image's, the plane's offset in its dma-buf, and the bytes from
    /// one row to the next.
    modifiers: [window_buffer_count]u64,
    offsets: [window_buffer_count]u32,
    strides: [window_buffer_count]u32,
};

/// Fits any one request.
pub const request_buffer_size = @sizeOf(Request);
/// Fits any one message from sop, or a Device.
pub const reply_buffer_size = @max(
    1 + maxPayloadSize(LoadVulkanReply),
    1 + maxPayloadSize(AllocDeviceListReply),
    1 + maxPayloadSize(CreateDeviceReply),
    1 + maxPayloadSize(AttachWindowReply),
    1 + maxPayloadSize(ResizeWindowReply),
    1 + window_images_reply_size,
    1 + maxPayloadSize(CreateImageReply),
    1 + maxPayloadSize(DrawImageReply),
    @sizeOf(Device),
    frame_failed_size,
);

/// dlerror's text, cut to 255 bytes.
pub const vulkan_name = "libvulkan.so.1";

/// Where systems put libvulkan.so.1 that the dynamic linker doesn't search. If
/// its search finds none, sop loads the first of these that has one.
pub const vulkan_search_dirs = [_][]const u8{
    // NixOS: the system profile, with vulkan-loader in systemPackages
    "/run/current-system/sw/lib",
    // NixOS: the graphics drivers, with vulkan-loader in
    // hardware.graphics.extraPackages
    "/run/opengl-driver/lib",
};

pub const Dlerror = struct {
    buf: [255]u8,
    len: u8,

    pub fn format(text: *const Dlerror, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.writeAll(text.buf[0..text.len]);
        if (text.len == text.buf.len) try writer.writeAll("...");
    }
};

pub const Device = extern struct {
    /// Zero terminated, VK_MAX_PHYSICAL_DEVICE_NAME_SIZE.
    name: [256]u8,
    type: Type,
    vendor_id: u32,
    device_id: u32,
    api_version: u32,
    missing: Missing,
    flags: Flags,

    pub const Flags = packed struct(u32) {
        /// sop can export images as dma-bufs, which the display server
        /// reads without a copy.
        dma_buf: bool,
        unused: u31 = 0,
    };

    /// What vow needs that the device doesn't have.
    pub const Missing = enum(u32) {
        nothing,
        vulkan_1_3,
        graphics_queue,
        /// For the shaders' bindless texture and sampler arrays.
        runtime_descriptor_array,
        /// VK_EXT_external_memory_host, for sop to import the app's buffers
        /// from the shared memory. Only with buffers.
        external_memory_host,
        /// Its minImportedHostPointerAlignment is above
        /// host_import_alignment. Only with buffers.
        host_import_alignment,
    };

    /// VkPhysicalDeviceType.
    pub const Type = enum(u32) {
        other = 0,
        integrated_gpu = 1,
        discrete_gpu = 2,
        virtual_gpu = 3,
        cpu = 4,
        _,
    };
};

/// The memory the app and sop both map, at fds.shared. The app writes a
/// window's frame and the buffers it uploads and draws from, then wakes sop
/// with the frame eventfd, and writes them again only after the frame is
/// shown, since the GPU reads the buffers where they are. An image's frame
/// is drawn during draw_image. Both are built by the same
/// compiler from the same vow_config, so they agree on its layout.
pub const Shared = struct {
    frames: Frames(config.WindowId, config.windows),
    image_frames: Frames(config.ImageId, config.images),
    /// Per window, in vow_config's WindowId order: the app sets it once it
    /// wrote the window's frame, then wakes sop with the frame eventfd,
    /// and sop clears it when it takes the frame.
    submitted: [window_count]std.atomic.Value(bool),
    /// Per window: sop sets it once the GPU finished the window's frame,
    /// before presenting it, and the app clears it at submit.
    rendered: [window_count]std.atomic.Value(bool),
    /// Wayland: per window.
    window_releases: [window_count]WindowReleases,
    buffer_memory: [buffer_memory_size]u8 align(host_import_alignment),
};

/// Wayland: a window's buffers' releases, instead of a message per release.
pub const WindowReleases = struct {
    /// Whether the compositor is done with each of the window's buffers,
    /// which sop draws into. sop clears one when it presents it, the app
    /// sets it at its wl_buffer.release, and sop sets them all when the app
    /// sends new buffers.
    released: [window_buffer_count]std.atomic.Value(bool),
    /// Set by sop when it has a frame but no released buffer, then cleared
    /// by the app when it releases one, which wakes sop with the frame
    /// eventfd.
    release_wanted: std.atomic.Value(bool),
};

/// The window's, by its index in WindowId.
pub fn windowReleases(shared: *Shared, index: usize) *WindowReleases {
    return if (window_count == 0) unreachable else &shared.window_releases[index];
}

const modules: []const types.ModuleConfig = config.modules;

/// A draw, by module and then by pipeline, with that pipeline's push
/// constants: instance_count instances of vertex_count vertices, within clip
/// if it has one. Shaders read per-instance data from the app's buffers, by
/// the address Gpu.bufferAddress gives.
pub const Draw = blk: {
    var names: [modules.len][]const u8 = undefined;
    var field_types: [modules.len]type = undefined;
    for (modules, &names, &field_types) |module, *name, *T| {
        name.* = module.name;
        var pipeline_names: [module.pipelines.len][]const u8 = undefined;
        var pipeline_types: [module.pipelines.len]type = undefined;
        for (module.pipelines, &pipeline_names, &pipeline_types) |pipeline, *n, *P| {
            n.* = pipeline.name;
            P.* = struct {
                push: pipeline.Push,
                vertex_count: u32,
                instance_count: u32 = 1,
                clip: ?Clip = null,
            };
        }
        T.* = @Union(
            .auto,
            NameEnum(&pipeline_names),
            &pipeline_names,
            &pipeline_types,
            &@splat(.{}),
        );
    }
    break :blk @Union(.auto, NameEnum(&names), &names, &field_types, &@splat(.{}));
};

/// The pixels a draw can change, from the top left of its window or image.
pub const Clip = struct { x: u16, y: u16, width: u16, height: u16 };

pub const TextureId = SlotId("textures");
pub const SamplerId = SlotId("samplers");
pub const BufferId = SlotId("buffers");

/// A texture's index in the bindless texture array shaders read.
pub fn textureIndex(comptime id: TextureId) u32 {
    return switch (id) {
        inline else => |slot, module| flatIndex("textures", @tagName(module), @backingInt(slot)),
    };
}

/// A sampler's index in the bindless sampler array shaders read.
pub fn samplerIndex(comptime id: SamplerId) u32 {
    return switch (id) {
        inline else => |slot, module| flatIndex("samplers", @tagName(module), @backingInt(slot)),
    };
}

/// Copies a texture's contents from a buffer, its rows packed at its width, from
/// an offset that's a multiple of its texel size.
pub const Upload = struct { buffer: BufferId, offset: u32, texture: TextureId };

/// Draws into the window or image whose frame it's in.
pub fn Pass(comptime max_draws: u32) type {
    return struct {
        /// Null keeps what's there.
        clear: ?[4]f32,
        draw_count: u32,
        draws: [max_draws]Draw,
    };
}

/// A window's frame: the uploads, then the passes. The window is presented
/// after the last pass.
pub fn Frame(comptime id: config.WindowId) type {
    return FrameWith(@field(config.windows, @tagName(id)));
}

/// An image's frame, like a window's, read back after the last pass.
pub fn ImageFrame(comptime id: config.ImageId) type {
    return FrameWith(@field(config.images, @tagName(id)));
}

fn FrameWith(comptime limits: types.FrameLimits) type {
    return struct {
        upload_count: u32 = 0,
        uploads: [limits.max_uploads]Upload = undefined,
        pass_count: u32,
        passes: [limits.max_passes]Pass(limits.max_draws),
    };
}

/// A frame by each Id's name.
fn Frames(
    comptime Id: type,
    comptime limits: std.enums.EnumFieldStruct(Id, types.FrameLimits, null),
) type {
    const ids = std.meta.tags(Id);
    var names: [ids.len][]const u8 = undefined;
    var field_types: [ids.len]type = undefined;
    for (ids, &names, &field_types) |id, *name, *T| {
        name.* = @tagName(id);
        const id_limits = @field(limits, @tagName(id));
        // with no pipeline, Draw has no values, and the error would be an
        // unrelated one from Gpu.init
        if (id_limits.max_draws != 0 and !hasPipeline()) @compileError(std.fmt.comptimePrint(
            "{s}.{s} has max_draws {d}, but no module in vow_config has a pipeline",
            .{ @typeName(Id), @tagName(id), id_limits.max_draws },
        ));
        T.* = FrameWith(id_limits);
    }
    return @Struct(.auto, null, &names, &field_types, &@splat(.{}));
}

fn hasPipeline() bool {
    for (modules) |module| if (module.pipelines.len != 0) return true;
    return false;
}

/// Every buffer at a multiple of 16, in whole pages for sop to import.
pub const buffer_memory_size = blk: {
    var size: usize = 0;
    for (modules) |module| for (module.buffers) |b| {
        size += std.mem.alignForward(usize, b.size, 16);
    };
    break :blk std.mem.alignForward(usize, size, host_import_alignment);
};

/// Of the buffer memory and its size, for sop to import it as Vulkan memory.
pub const host_import_alignment = 4096;

pub fn bufferSize(comptime id: BufferId) usize {
    return switch (id) {
        inline else => |slot, module| {
            return moduleConfig(@tagName(module)).buffers[@backingInt(slot)].size;
        },
    };
}

pub fn bufferOffset(comptime id: BufferId) usize {
    const module_name, const slot = switch (id) {
        inline else => |s, m| .{ @tagName(m), @backingInt(s) },
    };
    var offset: usize = 0;
    for (modules) |module| for (module.buffers, 0..) |b, i| {
        if (std.mem.eql(u8, module.name, module_name) and i == slot) return offset;
        offset += std.mem.alignForward(usize, b.size, 16);
    };
    unreachable;
}

fn moduleConfig(comptime name: []const u8) types.ModuleConfig {
    for (modules) |module| if (std.mem.eql(u8, module.name, name)) return module;
    unreachable;
}

/// The id of a slot of one kind ("textures", "samplers" or "buffers"): a
/// union by module of the module's names for its slots.
fn SlotId(comptime kind: []const u8) type {
    var count: usize = 0;
    for (modules) |module| {
        if (@field(module, kind).len != 0) count += 1;
    }
    var names: [count][]const u8 = undefined;
    var field_types: [count]type = undefined;
    var i: usize = 0;
    for (modules) |module| {
        const slots = @field(module, kind);
        if (slots.len == 0) continue;
        var slot_names: [slots.len][]const u8 = undefined;
        for (slots, &slot_names) |slot, *name| name.* = slot.name;
        names[i] = module.name;
        field_types[i] = NameEnum(&slot_names);
        i += 1;
    }
    return @Union(.auto, NameEnum(&names), &names, &field_types, &@splat(.{}));
}

/// A slot's position among all slots of its kind, in configuration order.
fn flatIndex(
    comptime kind: []const u8,
    comptime module_name: []const u8,
    comptime slot: usize,
) u32 {
    comptime var index: u32 = 0;
    inline for (modules) |module| {
        if (comptime std.mem.eql(u8, module.name, module_name)) return index + slot;
        index += @field(module, kind).len;
    }
    unreachable;
}

/// The WindowId or ImageId at index, which the caller checked is in range.
/// A config can have none, whose enum no int casts to.
pub fn idAt(comptime Id: type, index: usize) Id {
    return if (@typeInfo(Id).@"enum".field_names.len == 0)
        unreachable
    else
        @fromBackingInt(@intCast(index));
}

fn NameEnum(comptime names: []const []const u8) type {
    // an empty exhaustive enum has to be backed by noreturn
    if (names.len == 0) return @Enum(noreturn, .exhaustive, &.{}, &.{});
    var values: [names.len]u16 = undefined;
    for (&values, 0..) |*v, i| v.* = i;
    return @Enum(u16, .exhaustive, names, &values);
}

const std = @import("std");
const vk = @import("vulkan");
const config = @import("vow_config");
