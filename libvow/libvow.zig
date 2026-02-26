//! vow's C API, include/vow.h, over impl.  A vow is one anonymous
//! mapping that holds the Gpu, the serialized configuration, and the state
//! that the configuration sizes.

comptime {
    checkExports();
    checkKinds(impl.DispatchError.Kind, "VOW_DISPATCH_");
    checkKinds(impl.LoadVulkanError.Kind, "VOW_LOAD_VULKAN_");
    checkKinds(impl.AllocDeviceListError.Kind, "VOW_ALLOC_DEVICE_LIST_");
    checkKinds(impl.ReadDeviceError.Kind, "VOW_READ_DEVICE_");
    checkKinds(impl.DeallocDeviceListError.Kind, "VOW_DEALLOC_DEVICE_LIST_");
    checkKinds(impl.CreateDeviceError.Kind, "VOW_CREATE_DEVICE_");
    checkKinds(impl.DestroyDeviceError.Kind, "VOW_DESTROY_DEVICE_");
    checkKinds(impl.AttachWindowError.Kind, "VOW_ATTACH_WINDOW_");
    checkKinds(impl.DetachWindowError.Kind, "VOW_DETACH_WINDOW_");
    checkKinds(impl.ResizeWindowError.Kind, "VOW_RESIZE_WINDOW_");
    checkKinds(impl.NewWindowImagesError.Kind, "VOW_NEW_WINDOW_IMAGES_");
    checkKinds(impl.SetWindowBuffersError.Kind, "VOW_SET_WINDOW_BUFFERS_");
    checkKinds(impl.CreateImageError.Kind, "VOW_CREATE_IMAGE_");
    checkKinds(impl.DestroyImageError.Kind, "VOW_DESTROY_IMAGE_");
    checkKinds(impl.DrawImageError.Kind, "VOW_DRAW_IMAGE_");
    checkKinds(impl.FrameError.Kind, "VOW_FRAME_");
    checkKinds(proto.Config.Topology, "VOW_TOPOLOGY_");
    checkKinds(proto.Config.BlendFactor, "VOW_BLEND_FACTOR_");
    checkKinds(proto.Config.BlendOp, "VOW_BLEND_OP_");
    checkKinds(proto.Config.Format, "VOW_FORMAT_");
    checkKinds(proto.Config.Filter, "VOW_FILTER_");
    checkKinds(proto.Device.Type, "VOW_DEVICE_TYPE_");
    checkKinds(proto.Device.Missing, "VOW_DEVICE_MISSING_");
    checkKinds(proto.Presenting, "VOW_PRESENTING_");
    checkKinds(std.log.Level, "VOW_LOG_");
    checkSame(@sizeOf(c.struct_vow_device), @sizeOf(proto.Device), "struct vow_device's size");
    for (@typeInfo(proto.Device).@"struct".field_names) |name| checkSame(
        @offsetOf(c.struct_vow_device, name),
        @offsetOf(proto.Device, name),
        "the offset of struct vow_device's " ++ name,
    );
    const flags = @typeInfo(proto.Device.Flags).@"struct".field_names;
    for (flags[0 .. flags.len - 1], 0..) |name, bit| {
        checkSame(@field(c, "VOW_DEVICE_" ++ upper(name)), 1 << bit, "VOW_DEVICE_" ++ upper(name));
    }
    checkSame(c.VOW_WINDOW_BUFFER_COUNT, proto.window_buffer_count, "VOW_WINDOW_BUFFER_COUNT");
    checkSame(c.VOW_CLIP_NONE, @backingInt(proto.Clip.Index.none), "VOW_CLIP_NONE");
}

/// That libvow exports each function vow.h declares, with vow.h's type.
fn checkExports() void {
    // the translation declares libc's macros too
    @setEvalBranchQuota(100_000);
    for (@typeInfo(c).@"struct".decl_names) |name| {
        if (!std.mem.startsWith(u8, name, "vow_")) continue;
        const Declared = @TypeOf(@field(c, name));
        if (@typeInfo(Declared) != .@"fn") continue;
        if (!@hasDecl(@This(), name)) @compileError("libvow lacks " ++ name);
        const Exported = @TypeOf(@field(@This(), name));
        if (Exported != Declared) @compileError(std.fmt.comptimePrint(
            "libvow's {s} is {s}, but vow.h declares {s}",
            .{ name, @typeName(Exported), @typeName(Declared) },
        ));
    }
}

/// That each of Kind's values is vow.h's constant of the same name.
fn checkKinds(comptime Kind: type, comptime prefix: []const u8) void {
    for (std.meta.tags(Kind)) |tag| {
        const name = prefix ++ upper(@tagName(tag));
        if (!@hasDecl(c, name)) @compileError("vow.h lacks " ++ name);
        checkSame(@field(c, name), @backingInt(tag), name);
    }
}

fn checkSame(
    comptime header: comptime_int,
    comptime zig: comptime_int,
    comptime what: []const u8,
) void {
    if (header != zig) @compileError(std.fmt.comptimePrint(
        "vow.h has {d} for {s}, and vow has {d}",
        .{ header, what, zig },
    ));
}

fn upper(comptime name: []const u8) []const u8 {
    var result: [name.len]u8 = undefined;
    for (name, &result) |char, *upper_char| upper_char.* = std.ascii.toUpper(char);
    const final = result;
    return &final;
}

