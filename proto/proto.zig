//! What vow and sop share: the requests vow sends sop on their
//! SOCK_STREAM socketpair and sop's replies, the app's configuration, and
//! the memory both map. sop does nothing it isn't asked to. The first
//! request is load_vulkan, sent again only after it fails; sop panics on a
//! request out of order.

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
    /// The sealed memfd of the app's Config, which sop maps read-only.
    pub const config: std.os.linux.fd_t = 7;
    /// The memfd of the memory both map, laid out by Layout.
    pub const shared: std.os.linux.fd_t = 8;
    /// One memfd per window, in Config.windows order, from here up, for
    /// frames shown through shared memory, framesMemfdSize at least: vow
    /// grows it on Wayland, sop on X11.
    pub const window_base: std.os.linux.fd_t = 9;

    /// One memfd per image, in Config.images order, after the windows', for
    /// the pixels of its draws: vow grows it at create_image to
    /// framesMemfdSize at least, and both map it.
    pub fn image(window_count: usize, index: usize) std.os.linux.fd_t {
        return @intCast(window_base + window_count + index);
    }
};

/// Wayland: the XRGB8888 frames in a window's memfd, one for each wl_buffer,
/// frame i at i * frameSize.
pub const window_buffer_count = 2;

pub fn frameStride(width: u16) u32 {
    return @as(u32, width) * 4;
}

pub fn frameSize(width: u16, height: u16) u32 {
    return frameStride(width) * height;
}

/// A window's or image's memfd, holding count frames, in whole pages for sop
/// to import as the memory the GPU copies frames into.
pub fn framesMemfdSize(width: u16, height: u16, count: u32) u32 {
    return std.mem.alignForward(u32, frameSize(width, height) * count, host_import_alignment);
}

/// The most bytes a window's frames or an image's pixels take: a wl_shm
/// pool's size is an int32.
pub const max_frames_size: u32 = std.math.maxInt(i32);

/// Whether count frames at width x height fit in max_frames_size, so that
/// frameSize and framesMemfdSize don't overflow. A window always counts
/// window_buffer_count frames.
pub fn framesFit(width: u16, height: u16, count: u32) bool {
    const size = @as(u64, frameStride(width)) * height * count;
    return std.mem.alignForward(u64, size, host_import_alignment) <= max_frames_size;
}

/// The app's configuration, at the start of the sealed memfd at fds.config,
/// which vow writes from vow_config. Its tables are records elsewhere in the
/// memfd. sop checks it once with ConfigView.init, and the seals keep it
/// checked.
pub const Config = extern struct {
    application_version: u32,
    /// NUL-terminated, as Vulkan takes it.
    application_name: Table(u8),
    windows: Table(FrameLimits),
    images: Table(FrameLimits),
    pipelines: Table(Pipeline),
    textures: Table(Texture),
    samplers: Table(Sampler),
    buffers: Table(Buffer),

    /// count records from offset bytes into the memfd, a multiple of the
    /// record's alignment.
    pub fn Table(comptime T: type) type {
        return extern struct {
            offset: u32,
            count: u32,

            /// Uses T, so each table's type is distinct and can't be read as
            /// another's.
            pub const Item = T;
        };
    }

    /// A window's or image's frame capacities.
    pub const FrameLimits = extern struct {
        max_uploads: u32,
        max_passes: u32,
        max_draws: u32,
        /// At most max_clip_count.
        max_clips: u32,
    };

    pub const Pipeline = extern struct {
        /// SPIR-V words.
        vertex: Table(u32),
        fragment: Table(u32),
        /// A multiple of 4, at most max_push_size.
        push_size: u32,
        topology: Topology,
        blend: Blend,
    };

    pub const Topology = enum(u8) {
        point_list,
        line_list,
        line_strip,
        triangle_list,
        triangle_strip,
        _,
    };

    /// If enabled, each of color and alpha becomes
    /// op(src * the fragment's, dst * the target's).  Otherwise each fragment
    /// replaces what's in the target.
    pub const Blend = extern struct {
        enabled: Enabled,
        color_src: BlendFactor,
        color_dst: BlendFactor,
        color_op: BlendOp,
        alpha_src: BlendFactor,
        alpha_dst: BlendFactor,
        alpha_op: BlendOp,

        pub const Enabled = enum(u8) { no, yes, _ };
    };

    /// Vulkan's VkBlendFactor values.
    pub const BlendFactor = enum(u8) {
        zero = 0,
        one = 1,
        src_color = 2,
        one_minus_src_color = 3,
        dst_color = 4,
        one_minus_dst_color = 5,
        src_alpha = 6,
        one_minus_src_alpha = 7,
        dst_alpha = 8,
        one_minus_dst_alpha = 9,
        _,
    };

    /// Vulkan's VkBlendOp values. min and max ignore the factors.
    pub const BlendOp = enum(u8) {
        add = 0,
        subtract = 1,
        reverse_subtract = 2,
        min = 3,
        max = 4,
        _,
    };

    pub const Texture = extern struct {
        width: u16,
        height: u16,
        format: Format,

        /// Its pixels' size in bytes, with rows packed at its width.
        pub fn size(texture: *const Texture) usize {
            return @as(usize, texture.width) * texture.height * texture.format.texelSize();
        }
    };

    pub const Format = enum(u8) {
        bgra8_unorm,
        r8_unorm,
        _,

        pub fn texelSize(format: Format) u8 {
            return switch (format) {
                .bgra8_unorm => 4,
                .r8_unorm => 1,
                _ => unreachable,
            };
        }
    };

    pub const Sampler = extern struct { filter: Filter };

    pub const Filter = enum(u8) { nearest, linear, _ };

    pub const Buffer = extern struct { size: u32 };
};

/// A buffer's room in buffer memory, which keeps the next one 16-byte aligned.
pub fn bufferSpan(size: u32) usize {
    return std.mem.alignForward(usize, size, 16);
}

/// Vulkan's minimum maxPushConstantsSize, which every device has.
pub const max_push_size = 128;

/// Clip.Index.none is the last u16.
pub const max_clip_count = std.math.maxInt(u16);

