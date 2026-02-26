//! What vow and sop share: the requests vow sends sop on their
//! SOCK_STREAM socketpair and sop's replies, the app's configuration, and
//! the memory both map. sop does nothing it isn't asked to. The first
//! request is load_vulkan, sent again only after it fails; sop panics on a
//! request out of order.

/// The numbers sop's fds have when it starts.
pub const fds = struct {
    pub const socket: std.os.linux.fd_t = 3;
    pub const frame_eventfd: std.os.linux.fd_t = 4;
    /// sop's executable, which vow runs with execveat. sop closes it.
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

/// How many images each window has: its wl_buffers on Wayland, its pixmaps
/// on X11. The value is the count minus 1.
pub const WindowBuffering = enum(u2) {
    x11_single_buffered = 0,
    double_buffered = 1,
    triple_buffered = 2,
    quad_buffered = 3,

    pub fn count(buffering: WindowBuffering, comptime T: type) T {
        return @as(T, @backingInt(buffering)) + 1;
    }

    comptime {
        // window_images's reply carries an image and an explicit sync
        // timeline fd for each, in one message
        std.debug.assert(2 * (std.math.maxInt(u2) + 1) <= linux.max_fds_per_message);
    }
};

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
/// ConfigView.window_buffering's count of frames.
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
    flags: Flags,
    images: Table(FrameLimits),
    pipelines: Table(Pipeline),
    textures: Table(Texture),
    samplers: Table(Sampler),
    buffers: Table(Buffer),
    /// For messages: each window's, image's, pipeline's, texture's and
    /// sampler's name, in its table's order.
    names: Names,

    pub const Flags = packed struct(u8) {
        window_buffering: WindowBuffering,
        unused: u6 = 0,
    };

    pub const Names = extern struct {
        window: Table(Name),
        image: Table(Name),
        pipeline: Table(Name),
        texture: Table(Name),
        sampler: Table(Name),
    };

    /// A name's bytes, without a NUL.
    pub const Name = Table(u8);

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
        /// A u16, so that a frame's clip indices stay below Clip.Index.none,
        /// the largest u16.
        max_clips: u16,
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

        pub const Enabled = enum(u8) { no, yes };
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
    };

    /// Vulkan's VkBlendOp values. min and max ignore the factors.
    pub const BlendOp = enum(u8) {
        add = 0,
        subtract = 1,
        reverse_subtract = 2,
        min = 3,
        max = 4,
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
        rgba8_unorm,
        rg8_unorm,
        bgra8_srgb,
        rgba8_srgb,

        pub fn texelSize(format: Format) u8 {
            return switch (format) {
                .bgra8_unorm, .rgba8_unorm, .bgra8_srgb, .rgba8_srgb => 4,
                .rg8_unorm => 2,
                .r8_unorm => 1,
            };
        }
    };

    pub const Sampler = extern struct { filter: Filter, address_mode: AddressMode };

    pub const Filter = enum(u8) { nearest, linear };

    pub const AddressMode = enum(u8) { clamp_to_edge, repeat, mirrored_repeat };

    pub const Buffer = extern struct { size: u32 };
};

/// A buffer's room in buffer memory, which keeps the next one 16-byte aligned.
pub fn bufferSpan(size: u32) usize {
    return std.mem.alignForward(usize, size, 16);
}

/// Vulkan's minimum maxPushConstantsSize, which every device has.
pub const max_push_size = 128;