const Vow = struct {
    gpu: impl.Gpu,
    config: impl.Config,
    storage: impl.Storage,
    /// Each window's frame, then each image's, which vow_begin_frame and
    /// vow_begin_image_frame return.
    frames: []impl.Frame,
    /// All of the vow's memory, this struct first.
    mapping: []align(std.heap.page_size_min) u8,

    fn constStorage(vow: *const Vow) impl.ConstStorage {
        return .{
            .windows = vow.storage.windows,
            .wayland_windows = vow.storage.wayland_windows,
            .images = vow.storage.images,
            .image_memfds = vow.storage.image_memfds,
        };
    }

    fn window(vow: *const Vow, index: u32) u32 {
        const count = vow.config.view.windows.len;
        if (index >= count) impl.assertApiMisuse(
            "window {d}, but the configuration has {d} windows",
            .{ index, count },
        );
        return index;
    }

    fn image(vow: *const Vow, index: u32) u32 {
        const count = vow.config.view.images.len;
        if (index >= count) impl.assertApiMisuse(
            "image {d}, but the configuration has {d} images",
            .{ index, count },
        );
        return index;
    }

    fn buffer(vow: *const Vow, index: u32) u32 {
        const count = vow.config.view.buffers.len;
        if (index >= count) impl.assertApiMisuse(
            "buffer {d}, but the configuration has {d} buffers",
            .{ index, count },
        );
        return index;
    }
};

fn fromC(vow: ?*c.struct_vow) *Vow {
    return @ptrCast(@alignCast(vow orelse impl.assertApiMisuse("a NULL vow", .{})));
}

fn fromConstC(vow: ?*const c.struct_vow) *const Vow {
    return @ptrCast(@alignCast(vow orelse impl.assertApiMisuse("a NULL vow", .{})));
}

fn frameFromC(frame: ?*c.struct_vow_frame) *const impl.Frame {
    return @ptrCast(@alignCast(frame orelse impl.assertApiMisuse("a NULL frame", .{})));
}

fn out(comptime T: type, pointer: [*c]T) *T {
    return @as(?*T, pointer) orelse impl.assertApiMisuse("a NULL {s}", .{@typeName(T)});
}

fn string(pointer: [*c]const u8) ?[]const u8 {
    if (pointer == null) return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(pointer)));
}

fn timeout(ms: u32) impl.Timeout {
    return if (ms == c.VOW_TIMEOUT_INFINITE) .infinite else .{ .millis = ms };
}

/// Fills a vow.h error from impl's.
fn setError(
    comptime CError: type,
    c_err: [*c]CError,
    comptime Error: type,
    err: *const Error,
) void {
    const result = out(CError, c_err);
    result.kind = @backingInt(err.kind);
    formatMessage(&result.message, "{f}", .{err});
}

/// Formats into message, NUL-terminated, cut short with "..." if it doesn't
/// fit.
fn formatMessage(
    message: *[c.VOW_ERROR_MESSAGE_SIZE]u8,
    comptime format: []const u8,
    args: anytype,
) void {
    var writer: std.Io.Writer = .fixed(message[0 .. message.len - 1]);
    writer.print(format, args) catch @memcpy(message[message.len - 4 ..][0..3], "...");
    message[writer.end] = 0;
}

const MapResult = union(enum) {
    mapped: []align(std.heap.page_size_min) u8,
    errno: std.os.linux.E,
};

fn anonymousMap(size: usize) MapResult {
    const rc = std.os.linux.mmap(
        null,
        size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS => .{
            .mapped = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(rc))[0..size],
        },
        else => |e| .{ .errno = e },
    };
}

/// Room for each part of a mapping, in order.
const Reserver = struct {
    size: usize,

    fn reserve(reserver: *Reserver, comptime T: type, count: usize) usize {
        const offset = std.mem.alignForward(usize, reserver.size, @alignOf(T));
        reserver.size = offset + @sizeOf(T) * count;
        return offset;
    }
};

fn sliceAt(
    comptime T: type,
    mapping: []align(std.heap.page_size_min) u8,
    offset: usize,
    count: usize,
) []T {
    const bytes = mapping[offset..][0 .. @sizeOf(T) * count];
    return @as([*]T, @ptrCast(@alignCast(bytes.ptr)))[0..count];
}

/// The C configuration's arrays, checked for NULL.
const CConfig = struct {
    application_name: []const u8,
    application_version: u32,
    windows: []const c.struct_vow_frame_config,
    images: []const c.struct_vow_frame_config,
    pipelines: []const c.struct_vow_pipeline_config,
    textures: []const c.struct_vow_texture_config,
    samplers: []const c.struct_vow_sampler_config,
    buffers: []const c.struct_vow_buffer_config,

    fn init(config: *const c.struct_vow_config) CConfig {
        return .{
            .application_name = string(config.application_name) orelse
                impl.assertApiMisuse("a NULL application_name", .{}),
            .application_version = config.application_version,
            .windows = array(
                c.struct_vow_frame_config,
                config.windows,
                config.window_count,
                "windows",
            ),
            .images = array(c.struct_vow_frame_config, config.images, config.image_count, "images"),
            .pipelines = array(
                c.struct_vow_pipeline_config,
                config.pipelines,
                config.pipeline_count,
                "pipelines",
            ),
            .textures = array(
                c.struct_vow_texture_config,
                config.textures,
                config.texture_count,
                "textures",
            ),
            .samplers = array(
                c.struct_vow_sampler_config,
                config.samplers,
                config.sampler_count,
                "samplers",
            ),
            .buffers = array(
                c.struct_vow_buffer_config,
                config.buffers,
                config.buffer_count,
                "buffers",
            ),
        };
    }

    /// The array, which may be NULL only when empty.
    fn array(
        comptime T: type,
        items: [*c]const T,
        count: u32,
        comptime what: []const u8,
    ) []const T {
        if (count == 0) return &.{};
        const pointer = @as(?[*]const T, items) orelse impl.assertApiMisuse(
            "the configuration's " ++ what ++ " are NULL, with a count of {d}",
            .{count},
        );
        return pointer[0..count];
    }

    fn name(pointer: [*c]const u8, comptime what: []const u8, index: usize) []const u8 {
        return string(pointer) orelse
            impl.assertApiMisuse(what ++ " {d} has a NULL name", .{index});
    }

    /// The size of every name, without NULs.
    fn nameSize(config: *const CConfig) usize {
        var size: usize = 0;
        for (config.windows, 0..) |*w, i| size += name(w.name, "window", i).len;
        for (config.images, 0..) |*m, i| size += name(m.name, "image", i).len;
        for (config.pipelines, 0..) |*p, i| size += name(p.name, "pipeline", i).len;
        for (config.textures, 0..) |*t, i| size += name(t.name, "texture", i).len;
        for (config.samplers, 0..) |*s, i| size += name(s.name, "sampler", i).len;
        return size;
    }
};