/// The Config in a memfd, checked, with its tables as slices into it.
pub const ConfigView = struct {
    application_version: u32,
    application_name: [:0]const u8,
    windows: []const Config.FrameLimits,
    images: []const Config.FrameLimits,
    pipelines: []const Config.Pipeline,
    textures: []const Config.Texture,
    samplers: []const Config.Sampler,
    buffers: []const Config.Buffer,
    layout: Layout,
    /// The whole memfd.
    memory: []align(@alignOf(Config)) const u8,

    /// memory is the whole memfd.
    pub fn init(
        memory: []align(@alignOf(Config)) const u8,
        err: *ConfigError,
    ) error{ConfigError}!ConfigView {
        if (memory.len < @sizeOf(Config)) return err.set(.{ .small = memory.len });
        const config: *const Config = @ptrCast(memory.ptr);
        const name = try table(u8, memory, config.application_name, "application_name", err);
        if (name.len == 0 or name[name.len - 1] != 0) {
            return err.set(.{ .unterminated_name = name.len });
        }
        var view: ConfigView = .{
            .application_version = config.application_version,
            .application_name = name[0 .. name.len - 1 :0],
            .windows = try table(Config.FrameLimits, memory, config.windows, "windows", err),
            .images = try table(Config.FrameLimits, memory, config.images, "images", err),
            .pipelines = try table(Config.Pipeline, memory, config.pipelines, "pipelines", err),
            .textures = try table(Config.Texture, memory, config.textures, "textures", err),
            .samplers = try table(Config.Sampler, memory, config.samplers, "samplers", err),
            .buffers = try table(Config.Buffer, memory, config.buffers, "buffers", err),
            .layout = undefined,
            .memory = memory,
        };
        // Operation.index holds a window's or image's index
        const max_index = std.math.maxInt(@FieldType(Operation, "index"));
        if (view.windows.len > max_index) {
            return err.set(.{ .count = .{ .what = "windows", .count = view.windows.len } });
        }
        if (view.images.len > max_index) {
            return err.set(.{ .count = .{ .what = "images", .count = view.images.len } });
        }
        // Draw.pipeline, and ErrorMessage's indices
        inline for (.{ "pipelines", "textures", "samplers" }) |field| {
            if (@field(view, field).len > std.math.maxInt(u16)) {
                return err.set(.{ .count = .{ .what = field, .count = @field(view, field).len } });
            }
        }
        for ([_][]const Config.FrameLimits{ view.windows, view.images }, [_]Record.Kind{
            .window,
            .image,
        }) |all, kind| for (all, 0..) |limits, index| {
            if (limits.max_clips > max_clip_count) return err.set(.{ .value = .{
                .of = .{ .kind = kind, .index = index },
                .field = "max_clips",
                .value = limits.max_clips,
            } });
        };
        for (view.pipelines, 0..) |*pipeline, index| {
            const of: Record = .{ .kind = .pipeline, .index = index };
            for ([_]Config.Table(u32){ pipeline.vertex, pipeline.fragment }, [_][]const u8{
                "vertex shader",
                "fragment shader",
            }) |shader_table, what| {
                const words = try tableOf(u32, memory, shader_table, what, of, err);
                if (words.len < 5 or words[0] != spirv_magic) return err.set(.{ .shader = .{
                    .what = what,
                    .pipeline = index,
                    .words = words.len,
                    .first_word = if (words.len == 0) 0 else words[0],
                } });
            }
            if (pipeline.push_size % 4 != 0 or pipeline.push_size > max_push_size) {
                return err.set(.{ .value = .{
                    .of = of,
                    .field = "push_size",
                    .value = pipeline.push_size,
                } });
            }
            try checkNamed(Config.Topology, pipeline.topology, of, "topology", err);
            try checkNamed(Config.Blend.Enabled, pipeline.blend.enabled, of, "blend.enabled", err);
            inline for (.{ "color_src", "color_dst", "alpha_src", "alpha_dst" }) |field| {
                const factor = @field(pipeline.blend, field);
                try checkNamed(Config.BlendFactor, factor, of, "blend." ++ field, err);
            }
            inline for (.{ "color_op", "alpha_op" }) |field| {
                const op = @field(pipeline.blend, field);
                try checkNamed(Config.BlendOp, op, of, "blend." ++ field, err);
            }
        }
        for (view.textures, 0..) |texture, index| {
            const of: Record = .{ .kind = .texture, .index = index };
            try checkNamed(Config.Format, texture.format, of, "format", err);
            if (texture.width == 0) {
                return err.set(.{ .value = .{ .of = of, .field = "width", .value = 0 } });
            }
            if (texture.height == 0) {
                return err.set(.{ .value = .{ .of = of, .field = "height", .value = 0 } });
            }
        }
        for (view.samplers, 0..) |sampler, index| {
            const of: Record = .{ .kind = .sampler, .index = index };
            try checkNamed(Config.Filter, sampler.filter, of, "filter", err);
        }
        view.layout = Layout.init(&view) orelse return err.set(.too_large);
        return view;
    }

    /// Each window's frame, then each image's, in memory, the whole shared
    /// mapping.
    pub fn mapFrames(
        view: *const ConfigView,
        memory: [*]align(frame_alignment) u8,
        frames: []Frame,
    ) void {
        std.debug.assert(frames.len == view.windows.len + view.images.len);
        var offset = view.layout.frames_offset;
        for (frames, 0..) |*frame, index| {
            const limits = if (index < view.windows.len)
                view.windows[index]
            else
                view.images[index - view.windows.len];
            frame.* = Layout.frameAt(memory, offset, limits, view.layout.largest_push_size);
            offset += Layout.sharedFrameSize(limits, view.layout.largest_push_size).?;
        }
    }

    /// A buffer's offset in buffer memory.
    pub fn bufferOffset(view: *const ConfigView, index: usize) usize {
        var offset: usize = 0;
        for (view.buffers[0..index]) |buffer| offset += bufferSpan(buffer.size);
        return offset;
    }

    /// memory: the whole shared mapping, of layout.size.
    pub fn shared(view: *const ConfigView, memory: []align(std.heap.page_size_min) u8) Shared {
        std.debug.assert(memory.len == view.layout.size);
        const syncs: [*]WindowSync = @ptrCast(@alignCast(
            memory.ptr + view.layout.window_syncs_offset,
        ));
        return .{
            .status = @ptrCast(memory.ptr),
            .window_syncs = syncs[0..view.windows.len],
            .buffer_memory = @alignCast(
                memory[view.layout.buffer_memory_offset..][0..view.layout.buffer_memory_size],
            ),
        };
    }

    /// A pipeline's shader, which init checked.
    pub fn shader(view: *const ConfigView, words: Config.Table(u32)) []const u32 {
        const items: [*]const u32 = @ptrCast(@alignCast(view.memory.ptr + words.offset));
        return items[0..words.count];
    }

    fn table(
        comptime T: type,
        memory: []const u8,
        t: Config.Table(T),
        what: []const u8,
        err: *ConfigError,
    ) error{ConfigError}![]const T {
        return tableOf(T, memory, t, what, null, err);
    }

    /// of: the record whose table it is, if it's not the Config's own.
    fn tableOf(
        comptime T: type,
        memory: []const u8,
        t: Config.Table(T),
        what: []const u8,
        of: ?Record,
        err: *ConfigError,
    ) error{ConfigError}![]const T {
        const size = @as(u64, t.count) * @sizeOf(T);
        if (t.offset % @alignOf(T) != 0 or t.offset > memory.len or
            memory.len - t.offset < size)
        {
            return err.set(.{ .table = .{
                .what = what,
                .of = of,
                .offset = t.offset,
                .count = t.count,
                .memory_size = memory.len,
            } });
        }
        const items: [*]const T = @ptrCast(@alignCast(memory.ptr + t.offset));
        return items[0..t.count];
    }

    /// E is non-exhaustive, so any byte in the memfd is one, named or not.
    fn checkNamed(
        comptime E: type,
        value: E,
        of: Record,
        field: []const u8,
        err: *ConfigError,
    ) error{ConfigError}!void {
        switch (value) {
            _ => return err.set(.{ .value = .{
                .of = of,
                .field = field,
                .value = @backingInt(value),
            } }),
            else => {},
        }
    }
};

/// A window, image, pipeline, texture or sampler in the configuration.
pub const Record = struct {
    kind: Kind,
    index: usize,

    pub const Kind = enum { window, image, pipeline, texture, sampler };
};

const spirv_magic = 0x07230203;

pub const ConfigError = union(enum) {
    /// The memfd's size, smaller than a Config.
    small: usize,
    /// Out of the memfd, or misaligned.
    table: struct {
        what: []const u8,
        of: ?Record,
        offset: u32,
        count: u32,
        memory_size: usize,
    },
    count: struct { what: []const u8, count: usize },
    value: struct { of: Record, field: []const u8, value: u64 },
    /// The application name's size, which doesn't end in a NUL byte.
    unterminated_name: usize,
    /// Under SPIR-V's 5 word header, or without its magic number.
    shader: struct { what: []const u8, pipeline: usize, words: usize, first_word: u32 },
    /// The shared memory it lays out is larger than the address space.
    too_large,

    pub fn set(err: *ConfigError, value: ConfigError) error{ConfigError} {
        err.* = value;
        return error.ConfigError;
    }

    pub fn format(err: ConfigError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .small => |size| try writer.print(
                "the configuration's memfd is {d} bytes, smaller than its {d} byte header",
                .{ size, @sizeOf(Config) },
            ),
            .table => |t| {
                try writer.writeAll("the configuration's ");
                if (t.of) |of| try writer.print("{t} {d}'s ", .{ of.kind, of.index });
                try writer.print(
                    "{s} table, {d} records at offset {d}, is misaligned or past the end " ++
                        "of its {d} byte memfd",
                    .{ t.what, t.count, t.offset, t.memory_size },
                );
            },
            .count => |c| try writer.print(
                "the configuration has {d} {s}, more than sop can number",
                .{ c.count, c.what },
            ),
            .value => |v| try writer.print(
                "the configuration's {t} {d} has {s} {d}, which isn't valid",
                .{ v.of.kind, v.of.index, v.field, v.value },
            ),
            .unterminated_name => |size| try writer.print(
                "the configuration's application name, of {d} bytes, doesn't end in a NUL byte",
                .{size},
            ),
            .shader => |shader| if (shader.words < 5) try writer.print(
                "the configuration's {s} of pipeline {d} is {d} words, under SPIR-V's " ++
                    "5 word header",
                .{ shader.what, shader.pipeline, shader.words },
            ) else try writer.print(
                "the configuration's {s} of pipeline {d} starts with 0x{x:0>8}, not " ++
                    "SPIR-V's magic number 0x{x:0>8}",
                .{ shader.what, shader.pipeline, shader.first_word, spirv_magic },
            ),
            .too_large => try writer.writeAll(
                "the configuration's shared memory is larger than the address space",
            ),
        }
    }
};