/// The Config in a memfd, checked, with its tables as slices into it.
pub const ConfigView = struct {
    application_version: u32,
    application_name: [:0]const u8,
    windows: []const Config.FrameLimits,
    window_buffering: WindowBuffering,
    images: []const Config.FrameLimits,
    pipelines: []const Config.Pipeline,
    textures: []const Config.Texture,
    samplers: []const Config.Sampler,
    buffers: []const Config.Buffer,
    names: std.EnumArray(Record.Kind, []const Config.Name),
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
        const application_name =
            try table(u8, memory, config.application_name, "application_name", err);
        if (application_name.len == 0 or application_name[application_name.len - 1] != 0) {
            return err.set(.{ .unterminated_name = application_name.len });
        }
        var view: ConfigView = .{
            .application_version = config.application_version,
            .application_name = application_name[0 .. application_name.len - 1 :0],
            .windows = try table(Config.FrameLimits, memory, config.windows, "windows", err),
            .window_buffering = undefined,
            .images = try table(Config.FrameLimits, memory, config.images, "images", err),
            .pipelines = try table(Config.Pipeline, memory, config.pipelines, "pipelines", err),
            .textures = try table(Config.Texture, memory, config.textures, "textures", err),
            .samplers = try table(Config.Sampler, memory, config.samplers, "samplers", err),
            .buffers = try table(Config.Buffer, memory, config.buffers, "buffers", err),
            .names = undefined,
            .layout = undefined,
            .memory = memory,
        };
        inline for (comptime std.enums.values(Record.Kind)) |kind| {
            const names = try table(
                Config.Name,
                memory,
                @field(config.names, @tagName(kind)),
                @tagName(kind) ++ " names",
                err,
            );
            const count = @field(view, @tagName(kind) ++ "s").len;
            if (names.len != count) return err.set(.{ .name_count = .{
                .kind = kind,
                .names = names.len,
                .records = count,
            } });
            for (names, 0..) |name_table, index| {
                const of: Record = .{ .kind = kind, .index = index };
                const bytes = try tableOf(u8, memory, name_table, "name", of, err);
                if (bytes.len == 0) return err.set(.{ .empty_name = of });
            }
            view.names.set(kind, names);
        }
        // Operation.index holds a window's or image's index
        const max_index = std.math.maxInt(@FieldType(Operation, "index"));
        if (view.windows.len > max_index) {
            return err.set(.{ .count = .{ .what = "windows", .count = view.windows.len } });
        }
        if (view.images.len > max_index) {
            return err.set(.{ .count = .{ .what = "images", .count = view.images.len } });
        }
        if (config.flags.unused != 0) return err.set(.{ .unused_flags = config.flags.unused });
        view.window_buffering = switch (config.flags.window_buffering) {
            .double_buffered, .triple_buffered => |buffering| buffering,
            .x11_single_buffered, .quad_buffered => |buffering| return err.set(.{
                .window_buffering = buffering,
            }),
        };
        // Draw.pipeline, and ErrorMessage's indices
        inline for (.{ "pipelines", "textures", "samplers" }) |field| {
            if (@field(view, field).len > std.math.maxInt(u16)) {
                return err.set(.{ .count = .{ .what = field, .count = @field(view, field).len } });
            }
        }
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
            try checkNamed(Config.Topology, &pipeline.topology, of, "topology", err);
            const blend = &pipeline.blend;
            try checkNamed(Config.Blend.Enabled, &blend.enabled, of, "blend.enabled", err);
            inline for (.{ "color_src", "color_dst", "alpha_src", "alpha_dst" }) |field| {
                const factor = &@field(blend, field);
                try checkNamed(Config.BlendFactor, factor, of, "blend." ++ field, err);
            }
            inline for (.{ "color_op", "alpha_op" }) |field| {
                try checkNamed(Config.BlendOp, &@field(blend, field), of, "blend." ++ field, err);
            }
        }
        for (view.textures, 0..) |*texture, index| {
            const of: Record = .{ .kind = .texture, .index = index };
            try checkNamed(Config.Format, &texture.format, of, "format", err);
            if (texture.width == 0) {
                return err.set(.{ .value = .{ .of = of, .field = "width", .value = 0 } });
            }
            if (texture.height == 0) {
                return err.set(.{ .value = .{ .of = of, .field = "height", .value = 0 } });
            }
        }
        for (view.samplers, 0..) |*sampler, index| {
            const of: Record = .{ .kind = .sampler, .index = index };
            try checkNamed(Config.Filter, &sampler.filter, of, "filter", err);
            try checkNamed(Config.AddressMode, &sampler.address_mode, of, "address_mode", err);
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

    /// A window's, image's, pipeline's, texture's or sampler's name.
    pub fn name(view: *const ConfigView, kind: Record.Kind, index: usize) []const u8 {
        const bytes = view.names.get(kind)[index];
        return view.memory[bytes.offset..][0..bytes.count];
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
        const count = view.windows.len * view.window_buffering.count(u8);
        const slots = view.layout.window_image_slots;
        return .{
            .status = @ptrCast(memory.ptr),
            .window_syncs = syncs[0..view.windows.len],
            .window_images = .{
                .modifiers = sharedSlice(u64, memory, slots.modifiers, count),
                .offsets = sharedSlice(u32, memory, slots.offsets, count),
                .strides = sharedSlice(u32, memory, slots.strides, count),
                .buffers = sharedSlice(u32, memory, slots.buffers, count),
                .timelines = sharedSlice(u32, memory, slots.timelines, count),
                .released = sharedSlice(std.atomic.Value(Flag), memory, slots.released, count),
            },
            .buffer_memory = @alignCast(
                memory[view.layout.buffer_memory_offset..][0..view.layout.buffer_memory_size],
            ),
        };
    }

    fn sharedSlice(comptime T: type, memory: []u8, offset: usize, count: usize) []T {
        const items: [*]T = @ptrCast(@alignCast(memory.ptr + offset));
        return items[0..count];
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

    /// Reads the field's byte as a u8, since the memfd may hold a value its
    /// enum doesn't name.
    fn checkNamed(
        comptime E: type,
        field_ptr: *const E,
        of: Record,
        field: []const u8,
        err: *ConfigError,
    ) error{ConfigError}!void {
        const value = @as(*const u8, @ptrCast(field_ptr)).*;
        if (std.enums.fromInt(E, value) == null) return err.set(.{ .value = .{
            .of = of,
            .field = field,
            .value = value,
        } });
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
    /// A names table whose count isn't its records'.
    name_count: struct { kind: Record.Kind, names: usize, records: usize },
    empty_name: Record,
    /// The application name's size, which doesn't end in a NUL byte.
    unterminated_name: usize,
    /// Under SPIR-V's 5 word header, or without its magic number.
    shader: struct { what: []const u8, pipeline: usize, words: usize, first_word: u32 },
    /// Flags.unused's bits, with any set.
    unused_flags: u6,
    /// One that vow doesn't support yet.
    window_buffering: WindowBuffering,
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
            .name_count => |n| try writer.print(
                "the configuration has {d} {t} names for {d} {t} records",
                .{ n.names, n.kind, n.records, n.kind },
            ),
            .empty_name => |of| try writer.print(
                "the configuration's {t} {d} has an empty name",
                .{ of.kind, of.index },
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
            .unused_flags => |bits| try writer.print(
                "the configuration sets unused flag bits 0b{b:0>6}",
                .{bits},
            ),
            .window_buffering => |buffering| try writer.print(
                "the configuration's window_buffering is {t}, which isn't supported yet",
                .{buffering},
            ),
            .too_large => try writer.writeAll(
                "the configuration's shared memory is larger than the address space",
            ),
        }
    }
};

/// Where everything is in the memory both map, from the Config, so vow and
/// sop agree on it. In order: the Status, each window's WindowSync, the
/// WindowImageSlots, each window's frame then each image's, and the app's
/// buffers.
pub const Layout = struct {
    /// The largest of the pipelines' push_size: the push constants range of
    /// the pipeline layout every pipeline shares, and each draw's room in a
    /// frame's push.
    largest_push_size: u32,
    window_syncs_offset: usize,
    window_image_slots: SlotOffsets,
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
        var offset = add(
            window_syncs_offset,
            mul(view.windows.len, @sizeOf(WindowSync)) orelse return null,
        ) orelse return null;
        const slot_count = view.windows.len * view.window_buffering.count(u8);
        const slots: SlotOffsets = .{
            .modifiers = slotsOffset(u64, &offset, slot_count) orelse return null,
            .offsets = slotsOffset(u32, &offset, slot_count) orelse return null,
            .strides = slotsOffset(u32, &offset, slot_count) orelse return null,
            .buffers = slotsOffset(u32, &offset, slot_count) orelse return null,
            .timelines = slotsOffset(u32, &offset, slot_count) orelse return null,
            .released = slotsOffset(std.atomic.Value(Flag), &offset, slot_count) orelse
                return null,
        };
        const frames_offset = alignUp(offset, frame_alignment) orelse return null;
        offset = frames_offset;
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
            .window_image_slots = slots,
            .frames_offset = frames_offset,
            .buffer_memory_offset = buffer_memory_offset,
            .buffer_memory_size = buffer_memory_size,
            .size = add(buffer_memory_offset, buffer_memory_size) orelse return null,
        };
    }

    /// Each WindowImageSlots array's offset.
    pub const SlotOffsets = struct {
        modifiers: usize,
        offsets: usize,
        strides: usize,
        buffers: usize,
        timelines: usize,
        released: usize,
    };

    /// Places count Ts at offset, and moves offset past them.
    fn slotsOffset(comptime T: type, offset: *usize, count: usize) ?usize {
        const start = std.mem.alignForward(usize, offset.*, @alignOf(T));
        offset.* = add(start, mul(count, @sizeOf(T)) orelse return null) orelse return null;
        return start;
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
    clip_count: u16,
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

    /// VkAttachmentLoadOp's.
    pub const LoadOp = enum(u32) { clear, load, dont_care, _ };
};