/// The configuration as impl serializes it, in a mapping of its own
/// that vow_init frees.
const Source = struct {
    source: impl.ConfigSource,
    mapping: []align(std.heap.page_size_min) u8,

    fn init(
        config: *const CConfig,
        err: *c.struct_vow_init_error,
    ) error{InitError}!Source {
        var reserver: Reserver = .{ .size = 0 };
        const windows_at = reserver.reserve(proto.Config.FrameLimits, config.windows.len);
        const images_at = reserver.reserve(proto.Config.FrameLimits, config.images.len);
        const pipelines_at = reserver.reserve(impl.ConfigSource.Pipeline, config.pipelines.len);
        const textures_at = reserver.reserve(proto.Config.Texture, config.textures.len);
        const samplers_at = reserver.reserve(proto.Config.Sampler, config.samplers.len);
        const buffers_at = reserver.reserve(proto.Config.Buffer, config.buffers.len);
        const mapping = switch (anonymousMap(@max(reserver.size, 1))) {
            .mapped => |mapped| mapped,
            .errno => |e| {
                formatMessage(
                    &err.message,
                    "mmap of {d} bytes for the configuration failed, errno {d}",
                    .{ reserver.size, @backingInt(e) },
                );
                return error.InitError;
            },
        };
        errdefer linux.munmap(mapping);
        const FrameLimits = proto.Config.FrameLimits;
        const window_limits = sliceAt(FrameLimits, mapping, windows_at, config.windows.len);
        const image_limits = sliceAt(FrameLimits, mapping, images_at, config.images.len);
        const pipelines = sliceAt(
            impl.ConfigSource.Pipeline,
            mapping,
            pipelines_at,
            config.pipelines.len,
        );
        const textures = sliceAt(proto.Config.Texture, mapping, textures_at, config.textures.len);
        const samplers = sliceAt(proto.Config.Sampler, mapping, samplers_at, config.samplers.len);
        const buffers = sliceAt(proto.Config.Buffer, mapping, buffers_at, config.buffers.len);
        for (config.windows, window_limits) |*w, *limits| limits.* = frameLimits(w.limits);
        for (config.images, image_limits) |*m, *limits| limits.* = frameLimits(m.limits);
        for (config.pipelines, pipelines, 0..) |*p, *pipeline, index| {
            const reader: EnumReader = .{
                .err = err,
                .what = "pipeline",
                .name = CConfig.name(p.name, "pipeline", index),
            };
            pipeline.* = .{
                .vertex_spirv = spirv(p.vertex_spirv, p.vertex_spirv_size, "vertex", index),
                .fragment_spirv = spirv(p.fragment_spirv, p.fragment_spirv_size, "fragment", index),
                .push_size = p.push_size,
                .topology = try reader.get(proto.Config.Topology, p.topology, "topology"),
                .blend = if (@as(?*const c.struct_vow_blend, p.blend)) |blend| .{
                    .enabled = .yes,
                    .color_src = try reader.factor(blend.color.src, "blend.color.src"),
                    .color_dst = try reader.factor(blend.color.dst, "blend.color.dst"),
                    .color_op = try reader.op(blend.color.op, "blend.color.op"),
                    .alpha_src = try reader.factor(blend.alpha.src, "blend.alpha.src"),
                    .alpha_dst = try reader.factor(blend.alpha.dst, "blend.alpha.dst"),
                    .alpha_op = try reader.op(blend.alpha.op, "blend.alpha.op"),
                } else impl.ConfigSource.no_blend,
            };
        }
        for (config.textures, textures, 0..) |*t, *texture, index| {
            const reader: EnumReader = .{
                .err = err,
                .what = "texture",
                .name = CConfig.name(t.name, "texture", index),
            };
            texture.* = .{
                .width = t.width,
                .height = t.height,
                .format = try reader.get(proto.Config.Format, t.format, "format"),
            };
        }
        for (config.samplers, samplers, 0..) |*s, *sampler, index| {
            const reader: EnumReader = .{
                .err = err,
                .what = "sampler",
                .name = CConfig.name(s.name, "sampler", index),
            };
            sampler.* = .{ .filter = try reader.get(proto.Config.Filter, s.filter, "filter") };
        }
        for (config.buffers, buffers, 0..) |*b, *buffer, index| buffer.* = .{
            .size = std.math.cast(u32, b.size) orelse {
                formatMessage(&err.message, "buffer {s} is {d} bytes, more than 4 GiB", .{
                    CConfig.name(b.name, "buffer", index),
                    b.size,
                });
                return error.InitError;
            },
        };
        const source: impl.ConfigSource = .{
            .application_name = config.application_name,
            .application_version = config.application_version,
            .windows = window_limits,
            .images = image_limits,
            .pipelines = pipelines,
            .textures = textures,
            .samplers = samplers,
            .buffers = buffers,
        };
        if (source.misalignedShader()) |index| {
            formatMessage(&err.message, "pipeline {s}'s SPIR-V isn't whole words", .{
                CConfig.name(config.pipelines[index].name, "pipeline", index),
            });
            return error.InitError;
        }
        return .{ .source = source, .mapping = mapping };
    }

    fn frameLimits(limits: c.struct_vow_frame_limits) proto.Config.FrameLimits {
        return .{
            .max_uploads = limits.max_uploads,
            .max_passes = limits.max_passes,
            .max_draws = limits.max_draws,
            .max_clips = limits.max_clips,
        };
    }

    fn spirv(
        pointer: ?*const anyopaque,
        size: usize,
        comptime stage: []const u8,
        index: usize,
    ) []const u8 {
        if (size == 0) return &.{};
        const bytes: [*]const u8 = @ptrCast(pointer orelse impl.assertApiMisuse(
            "pipeline {d}'s " ++ stage ++ "_spirv is NULL, with a size of {d}",
            .{ index, size },
        ));
        return bytes[0..size];
    }

    /// Reads and checks vow.h enum values for one record of the
    /// configuration, so an error names the field as vow.h does.
    const EnumReader = struct {
        err: *c.struct_vow_init_error,
        what: []const u8,
        name: []const u8,

        fn get(
            reader: *const EnumReader,
            comptime E: type,
            value: c_uint,
            comptime field: []const u8,
        ) error{InitError}!E {
            const Int = @typeInfo(E).@"enum".tag_type;
            if (std.math.cast(Int, value)) |int| {
                const result: E = @fromBackingInt(int);
                switch (result) {
                    _ => {},
                    else => return result,
                }
            }
            formatMessage(&reader.err.message, "{s} {s} has {s} {d}, which isn't valid", .{
                reader.what,
                reader.name,
                field,
                value,
            });
            return error.InitError;
        }

        fn factor(
            reader: *const EnumReader,
            value: c_uint,
            comptime field: []const u8,
        ) error{InitError}!proto.Config.BlendFactor {
            return reader.get(proto.Config.BlendFactor, value, field);
        }

        fn op(
            reader: *const EnumReader,
            value: c_uint,
            comptime field: []const u8,
        ) error{InitError}!proto.Config.BlendOp {
            return reader.get(proto.Config.BlendOp, value, field);
        }
    };
};

