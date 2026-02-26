//! vow's C API, include/vow.h, over impl.  A vow is one anonymous
//! mapping that holds the Gpu, the serialized configuration, and the state
//! that the configuration sizes.

comptime {
    checkExports();
    checkKinds(impl.DispatchError.Kind, "VOW_DISPATCH_ERROR_");
    checkKinds(proto.Pass.LoadOp, "VOW_LOAD_OP_");
    checkKinds(impl.LoadVulkanError.Kind, "VOW_LOAD_VULKAN_ERROR_");
    checkKinds(impl.AllocDeviceListError.Kind, "VOW_ALLOC_DEVICE_LIST_ERROR_");
    checkKinds(impl.ReadDeviceError.Kind, "VOW_READ_DEVICE_ERROR_");
    checkKinds(impl.DeallocDeviceListError.Kind, "VOW_DEALLOC_DEVICE_LIST_ERROR_");
    checkKinds(impl.CreateDeviceError.Kind, "VOW_CREATE_DEVICE_ERROR_");
    checkKinds(impl.DestroyDeviceError.Kind, "VOW_DESTROY_DEVICE_ERROR_");
    checkKinds(impl.AttachWindowError.Kind, "VOW_ATTACH_WINDOW_ERROR_");
    checkKinds(impl.DetachWindowError.Kind, "VOW_DETACH_WINDOW_ERROR_");
    checkKinds(impl.ResizeWindowError.Kind, "VOW_RESIZE_WINDOW_ERROR_");
    checkKinds(impl.NewWindowImagesError.Kind, "VOW_NEW_WINDOW_IMAGES_ERROR_");
    checkKinds(impl.SetWindowBuffersError.Kind, "VOW_SET_WINDOW_BUFFERS_ERROR_");
    checkKinds(impl.CreateImageError.Kind, "VOW_CREATE_IMAGE_ERROR_");
    checkKinds(impl.DestroyImageError.Kind, "VOW_DESTROY_IMAGE_ERROR_");
    checkKinds(impl.DrawImageError.Kind, "VOW_DRAW_IMAGE_ERROR_");
    checkKinds(impl.FrameError.Kind, "VOW_FRAME_ERROR_");
    checkKindsFromOne(proto.Config.Topology, "VOW_TOPOLOGY_");
    checkKindsFromOne(proto.Config.BlendFactor, "VOW_BLEND_FACTOR_");
    checkKinds(proto.Config.BlendOp, "VOW_BLEND_OP_");
    checkKindsFromOne(proto.Config.Format, "VOW_FORMAT_");
    checkKindsFromOne(proto.Config.Filter, "VOW_FILTER_");
    checkKindsFromOne(proto.Config.AddressMode, "VOW_ADDRESS_MODE_");
    checkKinds(proto.Device.Type, "VOW_DEVICE_TYPE_");
    checkKinds(proto.Device.Missing, "VOW_DEVICE_MISSING_");
    checkKinds(proto.Presenting, "VOW_PRESENTING_");
    checkKindsFromOne(std.log.Level, "VOW_LOG_");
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
    checkSame(c.VOW_CLIP_NONE, @backingInt(proto.Clip.Index.none), "VOW_CLIP_NONE");
}

pub const panic = std.debug.FullPanic(panicToApp);

pub const std_options: std.Options = .{ .logFn = logToFd };
/// libvow does its own logging and panics, so std's debug output, which
/// would bring Io.Threaded and its threadlocal stderr lock, has no use.
pub const std_options_debug_io = std.Io.failing;

var log_fd: std.atomic.Value(c_int) = .init(std.os.linux.STDERR_FILENO);

pub export fn vow_set_log_fd(fd: c_int) void {
    if (fd < 0) impl.assertApiMisuse("a log fd of {d}", .{fd});
    log_fd.store(fd, .release);
}

/// Writes each message with one write, so that threads' messages don't
/// interleave without a lock or threadlocal state.
fn logToFd(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = comptime level.asText() ++
        (if (scope == .default) "" else "(" ++ @tagName(scope) ++ ")") ++ ": ";
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print(prefix ++ format ++ "\n", args) catch {
        const truncated = "...\n";
        @memcpy(buffer[buffer.len - truncated.len ..], truncated);
        writer.end = buffer.len;
    };
    var bytes = writer.buffered();
    const fd = log_fd.load(.acquire);
    while (bytes.len != 0) {
        const written = std.os.linux.write(fd, bytes.ptr, bytes.len);
        switch (std.os.linux.errno(written)) {
            .SUCCESS => bytes = bytes[written..],
            .INTR => {},
            .BADF => std.debug.panic("vow's log fd {d} isn't open for writing", .{fd}),
            // a full disk or a closed pipe; nothing can report it
            else => return,
        }
    }
}