/// Where everything is in the memory both map, from the Config, so vow and
/// sop agree on it. In order: the Status, each window's WindowSync, each
/// window's frame then each image's, and the app's buffers.
pub const Layout = struct {
    /// The largest of the pipelines' push_size: the push constants range of
    /// the pipeline layout every pipeline shares, and each draw's room in a
    /// frame's push.
    largest_push_size: u32,
    window_syncs_offset: usize,
    /// The first window's frame.  The others follow it in order.
    frames_offset: usize,
    buffer_memory_offset: usize,
    /// Every buffer at a multiple of 16, in whole pages for sop to import.
    buffer_memory_size: usize,
    size: usize,

    /// Null if it's larger than the address space.
    pub fn init(view: *const ConfigView) ?Layout {
        var max_push: u32 = 0;
        for (view.pipelines) |pipeline| max_push = @max(max_push, pipeline.push_size);
        const window_syncs_offset = std.mem.alignForward(
            usize,
            @sizeOf(Status),
            @alignOf(WindowSync),
        );
        const frames_offset = add(
            window_syncs_offset,
            mul(view.windows.len, @sizeOf(WindowSync)) orelse return null,
        ) orelse return null;
        var offset = frames_offset;
        for ([_][]const Config.FrameLimits{ view.windows, view.images }) |all| for (all) |limits| {
            offset = add(offset, sharedFrameSize(limits, max_push) orelse return null) orelse
                return null;
        };
        var buffer_memory_size: usize = 0;
        for (view.buffers) |buffer| buffer_memory_size = add(
            buffer_memory_size,
            bufferSpan(buffer.size),
        ) orelse return null;
        buffer_memory_size = alignUp(buffer_memory_size, host_import_alignment) orelse
            return null;
        const buffer_memory_offset = alignUp(offset, host_import_alignment) orelse return null;
        return .{
            .largest_push_size = max_push,
            .window_syncs_offset = window_syncs_offset,
            .frames_offset = frames_offset,
            .buffer_memory_offset = buffer_memory_offset,
            .buffer_memory_size = buffer_memory_size,
            .size = add(buffer_memory_offset, buffer_memory_size) orelse return null,
        };
    }

    /// A frame's size in the shared memory, a multiple of frame_alignment. The
    /// first window's is at frames_offset, and each next one follows.
    pub fn sharedFrameSize(limits: Config.FrameLimits, max_push: u32) ?usize {
        var size: usize = frame_counts_size;
        size = add(size, mul(limits.max_uploads, @sizeOf(Upload)) orelse return null) orelse
            return null;
        size = add(size, mul(limits.max_passes, @sizeOf(Pass)) orelse return null) orelse
            return null;
        size = add(size, mul(limits.max_draws, @sizeOf(Draw)) orelse return null) orelse
            return null;
        size = add(size, mul(limits.max_clips, @sizeOf(Clip)) orelse return null) orelse
            return null;
        const push = mul(limits.max_draws, max_push) orelse return null;
        size = add(size, push) orelse return null;
        return alignUp(size, frame_alignment);
    }

    fn frameAt(
        memory: [*]align(frame_alignment) u8,
        offset: usize,
        limits: Config.FrameLimits,
        max_push: u32,
    ) Frame {
        var at = offset + frame_counts_size;
        const uploads = sliceAt(Upload, memory, &at, limits.max_uploads);
        const passes = sliceAt(Pass, memory, &at, limits.max_passes);
        const draws = sliceAt(Draw, memory, &at, limits.max_draws);
        const clips = sliceAt(Clip, memory, &at, limits.max_clips);
        const push_size = @as(usize, limits.max_draws) * max_push;
        const push: []align(4) u8 = @alignCast(memory[at..][0..push_size]);
        return .{
            .counts = @ptrCast(@alignCast(memory + offset)),
            .uploads = uploads,
            .passes = passes,
            .draws = draws,
            .clips = clips,
            .push = push,
        };
    }

    fn sliceAt(comptime T: type, memory: [*]u8, at: *usize, count: usize) []T {
        // each slice starts where the one before ended, from a 4-byte boundary
        comptime std.debug.assert(@alignOf(T) <= 4 and @sizeOf(T) % 4 == 0);
        const items: [*]T = @ptrCast(@alignCast(memory + at.*));
        at.* += count * @sizeOf(T);
        return items[0..count];
    }

    fn add(a: usize, b: usize) ?usize {
        return std.math.add(usize, a, b) catch null;
    }

    fn mul(a: usize, b: usize) ?usize {
        return std.math.mul(usize, a, b) catch null;
    }

    fn alignUp(value: usize, alignment: usize) ?usize {
        return (add(value, alignment - 1) orelse return null) & ~(alignment - 1);
    }
};

/// Of each frame in the shared memory, so each starts on its own cache line.
pub const frame_alignment = std.atomic.cache_line;
const frame_counts_size = std.mem.alignForward(usize, @sizeOf(FrameCounts), 4);

/// How many of a frame's uploads, passes, draws and clips the app wrote,
/// at the start of the frame. The arrays follow, each as long as its limit.
pub const FrameCounts = extern struct {
    upload_count: u32,
    pass_count: u32,
    draw_count: u32,
    clip_count: u32,
    /// The bytes of push the draws use, where vow puts the next draw's push
    /// constants. sop sums the draws' push sizes as it records them instead.
    push_size: u32,
};

/// Copies a texture's contents from a buffer. The rows are packed at the
/// texture's width, starting at an offset in the buffer that's a multiple of
/// the texel size.
pub const Upload = extern struct {
    buffer: u32,
    texture: u32,
    offset: u32,
};

/// A render pass into the window or image, of the frame's draws from
/// first_draw to the next pass's first_draw, or to the frame's draw_count.
/// The first pass's first_draw is 0.
pub const Pass = extern struct {
    /// With load_op clear.
    clear: [4]f32,
    first_draw: u32,
    load_op: LoadOp,

    pub const LoadOp = enum(u32) { clear, keep, _ };
};

/// It draws instance_count instances of vertex_count vertices with a
/// pipeline, within clip unless it's none, with the pipeline's push_size
/// bytes of the frame's push, right after the draws' before it.
pub const Draw = extern struct {
    pipeline: u16,
    clip: Clip.Index,
    vertex_count: u32,
    instance_count: u32,
};

/// The pixels a draw can change, from the top left of its window or image.
pub const Clip = extern struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,

    /// Of a clip in the frame's clips.
    pub const Index = enum(u16) {
        none = std.math.maxInt(u16),
        _,
    };
};

/// A window's or image's frame in the shared memory: its counts, then its
/// arrays, each as long as its limit. For a window, sop presents after the
/// last pass. For an image, the app reads the pixels back.
pub const Frame = struct {
    counts: *FrameCounts,
    uploads: []Upload,
    passes: []Pass,
    draws: []Draw,
    clips: []Clip,
    push: []align(4) u8,
};

pub const RequestTag = @typeInfo(Request).@"union".tag_type.?;