/// Where each part of a vow goes in its mapping, after the Vow.
const Layout = struct {
    size: usize,
    config_memory: usize,
    pipeline_names: usize,
    texture_names: usize,
    sampler_names: usize,
    window_names: usize,
    image_names: usize,
    name_bytes: usize,
    frames: usize,
    shared_frames: usize,
    window_memfds: usize,
    windows: usize,
    wayland_windows: usize,
    window_retire_timeouts: usize,
    images: usize,
    image_memfds: usize,
    draw_timeouts: usize,
    image_retire_timeouts: usize,
    sop_read_buffer: usize,
    sop_write_buffer: usize,

    fn init(config: *const CConfig, config_size: usize, name_size: usize) Layout {
        const window_count = config.windows.len;
        const image_count = config.images.len;
        const frame_count = window_count + image_count;
        var reserver: Reserver = .{ .size = @sizeOf(Vow) };
        var layout: Layout = undefined;
        layout.config_memory = reserver.reserve(proto.Config, 0);
        reserver.size += config_size;
        layout.pipeline_names = reserver.reserve([]const u8, config.pipelines.len);
        layout.texture_names = reserver.reserve([]const u8, config.textures.len);
        layout.sampler_names = reserver.reserve([]const u8, config.samplers.len);
        layout.window_names = reserver.reserve([]const u8, window_count);
        layout.image_names = reserver.reserve([]const u8, image_count);
        layout.name_bytes = reserver.reserve(u8, name_size);
        layout.frames = reserver.reserve(impl.Frame, frame_count);
        layout.shared_frames = reserver.reserve(proto.Frame, frame_count);
        layout.window_memfds = reserver.reserve(std.os.linux.fd_t, window_count);
        layout.windows = reserver.reserve(?impl.Gpu.AttachedWindow, window_count);
        layout.wayland_windows = reserver.reserve(impl.Gpu.WaylandWindow, window_count);
        layout.window_retire_timeouts = reserver.reserve(impl.Timeout, window_count);
        layout.images = reserver.reserve(?impl.Gpu.Image, image_count);
        layout.image_memfds = reserver.reserve(impl.Gpu.ImageMemfd, image_count);
        layout.draw_timeouts = reserver.reserve(impl.Timeout, image_count);
        layout.image_retire_timeouts = reserver.reserve(impl.Timeout, image_count);
        layout.sop_read_buffer = reserver.reserve(u8, impl.Gpu.sop_read_buffer_size);
        layout.sop_write_buffer = reserver.reserve(u8, impl.Gpu.sop_write_buffer_size);
        layout.size = reserver.size;
        return layout;
    }
};

/// Copies names into bytes, from offset, and returns the copies.
fn copyNames(
    comptime T: type,
    items: []const T,
    comptime what: []const u8,
    names: [][]const u8,
    bytes: []u8,
    offset: *usize,
) []const []const u8 {
    for (items, names, 0..) |*item, *copy, index| {
        const name = CConfig.name(item.name, what, index);
        @memcpy(bytes[offset.*..][0..name.len], name);
        copy.* = bytes[offset.*..][0..name.len];
        offset.* += name.len;
    }
    return names;
}

fn display(d: *const c.struct_vow_display) impl.Display {
    return switch (d.kind) {
        c.VOW_DISPLAY_X11 => .{ .x11 = .{
            .socket = d.unnamed_0.x11.socket,
            .resource_id_base = d.unnamed_0.x11.resource_id_base,
            .resource_id_mask = d.unnamed_0.x11.resource_id_mask,
            .depth = d.unnamed_0.x11.depth,
            .shm_opcode = d.unnamed_0.x11.shm_opcode,
            .shm_event_base = d.unnamed_0.x11.shm_event_base,
            .present_opcode = d.unnamed_0.x11.present_opcode,
            .dri3 = if (d.unnamed_0.x11.dri3) .{
                .opcode = d.unnamed_0.x11.dri3_opcode,
                .modifiers = d.unnamed_0.x11.dri3_modifiers,
            } else null,
            .root = d.unnamed_0.x11.root,
            .present_serial_base = d.unnamed_0.x11.present_serial_base,
        } },
        c.VOW_DISPLAY_WAYLAND => .{ .wayland = .{
            .socket = d.unnamed_0.wayland.socket,
            .main_device = if (d.unnamed_0.wayland.has_main_device)
                d.unnamed_0.wayland.main_device
            else
                null,
        } },
        c.VOW_DISPLAY_HEADLESS => .headless,
        else => impl.assertApiMisuse("a display of kind {d}", .{d.kind}),
    };
}