/// The thread that reports a panic, or 0.
var panicking: std.atomic.Value(std.os.linux.pid_t) = .init(0);

/// Hands a panic to the app's vow_on_panic, without threadlocal state. A
/// second panic on the reporting thread aborts. A panic on another thread
/// waits for the report to end the process.
fn panicToApp(message: []const u8, first_trace_address: ?usize) noreturn {
    @branchHint(.cold);
    const tid = std.os.linux.gettid();
    if (panicking.cmpxchgStrong(0, tid, .acq_rel, .acquire)) |reporting| {
        if (reporting == tid) std.process.abort();
        var no_fds: [0]std.os.linux.pollfd = .{};
        while (true) switch (std.os.linux.errno(std.os.linux.ppoll(&no_fds, 0, null, null))) {
            .SUCCESS, .INTR => {},
            else => std.process.abort(),
        };
    }
    var addresses: [64]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(
        .{ .first_address = first_trace_address orelse @returnAddress() },
        &addresses,
    );
    c.vow_on_panic(message.ptr, message.len, trace.return_addresses.ptr, trace.return_addresses.len);
    std.process.abort();
}

/// That libvow exports each function vow.h declares, with vow.h's type.
fn checkExports() void {
    // the translation declares libc's macros too
    @setEvalBranchQuota(100_000);
    for (@typeInfo(c).@"struct".decl_names) |name| {
        if (!std.mem.startsWith(u8, name, "vow_")) continue;
        // the app defines it
        if (std.mem.eql(u8, name, "vow_on_panic")) continue;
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

/// That each of Kind's values is one less than vow.h's constant of the same
/// name, since 0 is a field the app left out.
fn checkKindsFromOne(comptime Kind: type, comptime prefix: []const u8) void {
    for (std.meta.tags(Kind)) |tag| {
        const name = prefix ++ upper(@tagName(tag));
        if (!@hasDecl(c, name)) @compileError("vow.h lacks " ++ name);
        checkSame(@field(c, name), @as(comptime_int, @backingInt(tag)) + 1, name);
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
    /// The configuration as sop sees it, checked as sop checks it, so vow lays
    /// out the shared memory as sop does.
    config: proto.ConfigView,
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
        const count = vow.config.windows.len;
        if (index >= count) impl.assertApiMisuse(
            "window {d}, but the configuration has {d} windows",
            .{ index, count },
        );
        return index;
    }

    fn image(vow: *const Vow, index: u32) u32 {
        const count = vow.config.images.len;
        if (index >= count) impl.assertApiMisuse(
            "image {d}, but the configuration has {d} images",
            .{ index, count },
        );
        return index;
    }

    fn buffer(vow: *const Vow, index: u32) u32 {
        const count = vow.config.buffers.len;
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
    const name = comptime switch (T) {
        u32 => "uint32_t",
        bool => "bool",
        else => "struct " ++ @typeName(T)["vow.struct_".len..],
    };
    return @as(?*T, pointer) orelse impl.assertApiMisuse("a NULL " ++ name ++ " *", .{});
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
    result: *CError,
    comptime Error: type,
    err: *const Error,
) void {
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
    /// Checked, so the arrays it sizes can't overflow, and double_buffered
    /// with no windows.
    window_buffering: proto.WindowBuffering,
    images: []const c.struct_vow_frame_config,
    pipelines: []const c.struct_vow_pipeline_config,
    textures: []const c.struct_vow_texture_config,
    samplers: []const c.struct_vow_sampler_config,
    buffers: []const c.struct_vow_buffer_config,

    fn init(config: *const c.struct_vow_config) CConfig {
        const buffering: proto.WindowBuffering = if (config.window_count == 0)
            .double_buffered
        else switch (config.window_buffering) {
            c.VOW_DOUBLE_BUFFERED => .double_buffered,
            c.VOW_TRIPLE_BUFFERED => .triple_buffered,
            else => impl.assertApiMisuse(
                "a window_buffering of {d}",
                .{config.window_buffering},
            ),
        };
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
            .window_buffering = buffering,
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
        const bytes = string(pointer) orelse
            impl.assertApiMisuse(what ++ " {d} has a NULL name", .{index});
        if (bytes.len == 0) impl.assertApiMisuse(what ++ " {d} has an empty name", .{index});
        return bytes;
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
        const window_names_at = reserver.reserve([]const u8, config.windows.len);
        const image_names_at = reserver.reserve([]const u8, config.images.len);
        const pipeline_names_at = reserver.reserve([]const u8, config.pipelines.len);
        const texture_names_at = reserver.reserve([]const u8, config.textures.len);
        const sampler_names_at = reserver.reserve([]const u8, config.samplers.len);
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
        const window_names = sliceAt([]const u8, mapping, window_names_at, config.windows.len);
        const image_names = sliceAt([]const u8, mapping, image_names_at, config.images.len);
        const pipeline_names = sliceAt([]const u8, mapping, pipeline_names_at, config.pipelines.len);
        const texture_names = sliceAt([]const u8, mapping, texture_names_at, config.textures.len);
        const sampler_names = sliceAt([]const u8, mapping, sampler_names_at, config.samplers.len);
        for (config.windows, window_names, 0..) |*w, *name, index| {
            name.* = CConfig.name(w.name, "window", index);
        }
        for (config.images, image_names, 0..) |*m, *name, index| {
            name.* = CConfig.name(m.name, "image", index);
        }
        for (config.windows, window_limits, window_names) |*w, *limits, name| {
            limits.* = frameLimits(w.limits, "window", name);
        }
        for (config.images, image_limits, image_names) |*m, *limits, name| {
            limits.* = frameLimits(m.limits, "image", name);
        }
        for (config.pipelines, pipelines, pipeline_names, 0..) |*p, *pipeline, *name, index| {
            name.* = CConfig.name(p.name, "pipeline", index);
            const reader: EnumReader = .{ .what = "pipeline", .name = name.* };
            pipeline.* = .{
                .vertex_spirv = spirv(p.vertex_spirv, p.vertex_spirv_size, "vertex", index),
                .fragment_spirv = spirv(p.fragment_spirv, p.fragment_spirv_size, "fragment", index),
                .push_size = p.push_size,
                .topology = reader.required(proto.Config.Topology, p.topology, "topology"),
                .blend = if (@as(?*const c.struct_vow_blend, p.blend)) |blend| .{
                    .enabled = .yes,
                    .color_src = reader.factor(blend.color.src, "blend.color.src"),
                    .color_dst = reader.factor(blend.color.dst, "blend.color.dst"),
                    .color_op = reader.op(blend.color.op, "blend.color.op"),
                    .alpha_src = reader.factor(blend.alpha.src, "blend.alpha.src"),
                    .alpha_dst = reader.factor(blend.alpha.dst, "blend.alpha.dst"),
                    .alpha_op = reader.op(blend.alpha.op, "blend.alpha.op"),
                } else impl.ConfigSource.no_blend,
            };
        }
        for (config.textures, textures, texture_names, 0..) |*t, *texture, *name, index| {
            name.* = CConfig.name(t.name, "texture", index);
            const reader: EnumReader = .{ .what = "texture", .name = name.* };
            texture.* = .{
                .width = t.width,
                .height = t.height,
                .format = reader.required(proto.Config.Format, t.format, "format"),
            };
        }
        for (config.samplers, samplers, sampler_names, 0..) |*s, *sampler, *name, index| {
            name.* = CConfig.name(s.name, "sampler", index);
            const reader: EnumReader = .{ .what = "sampler", .name = name.* };
            sampler.* = .{
                .filter = reader.required(proto.Config.Filter, s.filter, "filter"),
                .address_mode = reader.required(
                    proto.Config.AddressMode,
                    s.address_mode,
                    "address_mode",
                ),
            };
        }
        for (config.buffers, buffers, 0..) |*b, *buffer, index| {
            const name = CConfig.name(b.name, "buffer", index);
            buffer.* = .{
                .size = std.math.cast(u32, b.size) orelse impl.assertApiMisuse(
                    "buffer {s} is {d} bytes, more than 4 GiB",
                    .{ name, b.size },
                ),
            };
        }
        const source: impl.ConfigSource = .{
            .application_name = config.application_name,
            .application_version = config.application_version,
            .windows = window_limits,
            .window_buffering = config.window_buffering,
            .images = image_limits,
            .pipelines = pipelines,
            .textures = textures,
            .samplers = samplers,
            .buffers = buffers,
            .names = .init(.{
                .window = window_names,
                .image = image_names,
                .pipeline = pipeline_names,
                .texture = texture_names,
                .sampler = sampler_names,
            }),
        };
        if (source.misalignedShader()) |index| impl.assertApiMisuse(
            "pipeline {s}'s SPIR-V isn't whole words",
            .{CConfig.name(config.pipelines[index].name, "pipeline", index)},
        );
        return .{ .source = source, .mapping = mapping };
    }

    fn frameLimits(
        limits: c.struct_vow_frame_limits,
        what: []const u8,
        name: []const u8,
    ) proto.Config.FrameLimits {
        return .{
            .max_uploads = limits.max_uploads,
            .max_passes = limits.max_passes,
            .max_draws = limits.max_draws,
            .max_clips = std.math.cast(u16, limits.max_clips) orelse impl.assertApiMisuse(
                "{s} {s} has max_clips {d}, more than {d}",
                .{ what, name, limits.max_clips, std.math.maxInt(u16) },
            ),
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
    /// configuration, so misuse names the field as vow.h does.
    const EnumReader = struct {
        what: []const u8,
        name: []const u8,

        /// first is vow.h's value for E's first tag.
        fn get(
            reader: *const EnumReader,
            comptime E: type,
            value: c_uint,
            comptime field: []const u8,
            comptime first: u1,
        ) E {
            if (value >= first) if (std.enums.fromInt(E, value - first)) |result| return result;
            impl.assertApiMisuse(
                "{s} {s} has {s} {d}, which isn't valid",
                .{ reader.what, reader.name, field, value },
            );
        }

        /// A field whose vow.h values start at 1, so 0 is a field the app
        /// left out.
        fn required(
            reader: *const EnumReader,
            comptime E: type,
            value: c_uint,
            comptime field: []const u8,
        ) E {
            if (value == 0) impl.assertApiMisuse(
                "{s} {s} has no {s}",
                .{ reader.what, reader.name, field },
            );
            return reader.get(E, value, field, 1);
        }

        fn factor(
            reader: *const EnumReader,
            value: c_uint,
            comptime field: []const u8,
        ) proto.Config.BlendFactor {
            return reader.required(proto.Config.BlendFactor, value, field);
        }

        fn op(
            reader: *const EnumReader,
            value: c_uint,
            comptime field: []const u8,
        ) proto.Config.BlendOp {
            return reader.get(proto.Config.BlendOp, value, field, 0);
        }
    };
};

/// Where each part of a vow goes in its mapping, after the Vow.
const Layout = struct {
    size: usize,
    config_memory: usize,
    frames: usize,
    shared_frames: usize,
    window_memfds: usize,
    windows: usize,
    wayland_windows: usize,
    wayland_image_fds: usize,
    window_retire_timeouts: usize,
    images: usize,
    image_memfds: usize,
    draw_timeouts: usize,
    image_retire_timeouts: usize,
    sop_read_buffer: usize,
    sop_write_buffer: usize,

    fn init(config: *const CConfig, config_size: usize) Layout {
        const window_count = config.windows.len;
        const image_count = config.images.len;
        const frame_count = window_count + image_count;
        var reserver: Reserver = .{ .size = @sizeOf(Vow) };
        var layout: Layout = undefined;
        layout.config_memory = reserver.reserve(proto.Config, 0);
        reserver.size += config_size;
        layout.frames = reserver.reserve(impl.Frame, frame_count);
        layout.shared_frames = reserver.reserve(proto.Frame, frame_count);
        layout.window_memfds = reserver.reserve(std.os.linux.fd_t, window_count);
        layout.windows = reserver.reserve(?impl.Gpu.AttachedWindow, window_count);
        layout.wayland_windows = reserver.reserve(impl.Gpu.WaylandWindow, window_count);
        layout.wayland_image_fds = reserver.reserve(
            std.os.linux.fd_t,
            2 * window_count * config.window_buffering.count(usize),
        );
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

/// vow_init calls this when it fails before Gpu.init. Once Gpu.init runs, it
/// closes the socket itself.
fn closeX11Socket(d: *const c.struct_vow_display) void {
    if (d.kind == c.VOW_DISPLAY_X11) linux.close(.socket, d.unnamed_0.x11.socket);
}

fn display(d: *const c.struct_vow_display) impl.Display {
    return switch (d.kind) {
        c.VOW_DISPLAY_X11 => .{ .x11 = .{
            .socket = d.unnamed_0.x11.socket,
            .resource_id_base = d.unnamed_0.x11.resource_id_base,
            .resource_id_mask = d.unnamed_0.x11.resource_id_mask,
            .depth = d.unnamed_0.x11.depth,
            .shm_opcode = d.unnamed_0.x11.shm_opcode,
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
    const log_level: std.log.Level = if (options.sop_log_level == c.VOW_LOG_DEFAULT)
        .info
    else
        std.enums.fromInt(std.log.Level, options.sop_log_level - 1) orelse
            impl.assertApiMisuse("a sop_log_level of {d}", .{options.sop_log_level});
    if (options.sop_stderr == 0) impl.assertApiMisuse("a sop_stderr of 0, stdin", .{});
    if (options.envp == null) impl.assertApiMisuse("a NULL envp", .{});
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(options.envp);

    const source = Source.init(&config, err) catch {
        closeX11Socket(&options.display);
        return null;
    };
    defer linux.munmap(source.mapping);
    const config_size = source.source.size();
    const layout: Layout = .init(&config, config_size);
    const mapping = switch (anonymousMap(layout.size)) {
        .mapped => |mapped| mapped,
        .errno => |e| {
            formatMessage(&err.message, "mmap of {d} bytes for the vow failed, errno {d}", .{
                layout.size,
                @backingInt(e),
            });
            closeX11Socket(&options.display);
            return null;
        },
    };
    const vow: *Vow = @ptrCast(mapping.ptr);
    const config_memory: []align(@alignOf(proto.Config)) u8 =
        @alignCast(mapping[layout.config_memory..][0..config_size]);
    source.source.serialize(config_memory);
    var config_err: proto.ConfigError = undefined;
    const view = proto.ConfigView.init(config_memory, &config_err) catch
        impl.assertApiMisuse("{f}", .{config_err});
    const window_count = config.windows.len;
    const image_count = config.images.len;
    const frame_count = window_count + image_count;
    vow.* = .{
        .gpu = undefined,
        .config = view,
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
            .wayland_image_fds = sliceAt(
                std.os.linux.fd_t,
                mapping,
                layout.wayland_image_fds,
                2 * window_count * config.window_buffering.count(usize),
            ),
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
    vow.gpu.deinit(vow.storage, timeout(timeout_ms));
    linux.munmap(vow.mapping);
}

pub export fn vow_log_sop_stacks(c_vow: ?*const c.struct_vow) void {
    fromConstC(c_vow).gpu.logSopStacks();
}

pub export fn vow_fd(c_vow: ?*const c.struct_vow) c_int {
    return fromConstC(c_vow).gpu.fd();
}

pub export fn vow_dispatch(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_dispatch_error,
) bool {
    const err_out = out(c.struct_vow_dispatch_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DispatchError = undefined;
    vow.gpu.dispatch(vow.storage, &err) catch {
        setError(
            c.struct_vow_dispatch_error,
            err_out,
            impl.DispatchError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_load_vulkan(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_load_vulkan_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_load_vulkan_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.LoadVulkanError = undefined;
    vow.gpu.loadVulkan(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_load_vulkan_error,
            err_out,
            impl.LoadVulkanError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_load_vulkan_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_load_vulkan_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_load_vulkan_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.LoadVulkanError = undefined;
    vow.gpu.loadVulkanResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_load_vulkan_error, err_out, impl.LoadVulkanError, &err);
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
    const err_out = out(c.struct_vow_alloc_device_list_error, c_err);
    const count_out = out(u32, count);
    const vow = fromC(c_vow);
    var err: impl.AllocDeviceListError = undefined;
    count_out.* = vow.gpu.allocDeviceList(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_alloc_device_list_error,
            err_out,
            impl.AllocDeviceListError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_alloc_device_list_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_alloc_device_list_error,
    count: [*c]u32,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_alloc_device_list_error, c_err);
    const count_out = out(u32, count);
    const vow = fromC(c_vow);
    var err: impl.AllocDeviceListError = undefined;
    count_out.* = vow.gpu.allocDeviceListResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_alloc_device_list_error, err_out, impl.AllocDeviceListError, &err);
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
    const err_out = out(c.struct_vow_read_device_error, c_err);
    const device_out = out(c.struct_vow_device, device);
    const vow = fromC(c_vow);
    var err: impl.ReadDeviceError = undefined;
    const read = vow.gpu.readDevice(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_read_device_error,
            err_out,
            impl.ReadDeviceError,
            &err,
        );
        return false;
    };
    // laid out alike, as the comptime block checks
    device_out.* = @as(*const c.struct_vow_device, @ptrCast(&read)).*;
    return true;
}

pub export fn vow_dealloc_device_list(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_dealloc_device_list_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_dealloc_device_list_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DeallocDeviceListError = undefined;
    vow.gpu.deallocDeviceList(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_dealloc_device_list_error,
            err_out,
            impl.DeallocDeviceListError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_dealloc_device_list_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_dealloc_device_list_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_dealloc_device_list_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DeallocDeviceListError = undefined;
    vow.gpu.deallocDeviceListResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_dealloc_device_list_error, err_out, impl.DeallocDeviceListError, &err);
        return false;
    };
    return true;
}

fn createDeviceOptions(flags: u32) impl.CreateDeviceOptions {
    if (flags & ~@as(u32, c.VOW_CREATE_DEVICE_EXPLICIT_SYNC) != 0) impl.assertApiMisuse(
        "vow_create_device's flags are 0x{x}",
        .{flags},
    );
    return .{ .explicit_sync = flags & c.VOW_CREATE_DEVICE_EXPLICIT_SYNC != 0 };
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
    const err_out = out(c.struct_vow_create_device_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.CreateDeviceError = undefined;
    vow.gpu.createDevice(
        vow.storage,
        &err,
        index,
        modifierSlice(modifiers, modifier_count),
        createDeviceOptions(flags),
        timeout(timeout_ms),
    ) catch {
        setError(
            c.struct_vow_create_device_error,
            err_out,
            impl.CreateDeviceError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_create_device_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_create_device_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_create_device_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.CreateDeviceError = undefined;
    vow.gpu.createDeviceResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_create_device_error, err_out, impl.CreateDeviceError, &err);
        return false;
    };
    return true;
}

pub export fn vow_destroy_device(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_destroy_device_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_destroy_device_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DestroyDeviceError = undefined;
    vow.gpu.destroyDevice(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_destroy_device_error,
            err_out,
            impl.DestroyDeviceError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_destroy_device_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_destroy_device_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_destroy_device_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DestroyDeviceError = undefined;
    vow.gpu.destroyDeviceResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_destroy_device_error, err_out, impl.DestroyDeviceError, &err);
        return false;
    };
    return true;
}

pub export fn vow_buffer(c_vow: ?*c.struct_vow, buffer: u32) [*c]u8 {
    const vow = fromC(c_vow);
    const index = vow.buffer(buffer);
    const view = &vow.config;
    return vow.gpu.buffer(view.bufferOffset(index), view.buffers[index].size).ptr;
}

pub export fn vow_buffer_address(c_vow: ?*const c.struct_vow, buffer: u32) u64 {
    const vow = fromConstC(c_vow);
    return vow.gpu.bufferAddress(vow.config.bufferOffset(vow.buffer(buffer)));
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
    const err_out = out(c.struct_vow_attach_window_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.AttachWindowError = undefined;
    vow.gpu.attachWindow(vow.storage, &err, vow.window(window), .{
        .width = width,
        .height = height,
        .handle = if (vow.storage.wayland_windows == null)
            .{ .x11 = handle }
        else
            .{ .wayland = handle },
    }, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_attach_window_error,
            err_out,
            impl.AttachWindowError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_attach_window_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_attach_window_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_attach_window_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.AttachWindowError = undefined;
    vow.gpu.attachWindowResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_attach_window_error, err_out, impl.AttachWindowError, &err);
        return false;
    };
    return true;
}

pub export fn vow_detach_window(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_detach_window_error,
    window: u32,
    flags: u32,
    retire_timeout_ms: u32,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_detach_window_error, c_err);
    const vow = fromC(c_vow);
    if (flags & ~@as(u32, c.VOW_DETACH_WINDOW_DESTROYED) != 0) impl.assertApiMisuse(
        "vow_detach_window's flags are 0x{x}",
        .{flags},
    );
    var err: impl.DetachWindowError = undefined;
    vow.gpu.detachWindow(vow.storage, &err, vow.window(window), .{
        .destroyed = flags & c.VOW_DETACH_WINDOW_DESTROYED != 0,
        .retire_timeout = timeout(retire_timeout_ms),
    }, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_detach_window_error,
            err_out,
            impl.DetachWindowError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_detach_window_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_detach_window_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_detach_window_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DetachWindowError = undefined;
    vow.gpu.detachWindowResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_detach_window_error, err_out, impl.DetachWindowError, &err);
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
    retire_timeout_ms: u32,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_resize_window_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.ResizeWindowError = undefined;
    vow.gpu.resizeWindow(vow.storage, &err, vow.window(window), width, height, .{
        .retire_timeout = timeout(retire_timeout_ms),
    }, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_resize_window_error,
            err_out,
            impl.ResizeWindowError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_resize_window_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_resize_window_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_resize_window_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.ResizeWindowError = undefined;
    vow.gpu.resizeWindowResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_resize_window_error, err_out, impl.ResizeWindowError, &err);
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
    const err_out = out(c.struct_vow_new_window_images_error, c_err);
    const has_images_out = out(bool, has_images);
    const images_out = out(c.struct_vow_window_images, c_images);
    const vow = fromC(c_vow);
    var err: impl.NewWindowImagesError = undefined;
    const new = vow.gpu.newWindowImages(vow.storage, &err, vow.window(window), timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_new_window_images_error,
            err_out,
            impl.NewWindowImagesError,
            &err,
        );
        return false;
    };
    fillWindowImages(new, has_images_out, images_out);
    return true;
}

pub export fn vow_new_window_images_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_new_window_images_error,
    has_images: [*c]bool,
    c_images: [*c]c.struct_vow_window_images,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_new_window_images_error, c_err);
    const has_images_out = out(bool, has_images);
    const images_out = out(c.struct_vow_window_images, c_images);
    const vow = fromC(c_vow);
    var err: impl.NewWindowImagesError = undefined;
    const new = vow.gpu.newWindowImagesResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_new_window_images_error,
            err_out,
            impl.NewWindowImagesError,
            &err,
        );
        return false;
    };
    fillWindowImages(new, has_images_out, images_out);
    return true;
}

fn fillWindowImages(
    new: ?impl.WindowImages,
    has_images: *bool,
    result: *c.struct_vow_window_images,
) void {
    has_images.* = new != null;
    const images = new orelse return;
    result.* = .{
        .width = images.width,
        .height = images.height,
        .count = switch (images.memory) {
            inline else => |memory| @intCast(memory.offsets.len),
        },
    };
    switch (images.memory) {
        .shm => |shm| {
            result.memory = c.VOW_WINDOW_IMAGES_SHM;
            result.unnamed_0.shm = .{
                .memfd = shm.memfd,
                .size = shm.size,
                .stride = shm.stride,
                .offsets = shm.offsets.ptr,
            };
        },
        .dmabuf => |dmabuf| {
            result.memory = c.VOW_WINDOW_IMAGES_DMABUF;
            result.unnamed_0.dmabuf = .{
                .fds = dmabuf.fds.ptr,
                .modifiers = dmabuf.modifiers.ptr,
                .offsets = dmabuf.offsets.ptr,
                .strides = dmabuf.strides.ptr,
                .timelines = if (dmabuf.timelines.len == 0) null else dmabuf.timelines.ptr,
            };
        },
    }
}

pub export fn vow_set_window_buffers(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_set_window_buffers_error,
    window: u32,
    c_buffers: [*c]const c.struct_vow_window_buffers,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_set_window_buffers_error, c_err);
    const vow = fromC(c_vow);
    const buffers = @as(?*const c.struct_vow_window_buffers, c_buffers) orelse
        impl.assertApiMisuse("NULL window buffers", .{});
    var err: impl.SetWindowBuffersError = undefined;
    const ids = @as(?[*]const u32, buffers.ids) orelse
        impl.assertApiMisuse("window buffers with NULL ids", .{});
    const timelines = @as(?[*]const u32, buffers.syncobj_timelines);
    if ((timelines != null) != vow.gpu.windowImagesHaveTimelines()) impl.assertApiMisuse(
        "window buffers {s} syncobj_timelines, for images {s} timelines",
        .{
            if (timelines != null) "with" else "without",
            if (vow.gpu.windowImagesHaveTimelines()) "with" else "without",
        },
    );
    vow.gpu.setWindowBuffers(vow.storage, &err, vow.window(window), .{
        .ids = ids[0..buffers.count],
        .explicit_sync = if (timelines) |sync_timelines| .{
            .surface = buffers.syncobj_surface,
            .timelines = sync_timelines[0..buffers.count],
        } else null,
    }, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_set_window_buffers_error,
            err_out,
            impl.SetWindowBuffersError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_set_window_buffers_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_set_window_buffers_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_set_window_buffers_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.SetWindowBuffersError = undefined;
    vow.gpu.setWindowBuffersResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_set_window_buffers_error, err_out, impl.SetWindowBuffersError, &err);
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

pub export fn vow_submit(c_vow: ?*c.struct_vow, window: u32, frame_timeout_ms: u32) void {
    const vow = fromC(c_vow);
    vow.gpu.submit(vow.storage, vow.window(window), .{
        .frame_timeout = timeout(frame_timeout_ms),
    });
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
    const err_out = out(c.struct_vow_frame_error, c_err);
    const vow = fromConstC(c_vow);
    const storage = vow.constStorage();
    const failure = vow.gpu.frameFailure(storage, vow.window(window)) orelse return false;
    setError(
        c.struct_vow_frame_error,
        err_out,
        impl.FrameError,
        &failure,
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
    const view = frame.config;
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

pub export fn vow_frame_pass(
    c_frame: ?*c.struct_vow_frame,
    load_op: c.enum_vow_load_op,
    clear: [*c]const f32,
) void {
    const load: impl.Load = switch (load_op) {
        c.VOW_LOAD_OP_CLEAR => clear: {
            if (clear == null) impl.assertApiMisuse(
                "a pass with VOW_LOAD_OP_CLEAR and a NULL clear",
                .{},
            );
            break :clear .{ .clear = clear[0..4].* };
        },
        c.VOW_LOAD_OP_LOAD, c.VOW_LOAD_OP_DONT_CARE => load: {
            if (clear != null) impl.assertApiMisuse(
                "a pass with load_op {d}, which takes no clear, and a clear",
                .{load_op},
            );
            break :load if (load_op == c.VOW_LOAD_OP_LOAD) .load else .dont_care;
        },
        else => impl.assertApiMisuse("a load_op of {d}", .{load_op}),
    };
    frameFromC(c_frame).pass(load);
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
    const pipelines = frame.config.pipelines;
    if (pipeline >= pipelines.len) impl.assertApiMisuse(
        "a draw with pipeline {d}, but the configuration has {d} pipelines",
        .{ pipeline, pipelines.len },
    );
    if (push_size != pipelines[pipeline].push_size) impl.assertApiMisuse(
        "a draw with {d} bytes of push constants, but pipeline {s} takes {d}",
        .{ push_size, frame.config.name(.pipeline, pipeline), pipelines[pipeline].push_size },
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
    const err_out = out(c.struct_vow_create_image_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.CreateImageError = undefined;
    vow.gpu.createImage(vow.storage, &err, vow.image(image), width, height, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_create_image_error,
            err_out,
            impl.CreateImageError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_create_image_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_create_image_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_create_image_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.CreateImageError = undefined;
    vow.gpu.createImageResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_create_image_error, err_out, impl.CreateImageError, &err);
        return false;
    };
    return true;
}

pub export fn vow_destroy_image(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_destroy_image_error,
    image: u32,
    retire_timeout_ms: u32,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_destroy_image_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DestroyImageError = undefined;
    vow.gpu.destroyImage(vow.storage, &err, vow.image(image), .{
        .retire_timeout = timeout(retire_timeout_ms),
    }, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_destroy_image_error,
            err_out,
            impl.DestroyImageError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_destroy_image_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_destroy_image_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_destroy_image_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DestroyImageError = undefined;
    vow.gpu.destroyImageResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_destroy_image_error, err_out, impl.DestroyImageError, &err);
        return false;
    };
    return true;
}

pub export fn vow_begin_image_frame(c_vow: ?*c.struct_vow, image: u32) ?*c.struct_vow_frame {
    const vow = fromC(c_vow);
    const index = vow.image(image);
    const frame = &vow.frames[vow.config.windows.len + index];
    frame.* = vow.gpu.beginImageFrame(vow.storage, index);
    return @ptrCast(frame);
}

pub export fn vow_draw_image(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_draw_image_error,
    image: u32,
    draw_timeout_ms: u32,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_draw_image_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DrawImageError = undefined;
    vow.gpu.drawImage(vow.storage, &err, vow.image(image), .{
        .draw_timeout = timeout(draw_timeout_ms),
    }, timeout(timeout_ms)) catch {
        setError(
            c.struct_vow_draw_image_error,
            err_out,
            impl.DrawImageError,
            &err,
        );
        return false;
    };
    return true;
}

pub export fn vow_draw_image_resume(
    c_vow: ?*c.struct_vow,
    c_err: [*c]c.struct_vow_draw_image_error,
    timeout_ms: u32,
) bool {
    const err_out = out(c.struct_vow_draw_image_error, c_err);
    const vow = fromC(c_vow);
    var err: impl.DrawImageError = undefined;
    vow.gpu.drawImageResume(vow.storage, &err, timeout(timeout_ms)) catch {
        setError(c.struct_vow_draw_image_error, err_out, impl.DrawImageError, &err);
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
    const err_out = out(c.struct_vow_frame_error, c_err);
    const vow = fromConstC(c_vow);
    const failure = vow.gpu.imageFailure(vow.constStorage(), vow.image(image)) orelse return false;
    setError(
        c.struct_vow_frame_error,
        err_out,
        impl.FrameError,
        &failure,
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