pub const Request = union(enum) {
    /// Whether sop acks and replies to the request. The others have no reply.
    pub fn replies(request: std.meta.Tag(Request)) bool {
        return switch (request) {
            .dealloc_device_list, .window_buffers, .draw_image => false,
            else => true,
        };
    }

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
    /// replies with a CreateDeviceReply, which can take the driver long. The
    /// app sends nothing in between.
    create_device: CreateDevice,
    /// sop destroys the logical device, once the GPU is done with it, then
    /// replies with only the reply header, which can take the GPU or the
    /// driver long. The app sends nothing in between.
    destroy_device,
    /// A window the app just created, for sop to present into. sop
    /// replies with an AttachWindowReply; on failure the window isn't
    /// attached.
    attach_window: Window,
    /// The window's index, for sop to stop presenting into it and free
    /// what it has for it. sop replies with only the reply header once the
    /// display server has its requests about the window, so the app can
    /// destroy it after.
    detach_window: u32,
    /// As detach_window, for an X11 window display reported destroyed,
    /// whose frame in flight sop drops. sop exits if the X server didn't
    /// destroy it.
    detach_destroyed_window: u32,
    /// sop replies with a ResizeWindowReply. On failure the window stays
    /// attached but takes no frame until a resize succeeds.
    resize_window: Resize,
    /// Wayland: the wl_buffers the app made for the window's frames at its
    /// size, in place of any before. No reply.
    window_buffers: WindowBuffers,
    /// Wayland, when create_device said windows get dma-buf images: the
    /// window's index. sop replies with a WindowImagesReply, of its
    /// images at its size; on success their window_buffer_count fds come
    /// attached to the reply's Message, then with explicit sync the fds of
    /// each image's DRM syncobj timeline.
    window_images: u32,
    /// Wayland, when create_device said windows get no dma-buf images, with
    /// host_memory dma_buf: the window's index. sop replies with a
    /// WindowFramesReply; on success the fd of the dma-buf the window's
    /// frames go in comes attached to the reply's Message, holding
    /// window_buffer_count frames, frame i at i * frameSize.
    window_frames: u32,
    /// An image for frames that aren't shown, which the app reads back, after
    /// vow grew its memfd to its pixels, with host_memory memfd. sop replies
    /// with a CreateImageReply; on failure the image isn't created.
    create_image: Image,
    /// The image's index, for sop to free it, then reply with only the
    /// reply header.
    destroy_image: u32,
    /// The image's index, for sop to draw its frame in shared. No reply:
    /// sop sends an ImageDrawn once the GPU is done.
    draw_image: u32,

    /// modifier_count u64s follow it: on Wayland the XRGB8888 dma-buf
    /// modifiers the compositor takes, of which sop keeps the ones the
    /// device renders window images with.
    pub const CreateDevice = extern struct {
        /// The device's index in the list.
        index: u32,
        modifier_count: u16,
        /// 1 if the Wayland compositor takes linux-drm-syncobj-v1 timelines,
        /// for explicit sync with dma-buf windows, or 0.
        explicit_sync: u8,
    };

    pub const Window = extern struct {
        /// The window's index in Config.windows.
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
        /// With explicit sync, the window's wp_linux_drm_syncobj_surface_v1,
        /// and the wp_linux_drm_syncobj_timeline_v1 of each buffer, on the
        /// timeline window_images sent with it. 0 without.
        syncobj_surface: u32,
        timelines: [window_buffer_count]u32,
    };

    pub const Image = extern struct {
        /// The image's index in Config.images.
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

/// The first byte of everything sop sends. vow waits for one ack, reply,
/// released, or returned at a time, and checks that it's for the request or
/// operation it waits on. An event, a FrameFailed or ImageDrawn of event_size
/// bytes in all, can come at any time.
pub const Header = packed struct(u8) {
    kind: Kind,
    /// The request's tag with ack, reply, and released, the operation's kind
    /// with returned, and 0 with an event.
    what: u5,

    pub const Kind = enum(u3) {
        /// Of a request that replies, once sop takes it, before it handles
        /// it, so the reply's timeout starts when sop starts the request.
        ack,
        reply,
        /// sop served a request and returned to its main loop, with vow
        /// waiting for it in Shared.owner.
        released,
        /// sop returned to its main loop from operations of its own, the last
        /// one in what, with vow waiting for it in Shared.owner.
        returned,
        frame_failed,
        image_drawn,
    };

    pub const frame_failed: Header = .{ .kind = .frame_failed, .what = 0 };
    pub const image_drawn: Header = .{ .kind = .image_drawn, .what = 0 };

    pub fn ofRequest(kind: Kind, request: RequestTag) Header {
        return .{ .kind = kind, .what = @intCast(@backingInt(request)) };
    }

    pub fn returnedFrom(operation: Operation.Kind) Header {
        return .{ .kind = .returned, .what = @intCast(@backingInt(operation)) };
    }

    pub fn format(header: Header, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (header.kind) {
            .ack, .reply, .released => if (std.enums.fromInt(RequestTag, header.what)) |request| {
                try writer.print("{t} of {t}", .{ header.kind, request });
            } else try writer.print("{t} of unknown request {d}", .{ header.kind, header.what }),
            .returned => if (std.enums.fromInt(Operation.Kind, header.what)) |operation| {
                try writer.print("returned from {t}", .{operation});
            } else try writer.print("returned from unknown operation {d}", .{header.what}),
            .frame_failed, .image_drawn => try writer.print("{t}", .{header.kind}),
        }
    }

    comptime {
        for (@typeInfo(RequestTag).@"enum".field_values) |value| std.debug.assert(value < 32);
        for (@typeInfo(Operation.Kind).@"enum".field_values) |value| std.debug.assert(value < 32);
    }
};

/// A frame sop couldn't draw. A frame it draws needs no message: the
/// display server tells the app when it's shown.
pub const FrameFailed = struct {
    /// The window's index.
    window: u32,
    err: FrameError,

    pub fn write(failed: *const FrameFailed, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writeEvent(FrameFailed, writer, .frame_failed, failed);
    }

    /// From the bytes after the Header.
    pub fn parse(bytes: *const [event_size - 1]u8) FrameFailed {
        var fixed: std.Io.Reader = .fixed(bytes);
        return readPayload(FrameFailed, &fixed) catch unreachable;
    }
};

/// An image's draw the GPU is done with, for a draw_image.
pub const ImageDrawn = struct {
    /// The image's index.
    image: u32,
    result: union(enum) {
        /// Its pixels are at the start of its memfd, BGRA rows packed at its
        /// width.
        success,
        err: FrameError,
    },

    pub fn write(drawn: *const ImageDrawn, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writeEvent(ImageDrawn, writer, .image_drawn, drawn);
    }

    /// From the bytes after the Header.
    pub fn parse(bytes: *const [event_size - 1]u8) ImageDrawn {
        var fixed: std.Io.Reader = .fixed(bytes);
        return readPayload(ImageDrawn, &fixed) catch unreachable;
    }
};

pub const event_size = 1 + @max(maxPayloadSize(FrameFailed), maxPayloadSize(ImageDrawn));

/// Writes the Header and the event, padded to event_size.
fn writeEvent(
    comptime Event: type,
    writer: *std.Io.Writer,
    header: Header,
    event: *const Event,
) error{WriteFailed}!void {
    var bytes: [event_size]u8 = @splat(0);
    var fixed: std.Io.Writer = .fixed(&bytes);
    fixed.writeByte(@bitCast(header)) catch unreachable;
    writePayload(Event, &fixed, event.*) catch unreachable;
    try writer.writeAll(&bytes);
}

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
        /// and the compositor take, or sop copies their frames into memory
        /// the display server maps.
        dmabuf: bool,
        host_memory: HostMemory,
        /// The device address of the app's buffers, 0 with no buffers.
        buffer_address: u64,
        /// Whether dma-buf windows get explicit sync: the app asked for it,
        /// and the device's render node has syncobj timelines.
        explicit_sync: bool,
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
    /// dma-bufs, which the display server reads without a copy.
    dmabuf,
    /// Frames copied into shared memory, for MIT-SHM on X11 or wl_shm on
    /// Wayland.
    shm,
    /// Frames the GPU copies into linear dma-bufs, which the display server
    /// reads without a copy of its own, on an X server without DRI3 1.2.
    linear_dmabuf,
};

/// How the memory both the CPU and the GPU reach is made: the app's
/// buffers, and the frames of windows without dma-bufs and of images.
pub const HostMemory = enum(u8) {
    /// vow makes memfds, and sop imports them.
    memfd,
    /// sop allocates the memory and exports it as dma-bufs, which vow maps,
    /// on a driver that can't import host memory, or refuses to import
    /// memory backed by a file (RADV).
    /// The buffers' dma-buf comes attached to the CreateDeviceReply.
    dma_buf,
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

pub const WindowFramesReply = union(enum) {
    success,
    err: NewWindowImagesError,

    pub fn write(reply: *const WindowFramesReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(WindowFramesReply, writer, reply.*);
    }

    pub fn read(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!WindowFramesReply {
        return readPayload(WindowFramesReply, reader);
    }
};

/// With host_memory dma_buf, a success comes with the fd of the dma-buf the
/// image's pixels go in attached.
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

/// The most bytes a WindowImagesReply takes, after its Header.
pub const window_images_reply_size = maxPayloadSize(WindowImagesReply);

pub const LoadVulkanError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't reply within the call's timeout, or was stuck in an
        /// operation before it. Call Gpu.deinit, which logs where sop is stuck,
        /// then start a new Gpu.
        timed_out,
        /// The system has no Vulkan. The app can only continue without the GPU.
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
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't reply within the call's timeout, or was stuck in an
        /// operation before it. Call Gpu.deinit, which logs where sop is stuck,
        /// then start a new Gpu.
        timed_out,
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
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// The device was lost. Create it again.
        device_lost,
        /// The driver is still creating the device, and might never finish. Call
        /// deinit to kill sop, then start a new Gpu to try again. Or wait longer
        /// with extendTimeout, as after startCreateDevice. With the message
        /// sop_timed_out, vow didn't send the request, and only deinit is left.
        timed_out,
        out_of_host_memory,
        /// Another device might have enough memory.
        out_of_device_memory,
        /// Nothing to do but report it.
        other,
    };

    pub fn init(message: ErrorMessage) CreateDeviceError {
        return .{ .kind = errorKind(Kind, message), .message = message };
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
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't reply within the call's timeout, or was stuck in an
        /// operation before it. Call Gpu.deinit, which logs where sop is stuck,
        /// then start a new Gpu.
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
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't reply within the call's timeout, or was stuck in an
        /// operation before it. Call Gpu.deinit, which logs where sop is stuck,
        /// then start a new Gpu.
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
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't reply within the call's timeout, or was stuck in an
        /// operation before it. Call Gpu.deinit, which logs where sop is stuck,
        /// then start a new Gpu.
        timed_out,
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
        /// sop exited. Start a new Gpu, which starts a new sop.
        sop_exited,
        /// sop didn't reply within the call's timeout, or was stuck in an
        /// operation before it. Call Gpu.deinit, which logs where sop is stuck,
        /// then start a new Gpu.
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

/// Why a window's frame, or an image's draw, failed.
pub const FrameError = struct {
    kind: Kind,
    message: ErrorMessage,

    /// What an app can do about it.
    pub const Kind = enum(u8) {
        /// The device was lost. To recover, detach every window, destroy every
        /// image, and destroy the device, then create them all again. Or call deinit
        /// and start a new Gpu.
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

/// What failed, for formatting into an error message. Every error has a
/// message, alongside the kind that the app acts on. Anything the app should
/// act on goes in the kind instead. Each failed call's field is named after
/// the call.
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
    /// Of the memfd createDevice tries to import, to learn whether the driver
    /// imports memory backed by a file.
    import_probe: struct { call: enum(u8) { memfd_create, ftruncate, mmap }, errno: u16 },
    /// The driver refuses to import memory backed by a file and can't export
    /// dma-bufs, so the CPU and the GPU have no memory to share.
    no_shared_memory,
    /// Frames over max_frames_size.
    too_large: struct { width: u16, height: u16, frame_count: u32 },
    /// vow's, of an image's memfd for its pixels.
    ftruncate_image_memfd: struct { size: u64, errno: u16 },
    mmap_image_memfd: struct { process: enum(u8) { vow, sop }, errno: u16 },
    /// vow's, with host_memory dma_buf, of the dma-buf sop exported.
    mmap_dma_buf: struct { memory: enum(u8) { buffers, image_pixels }, errno: u16 },
    no_memory_type: Memory,
    /// The size the device needs to import buffer's memory, which is more
    /// than the memory's size.
    host_import_requirement: struct { buffer: Buffer, required: u64, size: u64 },
    /// The layout the driver gave a window's linear dma-buf, which DRI3 1.0
    /// can't describe.
    linear_layout: struct { size: u64, stride: u64, offset: u64 },
    /// For explicit sync, on the device's render node.
    drm: struct {
        call: enum(u8) {
            open_render_node,
            get_cap,
            eventfd,
            syncobj_create,
            syncobj_handle_to_fd,
        },
        errno: u16,
    },

    /// vow stopped waiting for sop's reply after ms, with sop at driver_step.
    /// The error's type says which request it waited on.
    timed_out: struct { ms: u32, driver_step: DriverStep },
    /// vow stopped waiting for sop, which was in operation, after the timeout
    /// of the call that started it.
    sop_timed_out: struct {
        operation: Operation,
        ms: u32,
        wait: enum(u8) {
            reply,
            /// For sop to return from operation, so vow didn't send the
            /// request.
            return_for_request,
            rest_of_message,
        },
    },
    vkCreateInstance: vk.Result,
    vkEnumeratePhysicalDevices: vk.Result,
    vkEnumerateDeviceExtensionProperties: vk.Result,
    vkCreateDevice: vk.Result,
    vkCreateDescriptorSetLayout: vk.Result,
    vkCreatePipelineLayout: vk.Result,
    /// pipeline is its index in Config.pipelines.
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
    /// sampler is its index in Config.samplers.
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
    /// Of the linear images a window's frames are copied into.
    vkGetPhysicalDeviceImageFormatProperties2: vk.Result,

    /// An image sop makes. texture is its index in Config.textures.
    pub const Image = union(enum) {
        texture: u16,
        /// One a window's frames are rendered straight into, exported as a
        /// dma-buf.
        dmabuf,
        /// The one an image's frames, or a window's without dma-bufs, are
        /// rendered into, then copied into a frame buffer.
        frame,
        /// One a window's frames are copied into, exported as a linear
        /// dma-buf.
        linear,

        /// With a texture by its name.
        fn named(image: Image, names: ?*const Names) std.fmt.Alt(NamedImage, formatNamedImage) {
            return .{ .data = .{ .image = image, .names = names } };
        }

        const NamedImage = struct { image: Image, names: ?*const Names };

        fn formatNamedImage(n: NamedImage, writer: *std.Io.Writer) error{WriteFailed}!void {
            switch (n.image) {
                .texture => |texture| try writer.print(
                    "texture {f}",
                    .{fmtName(n.names, .textures, texture)},
                ),
                .dmabuf => try writer.writeAll("a window's dma-buf"),
                .frame => try writer.writeAll("the image frames are rendered into"),
                .linear => try writer.writeAll("a window's linear dma-buf"),
            }
        }
    };

    pub const Memory = union(enum) {
        texture: u16,
        buffers,
        dmabuf,
        frame_image,
        frame_buffer,
        import_probe,
        linear,

        /// With a texture by its name.
        fn named(memory: Memory, names: ?*const Names) std.fmt.Alt(NamedMemory, formatNamedMemory) {
            return .{ .data = .{ .memory = memory, .names = names } };
        }

        const NamedMemory = struct { memory: Memory, names: ?*const Names };

        fn formatNamedMemory(n: NamedMemory, writer: *std.Io.Writer) error{WriteFailed}!void {
            switch (n.memory) {
                .texture => |texture| try writer.print(
                    "texture {f}",
                    .{fmtName(n.names, .textures, texture)},
                ),
                .buffers => try writer.writeAll("the app's buffers"),
                .dmabuf => try writer.writeAll("a window's dma-buf"),
                .frame_image => try writer.writeAll("the image frames are rendered into"),
                .frame_buffer => try writer.writeAll("the memory frames are copied into"),
                .import_probe => try writer.writeAll("the memfd that tests the driver's imports"),
                .linear => try writer.writeAll("a window's linear dma-buf"),
            }
        }
    };

    pub const Buffer = enum(u8) {
        buffers,
        /// The memory the GPU copies an image's frames, or a window's
        /// without dma-bufs, into: the window's or image's memfd, imported,
        /// or memory sop exports.
        frame,

        pub fn format(buffer: Buffer, writer: *std.Io.Writer) error{WriteFailed}!void {
            try writer.writeAll(switch (buffer) {
                .buffers => "the app's buffers",
                .frame => "the memory frames are copied into",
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

    /// The configuration's names, which vow has and sop doesn't.
    pub const Names = struct {
        pipelines: []const []const u8,
        textures: []const []const u8,
        samplers: []const []const u8,
    };

    /// With pipelines, textures and samplers by name, not index.
    pub fn named(
        message: *const ErrorMessage,
        names: *const Names,
    ) std.fmt.Alt(Named, formatNamed) {
        return .{ .data = .{ .message = message, .names = names } };
    }

    pub const Named = struct { message: *const ErrorMessage, names: ?*const Names };

    pub fn format(message: *const ErrorMessage, writer: *std.Io.Writer) error{WriteFailed}!void {
        try formatNamed(.{ .message = message, .names = null }, writer);
    }

    fn formatNamed(n: Named, writer: *std.Io.Writer) error{WriteFailed}!void {
        const message = n.message;
        const names = n.names;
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
            .import_probe => |p| try writer.print(
                "{t} for the memfd that tests the driver's imports failed, errno {d}",
                .{ p.call, p.errno },
            ),
            .timed_out => |t| try writer.print(
                "timed out after {d} ms, with sop at the driver step {t}",
                .{ t.ms, t.driver_step },
            ),
            .sop_timed_out => |t| {
                switch (t.wait) {
                    .reply => try writer.print(
                        "sop has been {f} for over {d} ms without replying",
                        .{ t.operation, t.ms },
                    ),
                    .return_for_request => try writer.print(
                        "sop has been {f} for over {d} ms, so vow didn't send the request",
                        .{ t.operation, t.ms },
                    ),
                    .rest_of_message => try writer.print(
                        "sop didn't send the rest of a message within {d} ms, {f}",
                        .{ t.ms, t.operation },
                    ),
                }
                try writer.writeAll("; sop logged its stack");
            },
            .too_large => |t| try writer.print(
                "{d} frames at {d}x{d} take over the {d} bytes of shared memory vow allows",
                .{ t.frame_count, t.width, t.height, max_frames_size },
            ),
            .no_shared_memory => try writer.writeAll(
                "the driver neither imports memory backed by a file nor exports dma-bufs",
            ),
            .ftruncate_image_memfd => |f| try writer.print(
                "vow's ftruncate of an image's memfd to {d} bytes failed, errno {d}",
                .{ f.size, f.errno },
            ),
            .mmap_image_memfd => |m| try writer.print(
                "{t}'s mmap of an image's memfd failed, errno {d}",
                .{ m.process, m.errno },
            ),
            .mmap_dma_buf => |m| try writer.print(
                "vow's mmap of the dma-buf of {s} failed, errno {d}",
                .{ switch (m.memory) {
                    .buffers => "the app's buffers",
                    .image_pixels => "an image's pixels",
                }, m.errno },
            ),
            .no_memory_type => |memory| try writer.print(
                "the device has no memory type for {f}",
                .{memory.named(names)},
            ),
            .host_import_requirement => |r| try writer.print(
                "the device needs {d} bytes to import the {d} bytes of {f}",
                .{ r.required, r.size, r.buffer },
            ),
            .drm => |d| try writer.print(
                "{t} for explicit sync failed, errno {d}",
                .{ d.call, d.errno },
            ),
            .linear_layout => |l| try writer.print(
                "DRI3 1.0 takes a dma-buf under 4 GiB with rows under 64 KiB at offset 0, " ++
                    "but a window's linear dma-buf has {d} bytes, with rows of {d} bytes " ++
                    "at offset {d}",
                .{ l.size, l.stride, l.offset },
            ),
            .vkCreateGraphicsPipelines => |f| try writer.print(
                "{t} for pipeline {f} failed with {f}",
                .{ message.*, fmtName(names, .pipelines, f.pipeline), fmtVkResult(f.result) },
            ),
            .vkCreateShaderModule => |f| try writer.print(
                "vkCreateShaderModule for the {t} shader of pipeline {f} failed with {f}",
                .{ f.stage, fmtName(names, .pipelines, f.pipeline), fmtVkResult(f.result) },
            ),
            .vkCreateSampler => |f| try writer.print(
                "vkCreateSampler for sampler {f} failed with {f}",
                .{ fmtName(names, .samplers, f.sampler), fmtVkResult(f.result) },
            ),
            inline .vkCreateImage, .vkBindImageMemory, .vkCreateImageView => |f| try writer.print(
                "{t} for {f} failed with {f}",
                .{ message.*, f.image.named(names), fmtVkResult(f.result) },
            ),
            .vkAllocateMemory => |f| try writer.print(
                "vkAllocateMemory for {f} failed with {f}",
                .{ f.memory.named(names), fmtVkResult(f.result) },
            ),
            inline .vkCreateBuffer, .vkBindBufferMemory => |f| try writer.print(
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
            .vkCreatePipelineLayout,
            .vkCreateDescriptorPool,
            .vkAllocateDescriptorSets,
            .vkResetFences,
            .vkCreateSemaphore,
            .vkGetSemaphoreFdKHR,
            .vkGetMemoryFdKHR,
            .vkGetImageDrmFormatModifierPropertiesEXT,
            .vkGetMemoryHostPointerPropertiesEXT,
            .vkGetPhysicalDeviceImageFormatProperties2,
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
        .timed_out, .sop_timed_out => kindNamed(Kind, "timed_out"),
        .alloc, .realloc_dmabuf_modifiers => kindNamed(Kind, "out_of_host_memory"),
        .too_large => kindNamed(Kind, "too_large"),
        .ftruncate_window_memfd => |f| errnoKind(Kind, f.errno),
        .mmap_window_memfd => |errno| errnoKind(Kind, errno),
        .import_probe => |p| errnoKind(Kind, p.errno),
        .ftruncate_image_memfd => |f| errnoKind(Kind, f.errno),
        .mmap_image_memfd => |m| errnoKind(Kind, m.errno),
        .mmap_dma_buf => |m| errnoKind(Kind, m.errno),
        .drm => |d| errnoKind(Kind, d.errno),
        .access_vulkan_candidate => |candidate| errnoKind(Kind, candidate.errno),
        .dlopen_vulkan,
        .dlsym_get_instance_proc_addr,
        .no_memory_type,
        .host_import_requirement,
        .no_shared_memory,
        .linear_layout,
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

/// Gpu.deinit sends it to a sop stuck in the driver. sop prints the stack of
/// its main thread, which the driver holds, and exits.
pub const stack_signal: std.os.linux.SIG = .USR1;

/// How sop exited, when it exited while vow was talking to it.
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

/// A pipeline's, texture's or sampler's name, or its index without names.
fn fmtName(
    names: ?*const ErrorMessage.Names,
    kind: std.meta.FieldEnum(ErrorMessage.Names),
    index: u16,
) std.fmt.Alt(Name, formatName) {
    return .{ .data = .{ .names = names, .kind = kind, .index = index } };
}

const Name = struct {
    names: ?*const ErrorMessage.Names,
    kind: std.meta.FieldEnum(ErrorMessage.Names),
    index: u16,
};

fn formatName(name: Name, writer: *std.Io.Writer) error{WriteFailed}!void {
    const names = name.names orelse return writer.print("{d}", .{name.index});
    try writer.writeAll(switch (name.kind) {
        inline else => |kind| @field(names, @tagName(kind))[name.index],
    });
}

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
pub fn maxPayloadSize(comptime T: type) usize {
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
    1 + maxPayloadSize(WindowFramesReply),
    1 + maxPayloadSize(CreateImageReply),
    @sizeOf(Device),
    event_size,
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
        /// The display server said it uses this GPU, which dma-bufs need.
        display: bool,
        /// sop's main loop can wait for the device's frames and image draws.
        /// Without, sop waits in the driver for each one it submits, so work
        /// the GPU doesn't finish holds sop. Only CPU renderers lack them.
        sync_files: bool,
        unused: u29 = 0,
    };

    /// What vow needs that the device doesn't have.
    pub const Missing = enum(u32) {
        nothing,
        vulkan_1_3,
        graphics_queue,
        /// For the shaders' bindless texture and sampler arrays.
        runtime_descriptor_array,
        /// Memory that the GPU and the CPU share. The device can't import the
        /// memfds (VK_EXT_external_memory_host, with a
        /// minImportedHostPointerAlignment of at most host_import_alignment). It
        /// also can't export memory as dma-bufs (VK_KHR_external_memory_fd and
        /// VK_EXT_external_memory_dma_buf).
        shared_memory,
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

/// The start of the memory the app and sop both map, at fds.shared, laid out
/// by Layout. The app writes a window's frame and the buffers it uploads and
/// draws from, then wakes sop with the frame eventfd, and writes them again
/// only after the frame is shown, since the GPU reads the buffers where they
/// are. An image's frame is the app's again once its ImageDrawn comes.
pub const Status = extern struct {
    /// sop stores each step before taking it.
    driver_step: std.atomic.Value(DriverStep),
    /// Who has sop. sop leaves its main loop for an operation only from idle,
    /// and vow sends a request only once it moved idle to request, so a
    /// request never waits behind an operation vow doesn't know of.
    owner: std.atomic.Value(Owner),
    /// sop's operation, which sop stores before starting it, after
    /// operation_since_ns.
    operation: std.atomic.Value(Operation),
    /// When sop started its operation, in CLOCK_MONOTONIC nanoseconds. vow
    /// times the operation from it when it waits for sop to return.
    operation_since_ns: std.atomic.Value(u64),
};

/// A window's flags, which both processes write, on a cache line of its own.
pub const WindowSync = extern struct {
    comptime {
        // the frames after the window syncs start on a cache line
        std.debug.assert(@sizeOf(WindowSync) % frame_alignment == 0);
    }

    /// The app sets it once it wrote the window's frame, then wakes sop with
    /// the frame eventfd, and sop clears it when it takes the frame.  sop
    /// reads it only while the window is attached, and exits at attach if
    /// it's set already.
    submitted: std.atomic.Value(Flag) align(std.atomic.cache_line),
    /// sop sets it once the GPU finished the window's frame, before
    /// presenting it, and the app clears it at submit.
    rendered: std.atomic.Value(Flag),
    /// Wayland: whether the compositor is done with each of the window's
    /// buffers, which sop draws into, instead of a message per release. sop
    /// clears one when it presents it, the app sets it at its
    /// wl_buffer.release, and sop sets them all when the app sends new
    /// buffers.
    released: [window_buffer_count]std.atomic.Value(Flag),
    /// Wayland: set by sop when it has a frame but no released buffer, then
    /// cleared by the app when it releases one, which wakes sop with the frame
    /// eventfd.
    release_wanted: std.atomic.Value(Flag),
};

/// The parts of the shared memory with fixed types. The frames are at the
/// offsets Layout gives.
pub const Shared = struct {
    status: *Status,
    window_syncs: []WindowSync,
    /// The app's buffers, with host_memory memfd.
    buffer_memory: []align(host_import_alignment) u8,
};

/// The step sop is at in createDevice or destroyDevice, whose driver calls the
/// app times out. When the app gives up on sop, vow logs it, since sop's
/// stack can't always say where it's stuck: sop can be stripped, or stuck
/// where it can't print its stack.
pub const DriverStep = enum(u8) {
    /// Before sop's first createDevice, as the memfd starts zeroed, and from
    /// Gpu.deinit until sop starts destroying its device.
    none,
    query_formats,
    vkCreateDevice,
    linear_exports,
    probe_host_memory,
    vkGetDeviceQueue,
    create_descriptor_set_layout,
    create_pipelines,
    create_textures,
    create_samplers,
    write_descriptor_set,
    create_buffer,
    transition_textures,
    export_memory,
    await_gpu,
    vkDeviceWaitIdle,
    destroy_renderers,
    destroy_resources,
    vkDestroyDevice,
    /// sop is exiting at Gpu.deinit, having destroyed its device or left a
    /// lost one. The kernel frees what sop had of the driver's: after a GPU
    /// fault, NVIDIA's takes seconds, during which sop can't print its stack.
    exit,
};

pub const Owner = enum(u8) {
    /// sop is out of its main loop, in operations of its own. The memfd
    /// starts zeroed, so sop starts here, in its start.
    operating,
    /// sop is in its main loop.
    idle,
    /// As operating, with vow waiting for a returned header.
    operating_return_wanted,
    /// vow claimed sop for a request, which sop serves until it returns to
    /// idle. A request comes only after vow claims sop: sop exits for API
    /// misuse otherwise.
    request,
    /// As request, with vow waiting for a released header.
    request_return_wanted,
    /// Any other byte, which the process that reads it reports.
    _,

    pub fn format(owner: Owner, writer: *std.Io.Writer) error{WriteFailed}!void {
        if (std.enums.tagName(Owner, owner)) |name| return writer.writeAll(name);
        try writer.print("an unknown owner {d}", .{@backingInt(owner)});
    }
};

/// A flag in the shared memory. A byte that's neither is a bug in the process
/// that wrote it, which the one that reads it reports.
pub const Flag = enum(u8) {
    clear,
    set,
    _,
};

/// What sop is doing out of its main loop.
pub const Operation = packed struct(u32) {
    kind: Kind,
    /// The request's tag with request, the window's index with the window
    /// ones, and the image's with the image ones.
    index: u24 = 0,

    pub const Kind = enum(u8) {
        /// From exec to its main loop, which vow times from before it starts
        /// sop. The memfd starts zeroed, so sop starts here.
        start,
        idle,
        request,
        take_frame,
        draw_pending_frame,
        finish_frame,
        free_retired_window,
        finish_image_draw,
        free_retired_image,
        display_messages,
        read_frame_eventfd,
        read_release_eventfd,
        hang_up,
    };

    pub fn format(operation: Operation, writer: *std.Io.Writer) error{WriteFailed}!void {
        const index = operation.index;
        switch (operation.kind) {
            .start => try writer.writeAll("starting"),
            .idle => try writer.writeAll("in its main loop"),
            .request => if (std.enums.fromInt(std.meta.Tag(Request), index)) |request| {
                try writer.print("handling the request {t}", .{request});
            } else try writer.print("handling unknown request {d}", .{index}),
            .take_frame => try writer.print("taking window {d}'s frame", .{index}),
            .draw_pending_frame => try writer.print("drawing window {d}'s pending frame", .{index}),
            .finish_frame => try writer.print("finishing window {d}'s frame", .{index}),
            .free_retired_window => try writer.print(
                "freeing window {d}'s retired renderer",
                .{index},
            ),
            .finish_image_draw => try writer.print("finishing image {d}'s draw", .{index}),
            .free_retired_image => try writer.print(
                "freeing image {d}'s retired renderer",
                .{index},
            ),
            .display_messages => try writer.writeAll("taking the display server's messages"),
            .read_frame_eventfd => try writer.writeAll("reading the frame eventfd"),
            .read_release_eventfd => try writer.writeAll("reading the release eventfd"),
            .hang_up => try writer.writeAll("destroying its device at Gpu.deinit"),
        }
    }
};

/// The alignment of the memory sop imports into Vulkan, and of its size: the
/// buffer memory, and the memfds frames are copied into.
pub const host_import_alignment = 4096;

test "ConfigView.init checks any memfd" {
    try std.testing.fuzz({}, checkAnyConfig, .{
        .corpus = &.{ &valid_config, std.mem.asBytes(&full_config) },
    });
}

/// Whatever the memfd holds, init returns an error or a view whose tables
/// are in it and whose frames lay out, without tripping a safety check.
fn checkAnyConfig(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [4096]u8 align(@alignOf(Config)) = undefined;
    const memory = buffer[0..smith.slice(&buffer)];
    const view = blk: {
        var err: ConfigError = undefined;
        break :blk ConfigView.init(memory, &err) catch {
            var message: [512]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&message);
            try writer.print("{f}", .{err});
            return;
        };
    };
    // the memory is never touched, only laid out
    const shared_memory: [*]align(frame_alignment) u8 = @ptrFromInt(frame_alignment);
    // windows and images may share a table
    var frames: [2 * (buffer.len / @sizeOf(Config.FrameLimits))]Frame = undefined;
    view.mapFrames(shared_memory, frames[0 .. view.windows.len + view.images.len]);
    const start = @intFromPtr(memory.ptr);
    const end = start + memory.len;
    for ([_][]const u8{
        view.application_name,
        std.mem.sliceAsBytes(view.windows),
        std.mem.sliceAsBytes(view.images),
        std.mem.sliceAsBytes(view.pipelines),
        std.mem.sliceAsBytes(view.textures),
        std.mem.sliceAsBytes(view.samplers),
        std.mem.sliceAsBytes(view.buffers),
    }) |table| {
        if (table.len != 0) try std.testing.expect(
            @intFromPtr(table.ptr) >= start and @intFromPtr(table.ptr) + table.len <= end,
        );
    }
    // sop switches on these with no arm for an unnamed value
    for (view.pipelines) |pipeline| {
        switch (pipeline.topology) {
            _ => return error.UnnamedTopology,
            else => {},
        }
        switch (pipeline.blend.enabled) {
            _ => return error.UnnamedBlendEnabled,
            else => {},
        }
        for ([_]Config.BlendFactor{
            pipeline.blend.color_src,
            pipeline.blend.color_dst,
            pipeline.blend.alpha_src,
            pipeline.blend.alpha_dst,
        }) |factor| switch (factor) {
            _ => return error.UnnamedBlendFactor,
            else => {},
        };
        for ([_]Config.BlendOp{ pipeline.blend.color_op, pipeline.blend.alpha_op }) |op| {
            switch (op) {
                _ => return error.UnnamedBlendOp,
                else => {},
            }
        }
    }
    for (view.textures) |texture| switch (texture.format) {
        _ => return error.UnnamedFormat,
        else => {},
    };
    for (view.samplers) |sampler| switch (sampler.filter) {
        _ => return error.UnnamedFilter,
        else => {},
    };
    for (view.pipelines) |pipeline| {
        const shaders = [_][]const u32{
            view.shader(pipeline.vertex),
            view.shader(pipeline.fragment),
        };
        for (shaders) |words| {
            const bytes = std.mem.sliceAsBytes(words);
            try std.testing.expect(
                @intFromPtr(bytes.ptr) >= start and @intFromPtr(bytes.ptr) + bytes.len <= end,
            );
        }
    }
}

test "ConfigView.init refuses an unnamed enum value" {
    var err: ConfigError = undefined;
    _ = try ConfigView.init(std.mem.asBytes(&full_config), &err);
    const Case = struct { field: []const u8, kind: Record.Kind, offset: usize };
    const pipeline = @offsetOf(FullConfig, "pipeline");
    const blend = pipeline + @offsetOf(Config.Pipeline, "blend");
    const cases = [_]Case{
        .{ .field = "topology", .kind = .pipeline, .offset = pipeline +
            @offsetOf(Config.Pipeline, "topology") },
        .{ .field = "blend.enabled", .kind = .pipeline, .offset = blend +
            @offsetOf(Config.Blend, "enabled") },
        .{ .field = "blend.color_src", .kind = .pipeline, .offset = blend +
            @offsetOf(Config.Blend, "color_src") },
        .{ .field = "blend.color_dst", .kind = .pipeline, .offset = blend +
            @offsetOf(Config.Blend, "color_dst") },
        .{ .field = "blend.alpha_src", .kind = .pipeline, .offset = blend +
            @offsetOf(Config.Blend, "alpha_src") },
        .{ .field = "blend.alpha_dst", .kind = .pipeline, .offset = blend +
            @offsetOf(Config.Blend, "alpha_dst") },
        .{ .field = "blend.color_op", .kind = .pipeline, .offset = blend +
            @offsetOf(Config.Blend, "color_op") },
        .{ .field = "blend.alpha_op", .kind = .pipeline, .offset = blend +
            @offsetOf(Config.Blend, "alpha_op") },
        .{ .field = "format", .kind = .texture, .offset = @offsetOf(FullConfig, "texture") +
            @offsetOf(Config.Texture, "format") },
        .{ .field = "filter", .kind = .sampler, .offset = @offsetOf(FullConfig, "sampler") +
            @offsetOf(Config.Sampler, "filter") },
    };
    for (cases) |case| {
        var memory = full_config;
        // past every enum's named values
        std.mem.asBytes(&memory)[case.offset] = 200;
        try std.testing.expectError(
            error.ConfigError,
            ConfigView.init(std.mem.asBytes(&memory), &err),
        );
        try std.testing.expectEqualStrings(case.field, err.value.field);
        try std.testing.expectEqual(case.kind, err.value.of.kind);
        try std.testing.expectEqual(200, err.value.value);
    }
}

/// A valid configuration with one of each record that has an enum.
const FullConfig = extern struct {
    header: Config,
    pipeline: Config.Pipeline,
    shader: [5]u32,
    texture: Config.Texture,
    sampler: Config.Sampler,
    name: [2]u8,
};
const full_config: FullConfig = .{
    .header = .{
        .application_version = 0,
        .application_name = .{ .offset = @offsetOf(FullConfig, "name"), .count = 2 },
        .windows = .{ .offset = 0, .count = 0 },
        .images = .{ .offset = 0, .count = 0 },
        .pipelines = .{ .offset = @offsetOf(FullConfig, "pipeline"), .count = 1 },
        .textures = .{ .offset = @offsetOf(FullConfig, "texture"), .count = 1 },
        .samplers = .{ .offset = @offsetOf(FullConfig, "sampler"), .count = 1 },
        .buffers = .{ .offset = 0, .count = 0 },
    },
    .pipeline = .{
        .vertex = .{ .offset = @offsetOf(FullConfig, "shader"), .count = 5 },
        .fragment = .{ .offset = @offsetOf(FullConfig, "shader"), .count = 5 },
        .push_size = 0,
        .topology = .triangle_list,
        .blend = .{
            .enabled = .no,
            .color_src = .one,
            .color_dst = .zero,
            .color_op = .add,
            .alpha_src = .one,
            .alpha_dst = .zero,
            .alpha_op = .add,
        },
    },
    .shader = .{ spirv_magic, 0, 0, 0, 0 },
    .texture = .{ .width = 1, .height = 1, .format = .r8_unorm },
    .sampler = .{ .filter = .nearest },
    .name = "x\x00".*,
};

/// The smallest valid configuration: a name and nothing else.
const valid_config = blk: {
    const name = "x\x00";
    const header: Config = .{
        .application_version = 0,
        .application_name = .{ .offset = @sizeOf(Config), .count = name.len },
        .windows = .{ .offset = 0, .count = 0 },
        .images = .{ .offset = 0, .count = 0 },
        .pipelines = .{ .offset = 0, .count = 0 },
        .textures = .{ .offset = 0, .count = 0 },
        .samplers = .{ .offset = 0, .count = 0 },
        .buffers = .{ .offset = 0, .count = 0 },
    };
    break :blk std.mem.asBytes(&header).* ++ name.*;
};

const std = @import("std");
const vk = @import("vulkan");