pub export fn vow_init(
    c_config: [*c]const c.struct_vow_config,
    c_options: [*c]const c.struct_vow_options,
    c_err: [*c]c.struct_vow_init_error,
) ?*c.struct_vow {
    const err = out(c.struct_vow_init_error, c_err);
    const options: *const c.struct_vow_options = @as(?*const c.struct_vow_options, c_options) orelse
        impl.assertApiMisuse("NULL options", .{});
    const config: CConfig = .init(@as(?*const c.struct_vow_config, c_config) orelse
        impl.assertApiMisuse("a NULL configuration", .{}));
    const log_level = std.enums.fromInt(std.log.Level, options.sop_log_level) orelse
        impl.assertApiMisuse("a sop_log_level of {d}", .{options.sop_log_level});
    if (options.envp == null) impl.assertApiMisuse("a NULL envp", .{});
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(options.envp);

    const source = Source.init(&config, err) catch return null;
    defer linux.munmap(source.mapping);
    const config_size = source.source.size();
    const name_size = config.nameSize();
    const layout: Layout = .init(&config, config_size, name_size);
    const mapping = switch (anonymousMap(layout.size)) {
        .mapped => |mapped| mapped,
        .errno => |e| {
            formatMessage(&err.message, "mmap of {d} bytes for the vow failed, errno {d}", .{
                layout.size,
                @backingInt(e),
            });
            return null;
        },
    };
    const vow: *Vow = @ptrCast(mapping.ptr);
    const config_memory: []align(@alignOf(proto.Config)) u8 =
        @alignCast(mapping[layout.config_memory..][0..config_size]);
    source.source.serialize(config_memory);
    var config_err: proto.ConfigError = undefined;
    const view = proto.ConfigView.init(config_memory, &config_err) catch {
        formatMessage(&err.message, "{f}", .{config_err});
        linux.munmap(mapping);
        return null;
    };
    const name_bytes = mapping[layout.name_bytes..][0..name_size];
    var name_offset: usize = 0;
    const window_count = config.windows.len;
    const image_count = config.images.len;
    const frame_count = window_count + image_count;
    vow.* = .{
        .gpu = undefined,
        .config = .{
            .memory = config_memory,
            .view = view,
            .names = .{
                .pipelines = copyNames(
                    c.struct_vow_pipeline_config,
                    config.pipelines,
                    "pipeline",
                    sliceAt([]const u8, mapping, layout.pipeline_names, config.pipelines.len),
                    name_bytes,
                    &name_offset,
                ),
                .textures = copyNames(
                    c.struct_vow_texture_config,
                    config.textures,
                    "texture",
                    sliceAt([]const u8, mapping, layout.texture_names, config.textures.len),
                    name_bytes,
                    &name_offset,
                ),
                .samplers = copyNames(
                    c.struct_vow_sampler_config,
                    config.samplers,
                    "sampler",
                    sliceAt([]const u8, mapping, layout.sampler_names, config.samplers.len),
                    name_bytes,
                    &name_offset,
                ),
            },
            .window_names = copyNames(
                c.struct_vow_frame_config,
                config.windows,
                "window",
                sliceAt([]const u8, mapping, layout.window_names, window_count),
                name_bytes,
                &name_offset,
            ),
            .image_names = copyNames(
                c.struct_vow_frame_config,
                config.images,
                "image",
                sliceAt([]const u8, mapping, layout.image_names, image_count),
                name_bytes,
                &name_offset,
            ),
        },
        .storage = .{
            .frames = sliceAt(proto.Frame, mapping, layout.shared_frames, frame_count),
            .window_memfds = sliceAt(
                std.os.linux.fd_t,
                mapping,
                layout.window_memfds,
                window_count,
            ),
            .windows = sliceAt(?impl.Gpu.AttachedWindow, mapping, layout.windows, window_count),
            .wayland_windows = if (options.display.kind == c.VOW_DISPLAY_WAYLAND) sliceAt(
                impl.Gpu.WaylandWindow,
                mapping,
                layout.wayland_windows,
                window_count,
            ) else null,
            .window_retire_timeouts = sliceAt(
                impl.Timeout,
                mapping,
                layout.window_retire_timeouts,
                window_count,
            ),
            .images = sliceAt(?impl.Gpu.Image, mapping, layout.images, image_count),
            .image_memfds = sliceAt(impl.Gpu.ImageMemfd, mapping, layout.image_memfds, image_count),
            .draw_timeouts = sliceAt(impl.Timeout, mapping, layout.draw_timeouts, image_count),
            .image_retire_timeouts = sliceAt(
                impl.Timeout,
                mapping,
                layout.image_retire_timeouts,
                image_count,
            ),
        },
        .frames = sliceAt(impl.Frame, mapping, layout.frames, frame_count),
        .mapping = mapping,
    };
    var init_err: impl.InitError = undefined;
    vow.gpu = impl.Gpu.init(vow.storage, &vow.config, &init_err, .{
        .environ = .{ .block = .{ .slice = std.mem.span(envp) } },
        .display = display(&options.display),
        .sop_stderr = if (options.sop_stderr < 0) .inherit else .{ .fd = options.sop_stderr },
        .sop_log_level = log_level,
        .sop_read_buffer = mapping[layout.sop_read_buffer..][0..impl.Gpu.sop_read_buffer_size],
        .sop_write_buffer = mapping[layout.sop_write_buffer..][0..impl.Gpu.sop_write_buffer_size],
    }) catch {
        formatMessage(&err.message, "{f}", .{init_err});
        linux.munmap(mapping);
        return null;
    };
    return @ptrCast(vow);
}