/// It draws instance_count instances of vertex_count vertices with a
/// pipeline, within clip unless it's none, with the pipeline's push_size
/// bytes of the frame's push, at the draw's index times
/// Layout.largest_push_size.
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
    /// A bool's byte can only be 0 or 1.
    fn checkBools(tag: std.meta.Tag(Request), comptime Payload: type, bytes: []const u8) void {
        const info = switch (@typeInfo(Payload)) {
            .@"struct" => |info| info,
            else => return,
        };
        inline for (info.field_names, info.field_types) |name, Field| {
            if (Field == bool) {
                const byte = bytes[@offsetOf(Payload, name)];
                if (byte > 1) std.debug.panic("vow sent {t} with {s} {d}", .{ tag, name, byte });
            }
        }
    }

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
    /// images at its size, which it lays out in the window's
    /// WindowImageSlots; on success their fds, ConfigView.window_buffering's
    /// count of them, come attached to the reply's Message, then with explicit sync the fds of
    /// each image's DRM syncobj timeline.
    window_images: u32,
    /// Wayland, when create_device said windows get no dma-buf images, with
    /// host_memory dma_buf: the window's index. sop replies with a
    /// WindowFramesReply; on success the fd of the dma-buf the window's
    /// frames go in comes attached to the reply's Message, holding
    /// ConfigView.window_buffering's count of frames, frame i at
    /// i * frameSize.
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

    /// modifier_count u64s follow it, at most max_modifier_count: on Wayland
    /// the XRGB8888 dma-buf modifiers the compositor takes, of which sop keeps
    /// the ones the device renders window images with.
    pub const CreateDevice = extern struct {
        /// The device's index in the list.
        index: u32,
        modifier_count: u16,
        /// Whether the Wayland compositor takes linux-drm-syncobj-v1 timelines,
        /// for explicit sync with dma-buf windows.
        explicit_sync: bool,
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

    /// The buffers and timelines are in the window's WindowImageSlots.
    pub const WindowBuffers = extern struct {
        index: u32,
        /// With explicit sync, the window's wp_linux_drm_syncobj_surface_v1,
        /// else 0.
        syncobj_surface: u32,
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
    } {
        if (bytes.len == 0) return .incomplete;
        switch (std.enums.fromInt(std.meta.Tag(Request), bytes[0]) orelse
            std.debug.panic("vow sent unknown request {d}", .{bytes[0]})) {
            inline else => |tag| {
                const Payload = @FieldType(Request, @tagName(tag));
                const size = 1 + @sizeOf(Payload);
                if (bytes.len < size) return .incomplete;
                checkBools(tag, Payload, bytes[1..size]);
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
    err: ErrorMessage,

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
        err: ErrorMessage,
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
    err: ErrorMessage,

    pub fn write(reply: *const LoadVulkanReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(LoadVulkanReply, writer, reply.*);
    }
};

pub const AllocDeviceListReply = union(enum) {
    /// How many devices there are.
    success: u32,
    err: ErrorMessage,

    pub fn write(
        reply: *const AllocDeviceListReply,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writePayload(AllocDeviceListReply, writer, reply.*);
    }
};

pub const CreateDeviceReply = union(enum) {
    success: CreatedDevice,
    err: ErrorMessage,

    pub const CreatedDevice = struct {
        window_images: WindowImageKind,
        host_memory: HostMemory,
        /// The device address of the app's buffers, 0 with no buffers.
        buffer_address: u64,
    };

    pub const WindowImageKind = enum(u8) {
        /// sop copies the windows' frames into memory the display server maps.
        shm,
        /// dma-buf images, of a modifier both the driver and the compositor
        /// take.
        dmabuf,
        /// As dmabuf, with explicit sync: the app asked for it, and the
        /// device's render node has syncobj timelines.
        dmabuf_explicit_sync,
    };

    pub fn write(reply: *const CreateDeviceReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(CreateDeviceReply, writer, reply.*);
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
    err: ErrorMessage,

    pub fn write(reply: *const AttachWindowReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(AttachWindowReply, writer, reply.*);
    }
};

pub const ResizeWindowReply = union(enum) {
    success,
    err: ErrorMessage,

    pub fn write(reply: *const ResizeWindowReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(ResizeWindowReply, writer, reply.*);
    }
};

pub const WindowImagesReply = union(enum) {
    success,
    err: ErrorMessage,

    pub fn write(reply: *const WindowImagesReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(WindowImagesReply, writer, reply.*);
    }
};

pub const WindowFramesReply = union(enum) {
    success,
    err: ErrorMessage,

    pub fn write(reply: *const WindowFramesReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(WindowFramesReply, writer, reply.*);
    }
};

/// With host_memory dma_buf, a success comes with the fd of the dma-buf the
/// image's pixels go in attached.
pub const CreateImageReply = union(enum) {
    success,
    err: ErrorMessage,

    pub fn write(reply: *const CreateImageReply, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writePayload(CreateImageReply, writer, reply.*);
    }
};

/// What failed, for formatting into an error message. Every error has a
/// message, alongside the kind that the app acts on. Anything the app should
/// act on goes in the kind instead. Each failed call's field is named after
/// the call.
pub const ErrorMessage = union(enum) {
    sop_exited: SopExit,
    /// Of libvulkan.so.1 by name, which dlopen found but couldn't load, or in
    /// one of vulkan_search_dirs.
    dlopen_vulkan: Dlerror,
    /// Of libvulkan.so.1 by name, which none of vulkan_search_dirs has.
    find_vulkan: Dlerror,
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
    /// X11: the server refused a request that made a window's pixmaps, with
    /// the error code and the request's opcodes. The X error itself is in
    /// sop's log.
    x11_refused: struct { code: u8, major_opcode: u8, minor_opcode: u16 },
    /// A window or image wider or taller than the device's
    /// maxImageDimension2D, limit.
    over_max_image_dimension: struct { width: u16, height: u16, limit: u32 },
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
        fn named(
            image: Image,
            config: ?*const ConfigView,
        ) std.fmt.Alt(NamedImage, formatNamedImage) {
            return .{ .data = .{ .image = image, .config = config } };
        }

        const NamedImage = struct { image: Image, config: ?*const ConfigView };

        fn formatNamedImage(n: NamedImage, writer: *std.Io.Writer) error{WriteFailed}!void {
            switch (n.image) {
                .texture => |texture| try writer.print(
                    "texture {f}",
                    .{fmtName(n.config, .texture, texture)},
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
        fn named(
            memory: Memory,
            config: ?*const ConfigView,
        ) std.fmt.Alt(NamedMemory, formatNamedMemory) {
            return .{ .data = .{ .memory = memory, .config = config } };
        }

        const NamedMemory = struct { memory: Memory, config: ?*const ConfigView };

        fn formatNamedMemory(n: NamedMemory, writer: *std.Io.Writer) error{WriteFailed}!void {
            switch (n.memory) {
                .texture => |texture| try writer.print(
                    "texture {f}",
                    .{fmtName(n.config, .texture, texture)},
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

    /// With pipelines, textures and samplers by name, not index.
    pub fn named(
        message: *const ErrorMessage,
        config: *const ConfigView,
    ) std.fmt.Alt(Named, formatNamed) {
        return .{ .data = .{ .message = message, .config = config } };
    }

    pub const Named = struct { message: *const ErrorMessage, config: ?*const ConfigView };

    pub fn format(message: *const ErrorMessage, writer: *std.Io.Writer) error{WriteFailed}!void {
        try formatNamed(.{ .message = message, .config = null }, writer);
    }

    fn formatNamed(n: Named, writer: *std.Io.Writer) error{WriteFailed}!void {
        const message = n.message;
        const config = n.config;
        switch (message.*) {
            .sop_exited => |exit| try writer.print("{f}", .{exit}),
            .dlopen_vulkan => |*text| try writer.print(
                "sop couldn't load {s}: {f}",
                .{ vulkan_name, text },
            ),
            .find_vulkan => |*text| {
                try writer.print("sop couldn't load {s}: {f}, and it isn't in {s}", .{
                    vulkan_name,
                    text,
                    vulkan_search_dirs[0],
                });
                for (vulkan_search_dirs[1..]) |dir| try writer.print(" or {s}", .{dir});
            },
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
                        .{ t.operation.named(config), t.ms },
                    ),
                    .return_for_request => try writer.print(
                        "sop has been {f} for over {d} ms, so vow didn't send the request",
                        .{ t.operation.named(config), t.ms },
                    ),
                    .rest_of_message => try writer.print(
                        "sop didn't send the rest of a message within {d} ms, {f}",
                        .{ t.ms, t.operation.named(config) },
                    ),
                }
                try writer.writeAll("; Gpu.deinit has sop log its stack");
            },
            .too_large => |t| try writer.print(
                "{d} frames at {d}x{d} take over the {d} bytes of shared memory vow allows",
                .{ t.frame_count, t.width, t.height, max_frames_size },
            ),
            .x11_refused => |r| try writer.print(
                "the X server refused the window's pixmaps with error {d}, to request {d}.{d}",
                .{ r.code, r.major_opcode, r.minor_opcode },
            ),
            .over_max_image_dimension => |o| try writer.print(
                "{d}x{d} is over the device's maxImageDimension2D of {d}",
                .{ o.width, o.height, o.limit },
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
                .{memory.named(config)},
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
                .{ message.*, fmtName(config, .pipeline, f.pipeline), fmtVkResult(f.result) },
            ),
            .vkCreateShaderModule => |f| try writer.print(
                "vkCreateShaderModule for the {t} shader of pipeline {f} failed with {f}",
                .{ f.stage, fmtName(config, .pipeline, f.pipeline), fmtVkResult(f.result) },
            ),
            .vkCreateSampler => |f| try writer.print(
                "vkCreateSampler for sampler {f} failed with {f}",
                .{ fmtName(config, .sampler, f.sampler), fmtVkResult(f.result) },
            ),
            inline .vkCreateImage, .vkBindImageMemory, .vkCreateImageView => |f| try writer.print(
                "{t} for {f} failed with {f}",
                .{ message.*, f.image.named(config), fmtVkResult(f.result) },
            ),
            .vkAllocateMemory => |f| try writer.print(
                "vkAllocateMemory for {f} failed with {f}",
                .{ f.memory.named(config), fmtVkResult(f.result) },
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

/// Gpu.deinit sends it to a sop stuck in the driver. sop prints the stack of
/// its main thread, which the driver holds, and exits.
pub const stack_signal: std.os.linux.SIG = .USR1;

/// How sop exited, when it exited while vow was talking to it.
pub const SopExit = union(enum) {
    code: u8,
    signal: u32,
    signal_core_dumped: u32,
    /// sop's end of the socket closed, which happens as sop exits, and sop was
    /// still there this many milliseconds later.
    not_exited_ms: u32,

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
            .not_exited_ms => |ms| try writer.print(
                "sop's end of the socket closed, and sop hadn't exited {d} ms later",
                .{ms},
            ),
        }
    }
};

/// A record's name, or its index without the configuration or past the
/// configuration's records, as a broken sop can send.
fn fmtName(
    config: ?*const ConfigView,
    kind: Record.Kind,
    index: usize,
) std.fmt.Alt(RecordName, formatName) {
    return .{ .data = .{ .config = config, .kind = kind, .index = index } };
}

const RecordName = struct { config: ?*const ConfigView, kind: Record.Kind, index: usize };

fn formatName(name: RecordName, writer: *std.Io.Writer) error{WriteFailed}!void {
    const config = name.config orelse return writer.print("{d}", .{name.index});
    if (name.index >= config.names.get(name.kind).len) {
        return writer.print("{d}", .{name.index});
    }
    try writer.writeAll(config.name(name.kind, name.index));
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
        .@"struct" => |info| if (info.backing_integer) |Int| {
            try writePayload(Int, writer, @bitCast(value));
        } else inline for (info.field_names, info.field_types) |name, Field| {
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
        .@"struct" => |info| if (info.backing_integer) |Int| maxPayloadSize(Int) else blk: {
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

pub fn readPayload(comptime T: type, reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!T {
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
        .@"struct" => |info| if (info.backing_integer) |Int| {
            const bits = try readPayload(Int, reader);
            comptime var shift = 0;
            inline for (info.field_names, info.field_types) |name, Field| {
                const field_bits: @Int(.unsigned, @bitSizeOf(Field)) = @truncate(bits >> shift);
                shift += @bitSizeOf(Field);
                // proto names a packed struct's reserved bits unused
                if (comptime std.mem.eql(u8, name, "unused")) {
                    if (field_bits != 0) std.debug.panic(
                        "sop sent {s} with unused bits 0x{x}",
                        .{ @typeName(T), field_bits },
                    );
                } else switch (@typeInfo(Field)) {
                    .@"enum" => if (std.enums.fromInt(Field, field_bits) == null) std.debug.panic(
                        "sop sent {s} with unknown {s} {d}",
                        .{ @typeName(T), name, field_bits },
                    ),
                    .bool, .int => {},
                    else => @compileError("no payload encoding for " ++ @typeName(Field)),
                }
            }
            return @bitCast(bits);
        } else {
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

/// Fits any one request.
pub const request_buffer_size = @sizeOf(Request);
/// So vow can buffer create_device's modifiers until it claims sop.
pub const max_modifier_count = 256;
/// Fits any one message from sop, or a Device.
pub const reply_buffer_size = @max(
    1 + maxPayloadSize(LoadVulkanReply),
    1 + maxPayloadSize(AllocDeviceListReply),
    1 + maxPayloadSize(CreateDeviceReply),
    1 + maxPayloadSize(AttachWindowReply),
    1 + maxPayloadSize(ResizeWindowReply),
    1 + maxPayloadSize(WindowImagesReply),
    1 + maxPayloadSize(WindowFramesReply),
    1 + maxPayloadSize(CreateImageReply),
    @sizeOf(Device),
    event_size,
);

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

/// dlerror's text, cut to 255 bytes.
pub const Dlerror = struct {
    buf: [255]u8,
    size: u8,

    pub fn format(text: *const Dlerror, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.writeAll(text.buf[0..text.size]);
        if (text.size == text.buf.len) try writer.writeAll("...");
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
        /// For the shaders to index the texture and sampler arrays with a
        /// value that isn't a constant, such as one from the push constants.
        shader_sampled_image_array_dynamic_indexing,
        /// Memory that the GPU and the CPU share. The device can't import the
        /// memfds (VK_EXT_external_memory_host, with a
        /// minImportedHostPointerAlignment of at most host_import_alignment). It
        /// also can't export memory as dma-bufs (VK_KHR_external_memory_fd and
        /// VK_EXT_external_memory_dma_buf).
        shared_memory,
        /// A texture of the configuration is wider or taller than the device's
        /// maxImageDimension2D. sop's log has the sizes.
        texture_size,
        /// The configuration has more textures than one of the device's
        /// limits on them, such as maxPerStageDescriptorSampledImages. sop's
        /// log names the limit.
        texture_count,
        /// The configuration has more samplers than one of the device's
        /// limits on them, such as maxPerStageDescriptorSamplers. sop's log
        /// names the limit.
        sampler_count,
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
    /// The X server's reply that finishes sop's start or its request. sop
    /// waits for it in its main loop, so its stack doesn't show it.
    x11_wait: std.atomic.Value(X11Wait),
};

pub const X11Wait = enum(u8) {
    /// The memfd starts zeroed.
    none,
    dri3_open,
    /// The request after a detach, whose reply comes once the X server has
    /// taken the detach.
    present_query_version,
    dri3_get_supported_modifiers,

    pub fn format(wait: X11Wait, writer: *std.Io.Writer) error{WriteFailed}!void {
        try writer.writeAll(switch (wait) {
            .none => "none",
            .dri3_open => "DRI3 Open",
            .present_query_version => "Present QueryVersion",
            .dri3_get_supported_modifiers => "DRI3 GetSupportedModifiers",
        });
    }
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
    /// Every window's, window i's image j at i * n + j, where n is
    /// ConfigView.window_buffering's count.
    window_images: WindowImageSlots,
    /// The app's buffers, with host_memory memfd.
    buffer_memory: []align(host_import_alignment) u8,

    /// The window's image slots.
    pub fn windowImages(shared: *const Shared, window: usize) WindowImageSlots {
        // window_images holds window_syncs.len windows' slots
        const count = shared.window_images.released.len / shared.window_syncs.len;
        const all = &shared.window_images;
        return .{
            .modifiers = all.modifiers[window * count ..][0..count],
            .offsets = all.offsets[window * count ..][0..count],
            .strides = all.strides[window * count ..][0..count],
            .buffers = all.buffers[window * count ..][0..count],
            .timelines = all.timelines[window * count ..][0..count],
            .released = all.released[window * count ..][0..count],
        };
    }
};

/// The slots of windows' images, each in an array of its own so that the app
/// can take them as arrays.
pub const WindowImageSlots = struct {
    /// With dma-buf images: each image's modifier, its plane's offset in its
    /// dma-buf, and the bytes from one row to the next, which sop writes
    /// before its window_images reply, or on X11 as it makes the window's
    /// pixmaps. With wl_shm images, vow writes each frame's offset in the
    /// window's memory at newWindowImages.
    modifiers: []u64,
    offsets: []u32,
    strides: []u32,
    /// Wayland: the wl_buffer the app made of each image, and with explicit
    /// sync its wp_linux_drm_syncobj_timeline_v1, which vow writes before
    /// window_buffers. They stay until the window's next window_buffers.
    buffers: []u32,
    timelines: []u32,
    /// Wayland: whether the compositor is done with each of the window's
    /// buffers, which sop draws into, instead of a message per release. sop
    /// clears one when it presents it, the app sets it at its
    /// wl_buffer.release, and sop sets them all at window_buffers.
    released: []std.atomic.Value(Flag),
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
    /// At Gpu.deinit, once the device is destroyed. Drivers write their shader
    /// caches from threads of their own, and wait for them here.
    vkDestroyInstance,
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

    /// With windows and images by name, not index, given the configuration.
    pub fn named(
        operation: Operation,
        config: ?*const ConfigView,
    ) std.fmt.Alt(Named, formatNamed) {
        return .{ .data = .{ .operation = operation, .config = config } };
    }

    pub const Named = struct { operation: Operation, config: ?*const ConfigView };

    pub fn format(operation: Operation, writer: *std.Io.Writer) error{WriteFailed}!void {
        try formatNamed(.{ .operation = operation, .config = null }, writer);
    }

    fn formatNamed(n: Named, writer: *std.Io.Writer) error{WriteFailed}!void {
        const index = n.operation.index;
        const window = fmtName(n.config, .window, index);
        const image = fmtName(n.config, .image, index);
        switch (n.operation.kind) {
            .start => try writer.writeAll("starting"),
            .idle => try writer.writeAll("in its main loop"),
            .request => if (std.enums.fromInt(std.meta.Tag(Request), index)) |request| {
                try writer.print("handling the request {t}", .{request});
            } else try writer.print("handling unknown request {d}", .{index}),
            .take_frame => try writer.print("taking window {f}'s frame", .{window}),
            .draw_pending_frame => try writer.print(
                "drawing window {f}'s pending frame",
                .{window},
            ),
            .finish_frame => try writer.print("finishing window {f}'s frame", .{window}),
            .free_retired_window => try writer.print(
                "freeing window {f}'s retired renderer",
                .{window},
            ),
            .finish_image_draw => try writer.print("finishing image {f}'s draw", .{image}),
            .free_retired_image => try writer.print(
                "freeing image {f}'s retired renderer",
                .{image},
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
    for (std.enums.values(Record.Kind)) |kind| {
        for (0..view.names.get(kind).len) |index| {
            const name = view.name(kind, index);
            if (name.len != 0) try std.testing.expect(
                @intFromPtr(name.ptr) >= start and @intFromPtr(name.ptr) + name.len <= end,
            );
        }
    }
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
        .{ .field = "address_mode", .kind = .sampler, .offset = @offsetOf(FullConfig, "sampler") +
            @offsetOf(Config.Sampler, "address_mode") },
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

test "readPayload reads a Device, with its packed flags, as sop's bytes" {
    var device = std.mem.zeroes(Device);
    device.flags = .{ .dma_buf = true, .display = false, .sync_files = true };
    device.missing = .graphics_queue;
    device.vendor_id = 0x10de;
    var fixed: std.Io.Reader = .fixed(std.mem.asBytes(&device));
    const read = try readPayload(Device, &fixed);
    try std.testing.expectEqual(device.flags, read.flags);
    try std.testing.expectEqual(device.missing, read.missing);
    try std.testing.expectEqual(device.vendor_id, read.vendor_id);
    try std.testing.expectEqual(@sizeOf(Device), fixed.seek);
}

test "ConfigView.init refuses unused flag bits" {
    var err: ConfigError = undefined;
    var memory = full_config;
    memory.header.flags.unused = 0b100000;
    try std.testing.expectError(
        error.ConfigError,
        ConfigView.init(std.mem.asBytes(&memory), &err),
    );
    try std.testing.expectEqual(0b100000, err.unused_flags);
}

test "ConfigView.init refuses names that are empty or don't fit their records" {
    var err: ConfigError = undefined;
    var memory = full_config;
    memory.header.names.texture.count = 0;
    try std.testing.expectError(
        error.ConfigError,
        ConfigView.init(std.mem.asBytes(&memory), &err),
    );
    try std.testing.expectEqual(Record.Kind.texture, err.name_count.kind);
    try std.testing.expectEqual(0, err.name_count.names);
    try std.testing.expectEqual(1, err.name_count.records);

    memory = full_config;
    memory.names[2].count = @sizeOf(FullConfig);
    try std.testing.expectError(
        error.ConfigError,
        ConfigView.init(std.mem.asBytes(&memory), &err),
    );
    try std.testing.expectEqual(Record{ .kind = .sampler, .index = 0 }, err.table.of.?);

    memory = full_config;
    memory.names[1].count = 0;
    try std.testing.expectError(
        error.ConfigError,
        ConfigView.init(std.mem.asBytes(&memory), &err),
    );
    try std.testing.expectEqual(Record{ .kind = .texture, .index = 0 }, err.empty_name);
}

test "a message names its pipeline, texture or sampler" {
    var err: ConfigError = undefined;
    var memory = full_config;
    memory.name = "p\x00".*;
    const view = try ConfigView.init(std.mem.asBytes(&memory), &err);
    var buffer: [128]u8 = undefined;
    const cases = [_]struct { message: ErrorMessage, named: []const u8, unnamed: []const u8 }{
        .{
            .message = .{ .vkCreateGraphicsPipelines = .{
                .pipeline = 0,
                .result = .error_out_of_device_memory,
            } },
            .named = "vkCreateGraphicsPipelines for pipeline p failed with " ++
                "error_out_of_device_memory",
            .unnamed = "vkCreateGraphicsPipelines for pipeline 0 failed with " ++
                "error_out_of_device_memory",
        },
        .{
            .message = .{ .vkCreateImage = .{
                .image = .{ .texture = 0 },
                .result = .error_out_of_device_memory,
            } },
            .named = "vkCreateImage for texture p failed with error_out_of_device_memory",
            .unnamed = "vkCreateImage for texture 0 failed with error_out_of_device_memory",
        },
        .{
            .message = .{ .vkCreateSampler = .{
                .sampler = 0,
                .result = .error_out_of_device_memory,
            } },
            .named = "vkCreateSampler for sampler p failed with error_out_of_device_memory",
            .unnamed = "vkCreateSampler for sampler 0 failed with error_out_of_device_memory",
        },
    };
    for (&cases) |*case| {
        try std.testing.expectEqualStrings(
            case.named,
            try std.fmt.bufPrint(&buffer, "{f}", .{case.message.named(&view)}),
        );
        try std.testing.expectEqualStrings(
            case.unnamed,
            try std.fmt.bufPrint(&buffer, "{f}", .{&case.message}),
        );
    }
}

/// A valid configuration with one of each record that has an enum.
const FullConfig = extern struct {
    header: Config,
    pipeline: Config.Pipeline,
    shader: [5]u32,
    texture: Config.Texture,
    sampler: Config.Sampler,
    names: [3]Config.Name,
    name: [2]u8,
};
const full_config: FullConfig = .{
    .header = .{
        .application_version = 0,
        .application_name = .{ .offset = @offsetOf(FullConfig, "name"), .count = 2 },
        .windows = .{ .offset = 0, .count = 0 },
        .flags = .{ .window_buffering = .double_buffered },
        .images = .{ .offset = 0, .count = 0 },
        .pipelines = .{ .offset = @offsetOf(FullConfig, "pipeline"), .count = 1 },
        .textures = .{ .offset = @offsetOf(FullConfig, "texture"), .count = 1 },
        .samplers = .{ .offset = @offsetOf(FullConfig, "sampler"), .count = 1 },
        .buffers = .{ .offset = 0, .count = 0 },
        .names = .{
            .window = .{ .offset = 0, .count = 0 },
            .image = .{ .offset = 0, .count = 0 },
            .pipeline = .{ .offset = @offsetOf(FullConfig, "names"), .count = 1 },
            .texture = .{
                .offset = @offsetOf(FullConfig, "names") + @sizeOf(Config.Name),
                .count = 1,
            },
            .sampler = .{
                .offset = @offsetOf(FullConfig, "names") + 2 * @sizeOf(Config.Name),
                .count = 1,
            },
        },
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
    .sampler = .{ .filter = .nearest, .address_mode = .clamp_to_edge },
    .names = @splat(.{ .offset = @offsetOf(FullConfig, "name"), .count = 1 }),
    .name = "x\x00".*,
};

/// The smallest valid configuration: a name and nothing else.
const valid_config = blk: {
    const name = "x\x00";
    const header: Config = .{
        .application_version = 0,
        .application_name = .{ .offset = @sizeOf(Config), .count = name.len },
        .windows = .{ .offset = 0, .count = 0 },
        .flags = .{ .window_buffering = .double_buffered },
        .images = .{ .offset = 0, .count = 0 },
        .pipelines = .{ .offset = 0, .count = 0 },
        .textures = .{ .offset = 0, .count = 0 },
        .samplers = .{ .offset = 0, .count = 0 },
        .buffers = .{ .offset = 0, .count = 0 },
        .names = .{
            .window = .{ .offset = 0, .count = 0 },
            .image = .{ .offset = 0, .count = 0 },
            .pipeline = .{ .offset = 0, .count = 0 },
            .texture = .{ .offset = 0, .count = 0 },
            .sampler = .{ .offset = 0, .count = 0 },
        },
    };
    break :blk std.mem.asBytes(&header).* ++ name.*;
};

const std = @import("std");
const linux = @import("linux");
const vk = @import("vulkan");