pub export fn vow_deinit(c_vow: ?*c.struct_vow, timeout_ms: u32) void {
    const vow = fromC(c_vow);
    vow.gpu.deinit(vow.storage, .{ .timeout = timeout(timeout_ms) });
    linux.munmap(vow.mapping);
}

pub export fn vow_fd(c_vow: ?*const c.struct_vow) c_int {
    return fromConstC(c_vow).gpu.fd();
}

pub export fn vow_dispatch(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_dispatch_error,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.DispatchError = undefined;
    vow.gpu.dispatch(vow.storage, &err, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_dispatch_error,
            c_err,
            impl.DispatchError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_next_timeout_ms(c_vow: ?*const c.struct_vow) c_int {
    return fromConstC(c_vow).gpu.nextTimeoutMs() orelse -1;
}

pub export fn vow_timed_out(c_vow: ?*const c.struct_vow) c.enum_vow_pending {
    const pending = fromConstC(c_vow).gpu.timedOut() orelse return c.VOW_PENDING_NONE;
    return switch (pending) {
        .create_device => c.VOW_PENDING_CREATE_DEVICE,
        .destroy_device => c.VOW_PENDING_DESTROY_DEVICE,
    };
}

pub export fn vow_extend_timeout(c_vow: ?*c.struct_vow, timeout_ms: u32) void {
    fromC(c_vow).gpu.extendTimeout(timeout(timeout_ms));
}

pub export fn vow_load_vulkan(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_load_vulkan_error,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.LoadVulkanError = undefined;
    vow.gpu.loadVulkan(vow.storage, &err, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_load_vulkan_error,
            c_err,
            impl.LoadVulkanError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_alloc_device_list(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_alloc_device_list_error,
    count: [*c]u32,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.AllocDeviceListError = undefined;
    out(u32, count).* = vow.gpu.allocDeviceList(vow.storage, &err, .{
        .timeout = timeout(timeout_ms),
    }) catch {
        setError(
            c.struct_vow_alloc_device_list_error,
            c_err,
            impl.AllocDeviceListError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_read_device(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_read_device_error,
    device: [*c]c.struct_vow_device,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.ReadDeviceError = undefined;
    const read = vow.gpu.readDevice(vow.storage, &err, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_read_device_error,
            c_err,
            impl.ReadDeviceError,
            &err,
        );
        return false;
    };
    // laid out alike, as the comptime block checks
    out(c.struct_vow_device, device).* = @as(*const c.struct_vow_device, @ptrCast(&read)).*;
    return true;
}

pub export fn vow_dealloc_device_list(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_dealloc_device_list_error,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.DeallocDeviceListError = undefined;
    vow.gpu.deallocDeviceList(vow.storage, &err, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_dealloc_device_list_error,
            c_err,
            impl.DeallocDeviceListError,
            &err,
        );
        return false;
    };
    return true;
}

fn createDeviceOptions(flags: u32, timeout_ms: u32) impl.CreateDeviceOptions {
    if (flags & ~@as(u32, c.VOW_CREATE_DEVICE_EXPLICIT_SYNC) != 0) {
        impl.assertApiMisuse("vow_create_device's flags are 0x{x}", .{flags});
    }
    return .{
        .explicit_sync = flags & c.VOW_CREATE_DEVICE_EXPLICIT_SYNC != 0,
        .timeout = timeout(timeout_ms),
    };
}

fn modifierSlice(modifiers: [*c]const u64, count: u16) []const u64 {
    if (count == 0) return &.{};
    if (modifiers == null) impl.assertApiMisuse("NULL modifiers, with a count of {d}", .{count});
    return modifiers[0..count];
}

pub export fn vow_create_device(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_create_device_error,
    index: u32,
    modifiers: [*c]const u64,
    modifier_count: u16,
    flags: u32,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.CreateDeviceError = undefined;
    vow.gpu.createDevice(
        vow.storage,
        &err,
        index,
        modifierSlice(modifiers, modifier_count),
        createDeviceOptions(flags, timeout_ms),
    ) catch {
        setError(
            c.struct_vow_create_device_error,
            c_err,
            impl.CreateDeviceError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_start_create_device(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_create_device_error,
    index: u32,
    modifiers: [*c]const u64,
    modifier_count: u16,
    flags: u32,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.CreateDeviceError = undefined;
    vow.gpu.startCreateDevice(
        vow.storage,
        &err,
        index,
        modifierSlice(modifiers, modifier_count),
        createDeviceOptions(flags, timeout_ms),
    ) catch {
        setError(
            c.struct_vow_create_device_error,
            c_err,
            impl.CreateDeviceError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_created_device(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_create_device_error,
    created: [*c]bool,
) bool {
    const vow = fromC(c_vow);
    var err: impl.CreateDeviceError = undefined;
    out(bool, created).* = vow.gpu.createdDevice(&err) catch {
        setError(
            c.struct_vow_create_device_error,
            c_err,
            impl.CreateDeviceError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_destroy_device(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_destroy_device_error,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.DestroyDeviceError = undefined;
    vow.gpu.destroyDevice(vow.storage, &err, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_destroy_device_error,
            c_err,
            impl.DestroyDeviceError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_start_destroy_device(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_destroy_device_error,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.DestroyDeviceError = undefined;
    vow.gpu.startDestroyDevice(vow.storage, &err, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_destroy_device_error,
            c_err,
            impl.DestroyDeviceError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_destroyed_device(c_vow: ?*const c.struct_vow) bool {
    return fromConstC(c_vow).gpu.destroyedDevice();
}

pub export fn vow_buffer(c_vow: ?*c.struct_vow, buffer: u32) [*c]u8 {
    const vow = fromC(c_vow);
    const index = vow.buffer(buffer);
    const view = &vow.config.view;
    return vow.gpu.buffer(view.bufferOffset(index), view.buffers[index].size).ptr;
}

pub export fn vow_buffer_address(c_vow: ?*const c.struct_vow, buffer: u32) u64 {
    const vow = fromConstC(c_vow);
    return vow.gpu.bufferAddress(vow.config.view.bufferOffset(vow.buffer(buffer)));
}

pub export fn vow_attach_window(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_attach_window_error,
    window: u32,
    handle: u32,
    width: u16,
    height: u16,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.AttachWindowError = undefined;
    vow.gpu.attachWindow(vow.storage, &err, vow.window(window), .{
        .width = width,
        .height = height,
        .handle = if (vow.storage.wayland_windows == null)
            .{ .x11 = handle }
        else
            .{ .wayland = handle },
    }, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_attach_window_error,
            c_err,
            impl.AttachWindowError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_detach_window(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_detach_window_error,
    window: u32,
    flags: u32,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    if (flags & ~@as(u32, c.VOW_DETACH_WINDOW_DESTROYED) != 0) {
        impl.assertApiMisuse("vow_detach_window's flags are 0x{x}", .{flags});
    }
    var err: impl.DetachWindowError = undefined;
    vow.gpu.detachWindow(vow.storage, &err, vow.window(window), .{
        .destroyed = flags & c.VOW_DETACH_WINDOW_DESTROYED != 0,
        .timeout = timeout(timeout_ms),
    }) catch {
        setError(
            c.struct_vow_detach_window_error,
            c_err,
            impl.DetachWindowError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_resize_window(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_resize_window_error,
    window: u32,
    width: u16,
    height: u16,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.ResizeWindowError = undefined;
    vow.gpu.resizeWindow(vow.storage, &err, vow.window(window), width, height, .{
        .timeout = timeout(timeout_ms),
    }) catch {
        setError(
            c.struct_vow_resize_window_error,
            c_err,
            impl.ResizeWindowError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_new_window_images(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_new_window_images_error,
    window: u32,
    has_images: [*c]bool,
    c_images: [*c]c.struct_vow_window_images,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.NewWindowImagesError = undefined;
    const new = vow.gpu.newWindowImages(vow.storage, &err, vow.window(window), .{
        .timeout = timeout(timeout_ms),
    }) catch {
        setError(
            c.struct_vow_new_window_images_error,
            c_err,
            impl.NewWindowImagesError,
            &err,
        );
        return false;
    };
    out(bool, has_images).* = new != null;
    const images = new orelse return true;
    const result = out(c.struct_vow_window_images, c_images);
    result.* = .{ .width = images.width, .height = images.height };
    switch (images.memory) {
        .shm => |shm| {
            result.memory = c.VOW_WINDOW_IMAGES_SHM;
            result.unnamed_0.shm = .{
                .memfd = shm.memfd,
                .size = shm.size,
                .stride = shm.stride,
                .offsets = shm.offsets[0..proto.window_buffer_count].*,
            };
        },
        .dmabuf => |dmabuf| {
            result.memory = c.VOW_WINDOW_IMAGES_DMABUF;
            result.unnamed_0.dmabuf = .{
                .fds = dmabuf.fds[0..proto.window_buffer_count].*,
                .modifiers = dmabuf.modifiers[0..proto.window_buffer_count].*,
                .offsets = dmabuf.offsets[0..proto.window_buffer_count].*,
                .strides = dmabuf.strides[0..proto.window_buffer_count].*,
                .timelines = if (dmabuf.timelines.len == 0)
                    @splat(-1)
                else
                    dmabuf.timelines[0..proto.window_buffer_count].*,
            };
        },
    }
    return true;
}

pub export fn vow_set_window_buffers(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_set_window_buffers_error,
    window: u32,
    c_buffers: [*c]const c.struct_vow_window_buffers,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    const buffers = @as(?*const c.struct_vow_window_buffers, c_buffers) orelse
        impl.assertApiMisuse("NULL window buffers", .{});
    var err: impl.SetWindowBuffersError = undefined;
    vow.gpu.setWindowBuffers(vow.storage, &err, vow.window(window), .{
        .ids = &buffers.ids,
        .explicit_sync = if (buffers.explicit_sync) .{
            .surface = buffers.syncobj_surface,
            .timelines = &buffers.syncobj_timelines,
        } else null,
    }, .{ .timeout = timeout(timeout_ms) }) catch {
        setError(
            c.struct_vow_set_window_buffers_error,
            c_err,
            impl.SetWindowBuffersError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_release_window_buffer(c_vow: ?*c.struct_vow, window: u32, index: u32) void {
    const vow = fromC(c_vow);
    vow.gpu.releaseWindowBuffer(vow.storage, vow.window(window), index);
}

pub export fn vow_presenting(c_vow: ?*const c.struct_vow, window: u32) c.enum_vow_presenting {
    const vow = fromConstC(c_vow);
    return @backingInt(vow.gpu.presenting(vow.constStorage(), vow.window(window)));
}

pub export fn vow_window_ready(c_vow: ?*const c.struct_vow, window: u32) bool {
    const vow = fromConstC(c_vow);
    return vow.gpu.windowReady(vow.constStorage(), vow.window(window));
}

pub export fn vow_begin_frame(c_vow: ?*c.struct_vow, window: u32) ?*c.struct_vow_frame {
    const vow = fromC(c_vow);
    const index = vow.window(window);
    vow.frames[index] = vow.gpu.beginFrame(vow.storage, index);
    return @ptrCast(&vow.frames[index]);
}

pub export fn vow_submit(c_vow: ?*c.struct_vow, window: u32, timeout_ms: u32) void {
    const vow = fromC(c_vow);
    vow.gpu.submit(vow.storage, vow.window(window), .{ .timeout = timeout(timeout_ms) });
}

pub export fn vow_frame_rendered(c_vow: ?*const c.struct_vow, window: u32) bool {
    const vow = fromConstC(c_vow);
    return vow.gpu.frameRendered(vow.constStorage(), vow.window(window));
}

pub export fn vow_frame_shown(c_vow: ?*c.struct_vow, window: u32) void {
    const vow = fromC(c_vow);
    vow.gpu.frameShown(vow.storage, vow.window(window));
}

pub export fn vow_frame_failure(
    c_vow: ?*const c.struct_vow,
    window: u32,
    c_err: [*c]c.struct_vow_frame_error,
) bool {
    const vow = fromConstC(c_vow);
    const storage = vow.constStorage();
    const failure = vow.gpu.frameFailure(storage, vow.window(window)) orelse return false;
    setError(
        c.struct_vow_frame_error,
        c_err,
        impl.FrameError,
        failure,
    );
    return true;
}

pub export fn vow_frame_upload(
    c_frame: ?*c.struct_vow_frame,
    buffer: u32,
    texture: u32,
    offset: u32,
) void {
    const frame = frameFromC(c_frame);
    const view = &frame.config.view;
    if (buffer >= view.buffers.len) impl.assertApiMisuse(
        "an upload from buffer {d}, but the configuration has {d} buffers",
        .{ buffer, view.buffers.len },
    );
    if (texture >= view.textures.len) impl.assertApiMisuse(
        "an upload to texture {d}, but the configuration has {d} textures",
        .{ texture, view.textures.len },
    );
    frame.upload(buffer, texture, offset);
}

pub export fn vow_frame_pass(c_frame: ?*c.struct_vow_frame, clear: [*c]const f32) void {
    frameFromC(c_frame).pass(if (clear == null) null else clear[0..4].*);
}

pub export fn vow_frame_clip(c_frame: ?*c.struct_vow_frame, clip: c.struct_vow_clip) u16 {
    return @backingInt(frameFromC(c_frame).clip(.{
        .x = clip.x,
        .y = clip.y,
        .width = clip.width,
        .height = clip.height,
    }));
}

pub export fn vow_frame_draw(
    c_frame: ?*c.struct_vow_frame,
    pipeline: u32,
    push: ?*const anyopaque,
    push_size: u32,
    vertex_count: u32,
    instance_count: u32,
    clip: u16,
) void {
    const frame = frameFromC(c_frame);
    const pipelines = frame.config.view.pipelines;
    if (pipeline >= pipelines.len) impl.assertApiMisuse(
        "a draw with pipeline {d}, but the configuration has {d} pipelines",
        .{ pipeline, pipelines.len },
    );
    if (push_size != pipelines[pipeline].push_size) impl.assertApiMisuse(
        "a draw with {d} bytes of push constants, but pipeline {s} takes {d}",
        .{ push_size, frame.config.names.pipelines[pipeline], pipelines[pipeline].push_size },
    );
    const bytes: []const u8 = if (push_size == 0) &.{} else @as([*]const u8, @ptrCast(push orelse
        impl.assertApiMisuse("a draw with NULL push constants", .{})))[0..push_size];
    frame.draw(@intCast(pipeline), bytes, vertex_count, instance_count, @fromBackingInt(clip));
}

pub export fn vow_create_image(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_create_image_error,
    image: u32,
    width: u16,
    height: u16,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.CreateImageError = undefined;
    vow.gpu.createImage(vow.storage, &err, vow.image(image), width, height, .{
        .timeout = timeout(timeout_ms),
    }) catch {
        setError(
            c.struct_vow_create_image_error,
            c_err,
            impl.CreateImageError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_destroy_image(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_destroy_image_error,
    image: u32,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.DestroyImageError = undefined;
    vow.gpu.destroyImage(vow.storage, &err, vow.image(image), .{
        .timeout = timeout(timeout_ms),
    }) catch {
        setError(
            c.struct_vow_destroy_image_error,
            c_err,
            impl.DestroyImageError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_begin_image_frame(c_vow: ?*c.struct_vow, image: u32) ?*c.struct_vow_frame {
    const vow = fromC(c_vow);
    const index = vow.image(image);
    const frame = &vow.frames[vow.config.view.windows.len + index];
    frame.* = vow.gpu.beginImageFrame(vow.storage, index);
    return @ptrCast(frame);
}

pub export fn vow_draw_image(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_draw_image_error,
    image: u32,
    timeout_ms: u32,
) bool {
    const vow = fromC(c_vow);
    var err: impl.DrawImageError = undefined;
    vow.gpu.drawImage(vow.storage, &err, vow.image(image), .{
        .timeout = timeout(timeout_ms),
    }) catch {
        setError(
            c.struct_vow_draw_image_error,
            c_err,
            impl.DrawImageError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_image_drawn(c_vow: ?*const c.struct_vow, image: u32) bool {
    const vow = fromConstC(c_vow);
    return vow.gpu.imageDrawn(vow.constStorage(), vow.image(image));
}

pub export fn vow_image_failure(
    c_vow: ?*const c.struct_vow,
    image: u32,
    c_err: [*c]c.struct_vow_frame_error,
) bool {
    const vow = fromConstC(c_vow);
    const failure = vow.gpu.imageFailure(vow.constStorage(), vow.image(image)) orelse return false;
    setError(
        c.struct_vow_frame_error,
        c_err,
        impl.FrameError,
        failure,
    );
    return true;
}

pub export fn vow_image_pixels(c_vow: ?*const c.struct_vow, image: u32) [*c]const u8 {
    const vow = fromConstC(c_vow);
    return vow.gpu.imagePixels(vow.constStorage(), vow.image(image)).ptr;
}

const std = @import("std");
const c = @import("vow_h");
const proto = @import("proto");
const impl = @import("impl");
const linux = @import("linux");
