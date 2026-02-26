//! The process that owns the GPU for a vow app. It's built with the app's
//! vow_config.

// sop usually shares stderr with the app, so it writes each line, and
// its panic and crash traces, through a buffer, in as few writes as it can:
// one write isn't split up, but the other process can write between two.

pub const std_options: std.Options = .{
    // in every build mode, so a crash in a release build prints its trace
    .enable_segfault_handler = true,
    .logFn = logFn,
};

pub const panic = std.debug.FullPanic(panicFn);

pub const debug = struct {
    pub fn handleSegfault(
        addr: ?usize,
        name: []const u8,
        context: ?std.debug.CpuContextPtr,
    ) noreturn {
        if (crashing) std.process.abort();
        crashing = true;
        // TODO: also take the stderr lock in the memory shared with the app
        const stderr = std.debug.lockStderr(&crash_buffer).terminal();
        // like Zig's handler, it prints what it can
        if (addr) |a| {
            stderr.writer.print("{s} at address 0x{x}\n", .{ name, a }) catch {};
        } else {
            stderr.writer.print("{s}\n", .{name}) catch {};
        }
        if (context) |c| std.debug.writeCurrentStackTrace(
            .{ .context = c, .allow_unsafe_unwind = true },
            stderr,
        ) catch {};
        std.debug.unlockStderr();
        std.process.abort();
    }
};

pub fn main(init: std.process.Init.Minimal) noreturn {
    if (test_hooks.enabled) test_hooks.initSop(vowproto.fds.end);
    var args = init.args.iterate();
    _ = args.skip();
    // every X11 message sop reads is 32 bytes; it never reads Wayland's
    var x11_read_buffer: [256]u8 = undefined;
    // a frame's requests are about 112 bytes
    const x11_write_buffer_size = 256;
    // a frame's requests are 52 bytes
    const wayland_write_buffer_size = 64;
    const display_write_buffer_size = @max(x11_write_buffer_size, wayland_write_buffer_size);
    var display_write_buffer: [display_write_buffer_size]u8 = undefined;
    const shared: *vowproto.Shared = blk: {
        const size = switch (linux.fileSize(vowproto.fds.shared)) {
            .size => |size| size,
            .errno => |e| errExit("statx of the shared memfd failed, errno {d}", .{e}),
        };
        if (size != @sizeOf(vowproto.Shared)) errExit(
            "the app's shared memory is {d} bytes, but sop's vow_config makes it {d}",
            .{ size, @sizeOf(vowproto.Shared) },
        );
        // writable for the flags sop sets and clears
        break :blk switch (linux.mmap(.shared_rw, vowproto.fds.shared, size)) {
            .mapped => |mapped| @ptrCast(mapped.ptr),
            .errno => |e| errExit("mmap of the shared memfd failed, errno {d}", .{e}),
        };
    };
    const display_arg = args.next() orelse
        errExit("missing the display, x11, wayland or headless, on the command-line", .{});
    var state: State = .{ .shared = shared, .display = if (std.mem.eql(u8, display_arg, "x11")) .{ .x11 = .{
        .reader = .init(vowproto.fds.display, &x11_read_buffer),
        .writer = .init(vowproto.fds.display, &display_write_buffer, .{ .drain = .sendmsg }),
        .sink = undefined,
        .source = undefined,
        .ids = x11.IdRange.init(
            @fromBackingInt(numberArg(u32, &args, "X11 resource id base")),
            @fromBackingInt(numberArg(u32, &args, "X11 resource id mask")),
        ) catch errExit("invalid X11 resource ids on the command-line", .{}),
        .depth = x11.Depth.init(numberArg(u8, &args, "X11 depth")) orelse
            errExit("invalid X11 depth on the command-line", .{}),
        .shm_opcode = numberArg(u8, &args, "MIT-SHM opcode"),
        .shm_event_base = numberArg(u8, &args, "MIT-SHM event base"),
        .present_opcode = numberArg(u8, &args, "Present opcode"),
        .dri3_opcode = switch (numberArg(u8, &args, "DRI3 opcode")) {
            0 => null,
            else => |opcode| opcode,
        },
    } } else if (std.mem.eql(u8, display_arg, "wayland")) .{ .wayland = .{
        .writer = .init(vowproto.fds.display, &display_write_buffer, .{ .drain = .sendmsg }),
    } } else if (std.mem.eql(u8, display_arg, "headless"))
        .headless
    else
        errExit("invalid display on command-line '{s}'", .{display_arg}) };
    if (args.next()) |arg| errExit("extra argument on command-line '{s}'", .{arg});
    switch (state.display) {
        .x11 => |*connection| {
            connection.sink = .{ .writer = &connection.writer.interface };
            connection.source = .initAfterSetup(&connection.reader.interface);
            const id_count = state.windows.len * X11.WindowIds.count;
            if (id_count != 0 and connection.ids.add(@intCast(id_count - 1)) == null) errExit(
                "the X server gave sop too few ids for its {d} windows, which take {d}",
                .{ state.windows.len, id_count },
            );
        },
        .wayland, .headless => {},
    }

    // so a process the driver starts can't hold the socket open after sop
    // exits, which is how the app sees sop exit
    linux.setCloexec(vowproto.fds.socket);
    if (state.display != .headless) linux.setCloexec(vowproto.fds.display);
    linux.setCloexec(vowproto.fds.frame_eventfd);
    linux.setCloexec(vowproto.fds.shared);

    var read_buffer: [vowproto.request_buffer_size]u8 = undefined;
    var write_buffer: [vowproto.reply_buffer_size]u8 = undefined;
    var reader: linux.FdReader = .init(vowproto.fds.socket, &read_buffer);
    var writer: linux.FdWriter = .init(vowproto.fds.socket, &write_buffer, .{ .drain = .sendmsg });
    while (true) {
        parse: while (true) switch (vowproto.Request.parse(reader.interface.buffered())) {
            .complete => |parsed| {
                reader.interface.toss(parsed.size);
                switch (parsed.request) {
                    .load_vulkan => loadVulkan(&state, &writer),
                    .alloc_device_list => allocDeviceList(&state, &writer),
                    .dealloc_device_list => deallocDeviceList(&state),
                    .create_device => |create| createDevice(&state, &writer, &reader, create),
                    .destroy_device => destroyDevice(&state),
                    .attach_window => |window| attachWindow(&state, &writer, window),
                    .detach_window => |index| detachWindow(&state, index),
                    .resize_window => |resize| resizeWindow(&state, &writer, resize),
                    .window_buffers => |set| windowBuffers(&state, &writer, set),
                    .window_images => |index| windowImages(&state, &writer, index),
                    .create_image => |image| createImage(&state, &writer, image),
                    .destroy_image => |index| destroyImage(&state, index),
                    .draw_image => |index| drawImage(&state, &writer, index),
                }
            },
            .incomplete => break :parse,
            .unknown_tag => |tag| errExit("the app sent unknown request {d}", .{tag}),
        };
        // a reply's read can take IdleNotifies along with it, which poll
        // wouldn't see
        if (state.display == .x11) takeBufferedIdleNotifies(&state, &writer);
        // poll skips a negative fd
        var fds: [3 + state.windows.len]std.os.linux.pollfd = undefined;
        fds[0] = .{ .fd = vowproto.fds.socket, .events = std.os.linux.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = vowproto.fds.frame_eventfd, .events = std.os.linux.POLL.IN, .revents = 0 };
        fds[2] = .{
            .fd = if (state.display == .x11) vowproto.fds.display else -1,
            .events = std.os.linux.POLL.IN,
            .revents = 0,
        };
        for (fds[3..], &state.windows) |*fd, *maybe_window| fd.* = .{
            .fd = if (maybe_window.*) |*window|
                if (window.gpu_frame) |gpu_frame| gpu_frame.sync_file else -1
            else
                -1,
            .events = std.os.linux.POLL.IN,
            .revents = 0,
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{e}),
        }
        for (fds[3..], &state.windows) |fd, *maybe_window| if (fd.revents != 0) {
            if (fd.revents != std.os.linux.POLL.IN) errExit(
                "poll gave a frame's sync file revents 0x{x}",
                .{fd.revents},
            );
            finishGpuFrame(&state, &writer, &maybe_window.*.?, .{ .wait = false });
        };
        if (fds[2].revents != 0) {
            const connection = &state.display.x11;
            // one read, of what the X server has sent so far
            connection.reader.interface.fillMore() catch |e| connection.readFailed(e);
            takeBufferedIdleNotifies(&state, &writer);
        }
        // a hang-up or an error reads as one too
        if (fds[0].revents != 0) {
            // one read, of what the app has sent so far
            reader.interface.fillMore() catch |e| {
                switch (e) {
                    // the app exited or called Gpu.deinit
                    error.EndOfStream => {},
                    error.ReadFailed => switch (reader.errno) {
                        // the same, with what sop sent still unread
                        .CONNRESET => {},
                        else => |errno| errExit(
                            "read from the app failed, errno {d}",
                            .{errno},
                        ),
                    },
                }
                if (reader.interface.bufferedLen() != 0) {
                    errExit("the app hung up mid request", .{});
                }
                exit(.success);
            };
            // before the frame eventfd: the app attaches a window before it
            // wakes sop for the window's first frame
            continue;
        }
        if (fds[1].revents != 0) {
            if (fds[1].revents != std.os.linux.POLL.IN) errExit(
                "poll gave the frame eventfd revents 0x{x}",
                .{fds[1].revents},
            );
            switch (linux.eventfd.take(vowproto.fds.frame_eventfd)) {
                .value => {
                    if (state.display == .wayland) drawReleasedFrames(&state, &writer);
                    takeFrames(&state, &writer);
                },
                .errno => |e| errExit("eventfd read failed, errno {d}", .{e}),
            }
        }
    }
}

const State = struct {
    shared: *vowproto.Shared,
    display: union(enum) { x11: X11, wayland: Wayland, headless },
    windows: [@typeInfo(config.WindowId).@"enum".field_names.len]?Window = @splat(null),
    images: [@typeInfo(config.ImageId).@"enum".field_names.len]?Image = @splat(null),
    load_state: union(enum) {
        init,
        vulkan_loaded: Vulkan,
        device_loaded: Loaded,
    } = .init,
    device_list: ?DeviceList = null,

    const Window = struct {
        attached: vowproto.Request.Window,
        presenter: union(enum) { x11: X11.Window, wayland: WaylandWindow },
        /// None after a resize fails, until one succeeds.
        renderer: ?Renderer,
        /// Whether its last frame failed, after which it takes no frame
        /// until a resize makes its renderer again.
        frame_failed: bool = false,
        /// Its frame the GPU is working on, presented once it's done.
        gpu_frame: ?GpuFrame = null,
    };
    const Image = struct {
        renderer: Renderer,
        /// Whether its last draw failed, after which it takes none until
        /// it's created again.
        failed: bool = false,
    };
    const GpuFrame = struct {
        /// Readable once the frame's work is done.
        sync_file: std.os.linux.fd_t,
        /// The window buffer, or X11 pixmap, it's drawn into.
        buffer: usize,
    };
    const WaylandWindow = struct {
        /// The app's wl_buffers, buffer i on the renderer's dma-buf i, or on
        /// frame i in frames.
        buffers: [vowproto.window_buffer_count]u32 = undefined,
        /// Whether buffers are for the window's size. From a resize until the
        /// app sends new ones, it can still release the old ones.
        buffers_set: bool = false,
        /// Without dma-bufs, the window's memfd, mapped for its frames at its
        /// size by the attach or resize, after vow grew it.
        frames: ?[]align(std.heap.page_size_min) u8 = null,
        /// A frame to draw once a buffer is released or the app sends new
        /// ones.
        frame_pending: bool = false,
    };
    const Vulkan = struct { vki: vk.InstanceWrapper, instance: vk.Instance };
    const Loaded = struct { vulkan: Vulkan, device: Device, resources: Resources };
    const DeviceList = struct {
        arena: std.heap.ArenaAllocator,
        physical_devices: []const vk.PhysicalDevice,
        checks: []const Check,
        /// For graphicsQueueFamily, as many as any of the devices has.
        families: []vk.QueueFamilyProperties,

        const Check = struct { missing: vowproto.Device.Missing, dma_buf: bool };
    };
    const Device = struct {
        vkd: vk.DeviceWrapper,
        handle: vk.Device,
        physical_device: vk.PhysicalDevice,
        queue_family: u32,
        queue: vk.Queue,
        /// The modifiers both the driver renders window images with as
        /// dma-bufs and the compositor takes, empty without the dma-buf
        /// extensions. From page_allocator.
        dmabuf_modifiers: []u64,
        /// Whether frames' semaphores export as sync files, which the main
        /// loop waits on before it waits on the frames' fences. Without, each
        /// frame is waited for as it's submitted.
        sync_files: bool,
    };
};

fn loadVulkan(state: *State, writer: *linux.FdWriter) void {
    switch (state.load_state) {
        .init => {},
        .vulkan_loaded, .device_loaded => exitApiMisuse(
            "loadVulkan when Vulkan is already loaded",
            .{},
        ),
    }
    const reply: vowproto.LoadVulkanReply = blk: {
        const library = dlopen(vowproto.vulkan_name, rtld_now) orelse library: {
            const search_error = dlerrorText();
            var path_buffer: [vulkan_path_size_max]u8 = undefined;
            for (vowproto.vulkan_search_dirs, 0..) |dir, index| {
                const path = std.fmt.bufPrintSentinel(
                    &path_buffer,
                    "{s}/{s}",
                    .{ dir, vowproto.vulkan_name },
                    0,
                ) catch unreachable;
                switch (linux.access(.cwd, path, .{})) {
                    .SUCCESS => break :library dlopen(path, rtld_now) orelse
                        break :blk .{ .err = .init(.{
                            .dlopen_vulkan = dlerrorText(),
                        }) },
                    .NOENT, .NOTDIR => {},
                    else => |e| break :blk .{ .err = .init(.{ .access_vulkan_candidate = .{
                        .dir = @intCast(index),
                        .errno = @backingInt(e),
                    } }) },
                }
            }
            break :blk .{ .err = .init(.{ .dlopen_vulkan = search_error }) };
        };
        const get_instance_proc_addr: vk.PfnGetInstanceProcAddr = @ptrCast(
            dlsym(library, "vkGetInstanceProcAddr") orelse break :blk .{ .err = .init(.{
                .dlsym_get_instance_proc_addr = dlerrorText(),
            }) },
        );
        const vkb: vk.BaseWrapper = .load(get_instance_proc_addr);
        var instance: vk.Instance = undefined;
        const result = vkb.dispatch.vkCreateInstance.?(&.{
            .p_application_info = &.{
                .p_application_name = config.application_name,
                .application_version = config.application_version,
                .p_engine_name = "vow",
                .engine_version = 0,
                .api_version = @bitCast(vk.API_VERSION_1_3),
            },
        }, null, &instance);
        if (result != .success) break :blk .{ .err = .init(.{ .vkCreateInstance = result }) };
        state.load_state = .{ .vulkan_loaded = .{
            .vki = .load(instance, get_instance_proc_addr),
            .instance = instance,
        } };
        break :blk .success;
    };
    writeReply(writer, vowproto.LoadVulkanReply, &reply);
    flush(writer);
}

fn allocDeviceList(state: *State, writer: *linux.FdWriter) void {
    const vulkan = switch (state.load_state) {
        .init => exitApiMisuse("allocDeviceList before Vulkan is loaded", .{}),
        .vulkan_loaded => |*vulkan| vulkan,
        .device_loaded => |*loaded| &loaded.vulkan,
    };
    if (state.device_list != null)
        exitApiMisuse("allocDeviceList when a device list is already allocated", .{});
    const instance: vk.InstanceProxy = .init(vulkan.instance, &vulkan.vki);
    state.device_list = .{
        .arena = .init(std.heap.page_allocator),
        .physical_devices = &.{},
        .checks = &.{},
        .families = &.{},
    };
    const list = &state.device_list.?;
    const arena = list.arena.allocator();
    const reply: vowproto.AllocDeviceListReply = blk: {
        const physical_devices = while (true) {
            var count: u32 = undefined;
            const count_result = vulkan.vki.dispatch.vkEnumeratePhysicalDevices.?(
                vulkan.instance,
                &count,
                null,
            );
            if (count_result != .success) break :blk .{ .err = .init(.{
                .vkEnumeratePhysicalDevices = count_result,
            }) };
            const buffer = arena.alloc(vk.PhysicalDevice, count) catch
                break :blk .{ .err = .init(.{ .alloc = .device_list }) };
            switch (vulkan.vki.dispatch.vkEnumeratePhysicalDevices.?(
                vulkan.instance,
                &count,
                buffer.ptr,
            )) {
                .success => break buffer[0..count],
                // a device came between the two calls
                .incomplete => {},
                else => |result| break :blk .{ .err = .init(.{
                    .vkEnumeratePhysicalDevices = result,
                }) },
            }
        };
        // one block of each for every device, as big as the most any has
        var family_count_max: u32 = 0;
        var extension_count_max: u32 = 0;
        for (physical_devices) |physical_device| {
            var family_count: u32 = undefined;
            instance.getPhysicalDeviceQueueFamilyProperties(
                physical_device,
                &family_count,
                null,
            );
            family_count_max = @max(family_count_max, family_count);
            var extension_count: u32 = undefined;
            const result = vulkan.vki.dispatch.vkEnumerateDeviceExtensionProperties.?(
                physical_device,
                null,
                &extension_count,
                null,
            );
            if (result != .success) break :blk .{ .err = .init(.{
                .vkEnumerateDeviceExtensionProperties = result,
            }) };
            extension_count_max = @max(extension_count_max, extension_count);
        }
        const families = arena.alloc(vk.QueueFamilyProperties, family_count_max) catch
            break :blk .{ .err = .init(.{ .alloc = .device_list }) };
        const extensions = arena.alloc(vk.ExtensionProperties, extension_count_max) catch
            break :blk .{ .err = .init(.{ .alloc = .device_list }) };
        const checks = arena.alloc(State.DeviceList.Check, physical_devices.len) catch
            break :blk .{ .err = .init(.{ .alloc = .device_list }) };
        for (physical_devices, checks) |physical_device, *device_check| {
            device_check.* = check: {
                const properties = instance.getPhysicalDeviceProperties(physical_device);
                if (properties.api_version < @as(u32, @bitCast(vk.API_VERSION_1_3))) {
                    break :check .{ .missing = .vulkan_1_3, .dma_buf = false };
                }
                if (graphicsQueueFamily(instance, physical_device, families) == null) {
                    break :check .{ .missing = .graphics_queue, .dma_buf = false };
                }
                var vulkan_12_features: vk.PhysicalDeviceVulkan12Features = .{};
                var features: vk.PhysicalDeviceFeatures2 = .{
                    .p_next = &vulkan_12_features,
                    .features = .{},
                };
                instance.getPhysicalDeviceFeatures2(physical_device, &features);
                if (vulkan_12_features.runtime_descriptor_array != .true) {
                    break :check .{ .missing = .runtime_descriptor_array, .dma_buf = false };
                }
                var extension_count: u32 = @intCast(extensions.len);
                const result = vulkan.vki.dispatch.vkEnumerateDeviceExtensionProperties.?(
                    physical_device,
                    null,
                    &extension_count,
                    extensions.ptr,
                );
                // the first call sized the array for this device's extensions,
                // so incomplete is an error too
                if (result != .success) break :blk .{ .err = .init(.{
                    .vkEnumerateDeviceExtensionProperties = result,
                }) };
                const listed = extensions[0..extension_count];
                if (vowproto.buffer_memory_size != 0) {
                    const host = vk.device_extensions.ext_external_memory_host.name;
                    if (!hasExtension(listed, host)) {
                        break :check .{ .missing = .external_memory_host, .dma_buf = false };
                    }
                    var host_properties: vk.PhysicalDeviceExternalMemoryHostPropertiesEXT = .{
                        .min_imported_host_pointer_alignment = undefined,
                    };
                    var properties2: vk.PhysicalDeviceProperties2 = .{
                        .p_next = &host_properties,
                        .properties = undefined,
                    };
                    instance.getPhysicalDeviceProperties2(physical_device, &properties2);
                    if (host_properties.min_imported_host_pointer_alignment >
                        vowproto.host_import_alignment)
                    {
                        break :check .{ .missing = .host_import_alignment, .dma_buf = false };
                    }
                }
                const dma_buf = for (dma_buf_extensions) |name| {
                    if (!hasExtension(listed, name)) break false;
                } else true;
                break :check .{ .missing = .nothing, .dma_buf = dma_buf };
            };
        }
        list.physical_devices = physical_devices;
        list.checks = checks;
        list.families = families;
        break :blk .{ .success = @intCast(physical_devices.len) };
    };
    writeReply(writer, vowproto.AllocDeviceListReply, &reply);
    switch (reply) {
        .success => for (list.physical_devices, list.checks) |physical_device, check| {
            const properties = instance.getPhysicalDeviceProperties(physical_device);
            const device: vowproto.Device = .{
                .name = properties.device_name,
                .type = @fromBackingInt(@intCast(@backingInt(properties.device_type))),
                .vendor_id = properties.vendor_id,
                .device_id = properties.device_id,
                .api_version = properties.api_version,
                .missing = check.missing,
                .flags = .{ .dma_buf = check.dma_buf },
            };
            write(writer, std.mem.asBytes(&device));
        },
        .err => {
            list.arena.deinit();
            state.device_list = null;
        },
    }
    flush(writer);
}

fn hasExtension(extensions: []const vk.ExtensionProperties, name: [*:0]const u8) bool {
    for (extensions) |extension| {
        const extension_name = std.mem.sliceTo(&extension.extension_name, 0);
        if (std.mem.eql(u8, extension_name, std.mem.span(name))) return true;
    }
    return false;
}

fn deallocDeviceList(state: *State) void {
    const list = if (state.device_list) |*list| list else {
        exitApiMisuse("deallocDeviceList when no device list is allocated", .{});
    };
    list.arena.deinit();
    state.device_list = null;
}

fn createDevice(
    state: *State,
    writer: *linux.FdWriter,
    reader: *linux.FdReader,
    create: vowproto.Request.CreateDevice,
) void {
    const vulkan = switch (state.load_state) {
        .init => exitApiMisuse("createDevice before Vulkan is loaded", .{}),
        .vulkan_loaded => |*vulkan| vulkan,
        .device_loaded => exitApiMisuse(
            "createDevice when a device already exists",
            .{},
        ),
    };
    const list = if (state.device_list) |*list| list else {
        exitApiMisuse("createDevice when no device list is allocated", .{});
    };
    if (create.index >= list.physical_devices.len) exitApiMisuse(
        "createDevice of device {d} of {d}",
        .{ create.index, list.physical_devices.len },
    );
    const physical_device = list.physical_devices[create.index];
    const instance: vk.InstanceProxy = .init(vulkan.instance, &vulkan.vki);
    const properties = instance.getPhysicalDeviceProperties(physical_device);
    const name = std.mem.sliceTo(&properties.device_name, 0);
    const check = list.checks[create.index];
    if (check.missing != .nothing) exitApiMisuse(
        "createDevice of {s}, which is missing {t}",
        .{ name, check.missing },
    );
    const queue_family = graphicsQueueFamily(instance, physical_device, list.families).?;
    const reply: vowproto.CreateDeviceReply = blk: {
        const driver_count = if (check.dma_buf) count: {
            var driver_list: vk.DrmFormatModifierPropertiesListEXT = .{};
            var driver_properties: vk.FormatProperties2 = .{
                .p_next = &driver_list,
                .format_properties = undefined,
            };
            instance.getPhysicalDeviceFormatProperties2(
                physical_device,
                .b8g8r8a8_unorm,
                &driver_properties,
            );
            break :count driver_list.drm_format_modifier_count;
        } else 0;
        const compositor_count: usize = create.modifier_count;
        var dmabuf_modifiers = std.heap.page_allocator.alloc(
            u64,
            compositor_count + driver_count *
                @divExact(@sizeOf(vk.DrmFormatModifierPropertiesEXT), @sizeOf(u64)),
        ) catch {
            reader.interface.discardAll(
                compositor_count * @sizeOf(u64),
            ) catch |e| panicMidRequestReadError(reader, e);
            break :blk .{ .err = .init(.{ .alloc = .dmabuf_modifiers }) };
        };
        var dmabuf_modifiers_owned = true;
        defer if (dmabuf_modifiers_owned) std.heap.page_allocator.free(dmabuf_modifiers);
        const shared_count = shared: {
            const compositor_modifiers = dmabuf_modifiers[0..compositor_count];
            const driver_modifiers: []vk.DrmFormatModifierPropertiesEXT =
                @ptrCast(dmabuf_modifiers[compositor_count..]);
            // TODO: this blocks sop until the app has sent the whole list;
            // consider a pending create_device that fills it across polls
            reader.interface.readSliceAll(
                std.mem.sliceAsBytes(compositor_modifiers),
            ) catch |e| panicMidRequestReadError(reader, e);
            if (!check.dma_buf) {
                if (compositor_count != 0) log.info(
                    "{s} can't export dma-bufs, so the compositor's {d} modifiers aren't used",
                    .{ name, compositor_count },
                );
                break :shared 0;
            }
            var driver_list: vk.DrmFormatModifierPropertiesListEXT = .{
                .drm_format_modifier_count = driver_count,
                .p_drm_format_modifier_properties = driver_modifiers.ptr,
            };
            var driver_properties: vk.FormatProperties2 = .{
                .p_next = &driver_list,
                .format_properties = undefined,
            };
            instance.getPhysicalDeviceFormatProperties2(
                physical_device,
                .b8g8r8a8_unorm,
                &driver_properties,
            );
            const listed = driver_modifiers[0..driver_list.drm_format_modifier_count];
            break :shared switch (state.display) {
                .wayland => keepDriverModifiers(compositor_modifiers, listed),
                // the X server takes modifiers per window, which
                // windowModifiers asks for
                .x11 => |*connection| if (connection.dri3_opcode == null)
                    0
                else
                    keepWindowImageModifiers(dmabuf_modifiers, listed),
                .headless => 0,
            };
        };
        dmabuf_modifiers = std.heap.page_allocator.realloc(
            dmabuf_modifiers,
            shared_count,
        ) catch break :blk .{ .err = .init(.realloc_dmabuf_modifiers) };
        const priority: f32 = 1;
        // every Vulkan 1.3 device has dynamic_rendering
        var vulkan_12_features: vk.PhysicalDeviceVulkan12Features = .{
            // for the shaders' bindless texture and sampler arrays
            .runtime_descriptor_array = .true,
            // for shaders to read the app's buffers, which every Vulkan 1.3
            // device can
            .buffer_device_address = .true,
            // for a test's hooks, and every Vulkan 1.3 device has it
            .timeline_semaphore = if (test_hooks.enabled) .true else .false,
        };
        const vulkan_13_features: vk.PhysicalDeviceVulkan13Features = .{
            .p_next = &vulkan_12_features,
            .dynamic_rendering = .true,
        };
        // so the main loop can wait for frames
        const sync_files = sync_files: {
            var semaphore_properties: vk.ExternalSemaphoreProperties = .{
                .export_from_imported_handle_types = .{},
                .compatible_handle_types = .{},
            };
            instance.getPhysicalDeviceExternalSemaphoreProperties(
                physical_device,
                &.{ .handle_type = .{ .sync_fd = true } },
                &semaphore_properties,
            );
            break :sync_files semaphore_properties.external_semaphore_features.exportable;
        };
        if (!sync_files) log.info(
            "{s} can't export semaphores as sync files: sop waits for each frame it submits",
            .{name},
        );
        var extensions: [dma_buf_extensions.len + 2][*:0]const u8 = undefined;
        var extension_count: u32 = 0;
        if (vowproto.buffer_memory_size != 0) {
            extensions[extension_count] = vk.device_extensions.ext_external_memory_host.name;
            extension_count += 1;
        }
        if (check.dma_buf) for (dma_buf_extensions) |extension| {
            extensions[extension_count] = extension;
            extension_count += 1;
        };
        if (sync_files) {
            extensions[extension_count] = vk.device_extensions.khr_external_semaphore_fd.name;
            extension_count += 1;
        }
        var handle: vk.Device = undefined;
        const result = vulkan.vki.dispatch.vkCreateDevice.?(physical_device, &.{
            .p_next = &vulkan_13_features,
            .queue_create_info_count = 1,
            .p_queue_create_infos = &.{.{
                .queue_family_index = queue_family,
                .queue_count = 1,
                .p_queue_priorities = @ptrCast(&priority),
            }},
            .enabled_extension_count = extension_count,
            .pp_enabled_extension_names = &extensions,
        }, null, &handle);
        if (result != .success) break :blk .{ .err = .init(.{ .vkCreateDevice = result }) };
        const vkd: vk.DeviceWrapper = .load(handle, vulkan.vki.dispatch.vkGetDeviceProcAddr.?);
        const loaded_vulkan = vulkan.*;
        const device: State.Device = .{
            .vkd = vkd,
            .handle = handle,
            .physical_device = physical_device,
            .queue_family = queue_family,
            .queue = vk.DeviceProxy.init(handle, &vkd).getDeviceQueue(queue_family, 0),
            .dmabuf_modifiers = dmabuf_modifiers,
            .sync_files = sync_files,
        };
        const resources = resources: {
            var message: vowproto.ErrorMessage = undefined;
            break :resources Resources.init(
                &loaded_vulkan,
                &device,
                &state.shared.buffer_memory,
                &message,
            ) catch {
                vk.DeviceProxy.init(handle, &vkd).destroyDevice(null);
                break :blk .{ .err = .init(message) };
            };
        };
        dmabuf_modifiers_owned = false;
        state.load_state = .{ .device_loaded = .{
            .vulkan = loaded_vulkan,
            .device = device,
            .resources = resources,
        } };
        log.info("using {s}", .{name});
        break :blk .{ .success = .{
            .dmabuf = dmabuf_modifiers.len != 0,
            .buffer_address = resources.buffer_address,
        } };
    };
    writeReply(writer, vowproto.CreateDeviceReply, &reply);
    flush(writer);
}

fn destroyDevice(state: *State) void {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => exitApiMisuse("destroyDevice when there's no device", .{}),
        .device_loaded => |loaded| loaded,
    };
    for (state.windows, 0..) |window, index| if (window != null) exitApiMisuse(
        "destroyDevice while window {d}, which renders with it, is attached",
        .{index},
    );
    for (state.images, 0..) |image, index| if (image != null) exitApiMisuse(
        "destroyDevice while image {d}, which renders with it, is created",
        .{index},
    );
    loaded.resources.deinit(&loaded.device);
    vk.DeviceProxy.init(loaded.device.handle, &loaded.device.vkd).destroyDevice(null);
    std.heap.page_allocator.free(loaded.device.dmabuf_modifiers);
    state.load_state = .{ .vulkan_loaded = loaded.vulkan };
}

fn attachWindow(state: *State, writer: *linux.FdWriter, window: vowproto.Request.Window) void {
    if (window.index >= state.windows.len) errExit(
        "the app sent window {d}, but vow_config has {d}",
        .{ window.index, state.windows.len },
    );
    if (state.windows[window.index] != null) {
        exitApiMisuse("attachWindow of window {d} when it's attached", .{window.index});
    }
    if (state.display == .headless) {
        exitApiMisuse("attachWindow of window {d} with no display", .{window.index});
    }
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => exitApiMisuse(
            "attachWindow of window {d} before createDevice",
            .{window.index},
        ),
        .device_loaded => |*loaded| loaded,
    };
    const reply: vowproto.AttachWindowReply = blk: {
        var message: vowproto.ErrorMessage = undefined;
        const renderer = Renderer.init(
            loaded,
            window.width,
            window.height,
            windowModifiers(state, writer, loaded, window),
            loaded.device.sync_files,
            &message,
        ) catch break :blk .{ .err = .init(message) };
        const presenter: @FieldType(State.Window, "presenter") = switch (state.display) {
            .x11 => |*connection| .{ .x11 = connection.attachWindow(
                window,
                &renderer,
                loaded,
                &message,
            ) catch {
                renderer.deinit(loaded);
                break :blk .{ .err = .init(message) };
            } },
            // exited above
            .headless => unreachable,
            .wayland => .{ .wayland = .{
                .frames = if (renderer.target == .readback)
                    mapWaylandFrames(window, &message) catch {
                        renderer.deinit(loaded);
                        break :blk .{ .err = .init(message) };
                    }
                else
                    null,
            } },
        };
        state.windows[window.index] = .{
            .attached = window,
            .presenter = presenter,
            .renderer = renderer,
        };
        log.info("attached window {d} at {d}x{d}, presenting through {s}", .{
            window.index,
            window.width,
            window.height,
            switch (renderer.target) {
                .dmabuf => "dma-bufs",
                .readback => switch (presenter) {
                    .x11 => "MIT-SHM",
                    .wayland => "wl_shm",
                },
            },
        });
        break :blk .{ .success = switch (renderer.target) {
            .dmabuf => .dmabuf,
            .readback => .shm,
        } };
    };
    writeReply(writer, vowproto.AttachWindowReply, &reply);
    flush(writer);
}

fn detachWindow(state: *State, index: u32) void {
    if (index >= state.windows.len) errExit(
        "the app sent window {d}, but vow_config has {d}",
        .{ index, state.windows.len },
    );
    const window = if (state.windows[index]) |*window| window else {
        exitApiMisuse("detachWindow of window {d} when it isn't attached", .{index});
    };
    const loaded = switch (state.load_state) {
        // attachWindow needs a device, and destroyDevice can't happen while
        // a window is attached
        .init, .vulkan_loaded => unreachable,
        .device_loaded => |*loaded| loaded,
    };
    switch (window.presenter) {
        inline else => |*presenter| if (presenter.frame_pending) exitApiMisuse(
            "detachWindow of window {d} while its frame is in flight",
            .{index},
        ),
    }
    if (window.gpu_frame != null) exitApiMisuse(
        "detachWindow of window {d} while its frame is in flight",
        .{index},
    );
    freeRenderer(loaded, window);
    switch (window.presenter) {
        .x11 => |*presenter| state.display.x11.detachWindow(presenter, window.attached),
        .wayland => |*presenter| if (presenter.frames) |frames| linux.munmap(frames),
    }
    state.windows[index] = null;
    log.info("detached window {d}", .{index});
}

/// Frees the window's renderer, if it has one.
fn freeRenderer(loaded: *const State.Loaded, window: *State.Window) void {
    const renderer = if (window.renderer) |*renderer| renderer else return;
    deinitRenderer(
        loaded,
        renderer,
        window.frame_failed,
        .{ .window = vowproto.idAt(config.WindowId, window.attached.index) },
    );
    window.renderer = null;
}

/// After a failed frame the renderer's work can still be running, so the
/// device goes idle first.
fn deinitRenderer(
    loaded: *const State.Loaded,
    renderer: *const Renderer,
    frame_failed: bool,
    owner: FrameOwner,
) void {
    if (frame_failed) {
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        switch (device.wrapper.dispatch.vkDeviceWaitIdle.?(device.handle)) {
            .success => {},
            // its work went with it
            .error_device_lost => {},
            else => |result| errExit(
                "vkDeviceWaitIdle after {f}'s failed frame failed with {f}",
                .{ owner, vowproto.fmtVkResult(result) },
            ),
        }
    }
    renderer.deinit(loaded);
}

/// The window or image whose frames a renderer draws.
const FrameOwner = union(enum) {
    window: config.WindowId,
    image: config.ImageId,

    pub fn format(owner: FrameOwner, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (owner) {
            .window => |id| try writer.print("window {t}", .{id}),
            .image => |id| try writer.print("image {t}", .{id}),
        }
    }
};

/// The modifiers the window's images can have, none without dma-bufs. On
/// Wayland the device's, which the compositor takes. On X11 those of the
/// device's the X server takes for the window, which this moves to the
/// front of the device's.
fn windowModifiers(
    state: *State,
    writer: *linux.FdWriter,
    loaded: *State.Loaded,
    window: vowproto.Request.Window,
) []const u64 {
    const modifiers = loaded.device.dmabuf_modifiers;
    return switch (state.display) {
        .wayland, .headless => modifiers,
        .x11 => |*connection| if (connection.dri3_opcode == null or modifiers.len == 0)
            &.{}
        else
            modifiers[0..keepX11WindowModifiers(state, writer, modifiers, window)],
    };
}

/// Asks the X server for the modifiers it takes for the window, and moves
/// those of modifiers to its front. Returns how many there are.
fn keepX11WindowModifiers(
    state: *State,
    writer: *linux.FdWriter,
    modifiers: []u64,
    window: vowproto.Request.Window,
) usize {
    const connection = &state.display.x11;
    x11.dri3.getSupportedModifiers(
        &connection.sink,
        connection.dri3_opcode.?,
        @fromBackingInt(window.handle),
        connection.depth.byte(),
        32,
    ) catch connection.writeFailed();
    connection.writer.interface.flush() catch connection.writeFailed();
    const sequence = connection.sink.sequence;
    const reply = while (true) switch (connection.readMessage()) {
        .idle_notify => |idle| pixmapIdle(state, writer, idle.pixmap, idle.serial),
        .reply => |reply| break reply,
    };
    if (reply.sequence != sequence) errExit(
        "the X server sent a reply to request {d}, not to GetSupportedModifiers {d}",
        .{ reply.sequence, sequence },
    );
    const lists, _ = connection.source.readReplyHeader(reply, .dri3_GetSupportedModifiers) catch |e|
        connection.readFailed(e);
    const server_count = @as(u35, lists.window_modifier_count) + lists.screen_modifier_count;
    connection.source.requireReplyExact(server_count * 8) catch |e| connection.readFailed(e);
    var count: usize = 0;
    // the window's, then the screen's
    for (0..server_count) |_| {
        const server_modifier = connection.source.takeReplyInt(u64) catch |e|
            connection.readFailed(e);
        const index = std.mem.indexOfScalar(u64, modifiers[count..], server_modifier) orelse
            continue;
        std.mem.swap(u64, &modifiers[count], &modifiers[count + index]);
        count += 1;
    }
    log.info("window {d}: the X server takes {d} of the device's {d} dma-buf modifiers", .{
        window.index,
        count,
        modifiers.len,
    });
    return count;
}

/// Wayland without dma-bufs: maps the window's memfd, which vow grew for its
/// frames at its size before the attach or resize.
fn mapWaylandFrames(
    window: vowproto.Request.Window,
    message: *vowproto.ErrorMessage,
) error{ErrorMessage}![]align(std.heap.page_size_min) u8 {
    const size = vowproto.frameSize(window.width, window.height) * vowproto.window_buffer_count;
    const memfd = vowproto.fds.window_base + @as(std.os.linux.fd_t, @intCast(window.index));
    return switch (linux.mmap(.shared_rw, memfd, size)) {
        .mapped => |mapped| mapped,
        .errno => |e| message.set(.{ .mmap_window_memfd = @backingInt(e) }),
    };
}

fn resizeWindow(state: *State, writer: *linux.FdWriter, resize: vowproto.Request.Resize) void {
    if (resize.index >= state.windows.len) errExit(
        "the app sent window {d}, but vow_config has {d}",
        .{ resize.index, state.windows.len },
    );
    const window = if (state.windows[resize.index]) |*window| window else {
        exitApiMisuse("resizeWindow of window {d} when it isn't attached", .{resize.index});
    };
    const loaded = switch (state.load_state) {
        // attachWindow needs a device, and destroyDevice can't happen while
        // a window is attached
        .init, .vulkan_loaded => unreachable,
        .device_loaded => |*loaded| loaded,
    };
    // the app waits for it to be shown
    if (window.gpu_frame != null) finishGpuFrame(state, writer, window, .{ .wait = true });
    window.attached.width = resize.width;
    window.attached.height = resize.height;
    // before the old renderer goes: on X11 an IdleNotify read meanwhile can
    // draw the window's pending frame
    const modifiers = windowModifiers(state, writer, loaded, window.attached);
    freeRenderer(loaded, window);
    switch (window.presenter) {
        .x11 => {},
        // the app sends buffers for the new size right after the reply, and
        // a frame left pending is drawn into them
        .wayland => |*presenter| {
            presenter.buffers_set = false;
            if (presenter.frames) |frames| {
                linux.munmap(frames);
                presenter.frames = null;
            }
        },
    }
    const reply: vowproto.ResizeWindowReply = blk: {
        var message: vowproto.ErrorMessage = undefined;
        const renderer = Renderer.init(
            loaded,
            resize.width,
            resize.height,
            modifiers,
            loaded.device.sync_files,
            &message,
        ) catch break :blk .{ .err = .init(message) };
        switch (window.presenter) {
            .x11 => |*presenter| state.display.x11.resizeWindow(
                presenter,
                window.attached,
                &renderer,
                loaded,
                &message,
            ) catch {
                renderer.deinit(loaded);
                break :blk .{ .err = .init(message) };
            },
            .wayland => |*presenter| if (renderer.target == .readback) {
                presenter.frames = mapWaylandFrames(window.attached, &message) catch {
                    renderer.deinit(loaded);
                    break :blk .{ .err = .init(message) };
                };
            },
        }
        window.renderer = renderer;
        window.frame_failed = false;
        log.info("resized window {d} to {d}x{d}", .{ resize.index, resize.width, resize.height });
        break :blk .success;
    };
    switch (reply) {
        .success => {},
        // a frame left pending has no renderer to draw it
        .err => switch (window.presenter) {
            inline else => |*presenter| presenter.frame_pending = false,
        },
    }
    writeReply(writer, vowproto.ResizeWindowReply, &reply);
    flush(writer);
}

fn windowBuffers(
    state: *State,
    writer: *linux.FdWriter,
    set: vowproto.Request.WindowBuffers,
) void {
    const window = waylandWindow(state, "windowBuffers", set.index);
    const presenter = &window.presenter.wayland;
    if (presenter.buffers_set) exitApiMisuse(
        "windowBuffers of window {d} when it has buffers for its size",
        .{set.index},
    );
    if (window.renderer == null) exitApiMisuse(
        "windowBuffers of window {d} after its resize failed",
        .{set.index},
    );
    presenter.buffers = set.buffers;
    const shared = vowproto.windowReleases(state.shared, set.index);
    for (&shared.released) |*released| released.store(true, .seq_cst);
    shared.release_wanted.store(false, .seq_cst);
    presenter.buffers_set = true;
    if (presenter.frame_pending) {
        presenter.frame_pending = false;
        drawFrame(state, writer, window);
    }
}

/// Wayland: the first of the window's buffers the compositor is done with.
fn releasedBuffer(state: *const State, index: u32) ?usize {
    for (&vowproto.windowReleases(state.shared, index).released, 0..) |*released, buffer| {
        if (released.load(.seq_cst)) return buffer;
    }
    return null;
}

/// Wayland: draws each frame left pending for a buffer, once the app
/// released one.
fn drawReleasedFrames(state: *State, writer: *linux.FdWriter) void {
    for (&state.windows) |*maybe_window| {
        const window = if (maybe_window.*) |*window| window else continue;
        const presenter = switch (window.presenter) {
            .x11 => continue,
            .wayland => |*presenter| presenter,
        };
        if (!presenter.frame_pending or !presenter.buffers_set or
            releasedBuffer(state, window.attached.index) == null) continue;
        presenter.frame_pending = false;
        drawFrame(state, writer, window);
    }
}

fn waylandWindow(state: *State, request: []const u8, index: u32) *State.Window {
    if (index >= state.windows.len) errExit(
        "the app sent window {d}, but vow_config has {d}",
        .{ index, state.windows.len },
    );
    const window = if (state.windows[index]) |*window| window else {
        exitApiMisuse("{s} of window {d} when it isn't attached", .{ request, index });
    };
    return switch (window.presenter) {
        .x11 => exitApiMisuse("{s} of window {d} on X11", .{ request, index }),
        .wayland => window,
    };
}

fn windowImages(state: *State, writer: *linux.FdWriter, index: u32) void {
    const window = waylandWindow(state, "windowImages", index);
    const renderer = if (window.renderer) |*renderer| renderer else exitApiMisuse(
        "windowImages of window {d} after its resize failed",
        .{index},
    );
    if (renderer.target != .dmabuf) exitApiMisuse(
        "windowImages of window {d}, which doesn't get dma-bufs",
        .{index},
    );
    const loaded = switch (state.load_state) {
        // attachWindow needs a device, and destroyDevice can't happen while
        // a window is attached
        .init, .vulkan_loaded => unreachable,
        .device_loaded => |*loaded| loaded,
    };
    var message: vowproto.ErrorMessage = undefined;
    const images, const fds = renderer.exportImages(loaded, &message) catch {
        writeReply(writer, vowproto.WindowImagesReply, &.{ .err = .init(message) });
        flush(writer);
        return;
    };
    defer for (fds) |fd| linux.close(.flush_unreachable, fd);
    var bytes: [1 + vowproto.window_images_reply_size]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&bytes);
    writeReplyTo(&fixed, vowproto.WindowImagesReply, &.{ .success = images }) catch unreachable;
    const reply = fixed.buffered();
    // the fds go with the reply's bytes, in a send of their own
    flush(writer);
    switch (linux.sendWithFds(
        vowproto.fds.socket,
        reply,
        &fds,
        std.os.linux.MSG.NOSIGNAL,
    )) {
        .size => |size| if (size != reply.len) errExit(
            "sent {d} of the {d} bytes of window images",
            .{ size, reply.len },
        ),
        .errno => |e| switch (e) {
            .PIPE, .CONNRESET => {
                log.warn("the app hung up before reading sop's reply", .{});
                exit(.success);
            },
            else => errExit("send of window images to the app failed, errno {d}", .{e}),
        },
    }
}

fn createImage(state: *State, writer: *linux.FdWriter, image: vowproto.Request.Image) void {
    if (image.index >= state.images.len) errExit(
        "the app sent image {d}, but vow_config has {d}",
        .{ image.index, state.images.len },
    );
    if (image.width == 0 or image.height == 0) exitApiMisuse(
        "createImage of image {d} at {d}x{d}, with no pixels",
        .{ image.index, image.width, image.height },
    );
    if (state.images[image.index] != null) {
        exitApiMisuse("createImage of image {d} when it's created", .{image.index});
    }
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => exitApiMisuse(
            "createImage of image {d} before createDevice",
            .{image.index},
        ),
        .device_loaded => |*loaded| loaded,
    };
    var message: vowproto.ErrorMessage = undefined;
    const reply: vowproto.CreateImageReply = if (Renderer.init(
        loaded,
        image.width,
        image.height,
        &.{},
        false,
        &message,
    )) |renderer| blk: {
        state.images[image.index] = .{ .renderer = renderer };
        log.info("created image {d} at {d}x{d}", .{ image.index, image.width, image.height });
        break :blk .success;
    } else |_| .{ .err = .init(message) };
    writeReply(writer, vowproto.CreateImageReply, &reply);
    flush(writer);
}

fn destroyImage(state: *State, index: u32) void {
    const image = createdImage(state, "destroyImage", index);
    const loaded = switch (state.load_state) {
        // createImage needs a device, and destroyDevice can't happen while an
        // image is created
        .init, .vulkan_loaded => unreachable,
        .device_loaded => |*loaded| loaded,
    };
    deinitRenderer(
        loaded,
        &image.renderer,
        image.failed,
        .{ .image = vowproto.idAt(config.ImageId, index) },
    );
    state.images[index] = null;
    log.info("destroyed image {d}", .{index});
}

/// Draws the image's frame and waits for it, then sends its pixels.
fn drawImage(state: *State, writer: *linux.FdWriter, index: u32) void {
    const image = createdImage(state, "drawImage", index);
    if (image.failed) exitApiMisuse(
        "drawImage of image {d} after its last draw failed, before it's created again",
        .{index},
    );
    const loaded = switch (state.load_state) {
        // createImage needs a device, and destroyDevice can't happen while an
        // image is created
        .init, .vulkan_loaded => unreachable,
        .device_loaded => |*loaded| loaded,
    };
    const id = vowproto.idAt(config.ImageId, index);
    const reply: vowproto.DrawImageReply = blk: {
        var message: vowproto.ErrorMessage = undefined;
        const rendered = switch (id) {
            inline else => |comptime_id| image.renderer.render(
                loaded,
                state.shared,
                .{ .image = comptime_id },
                null,
                &message,
            ),
        };
        // made without a semaphore, so it gives no sync file
        if (rendered catch break :blk .{ .err = .init(message) }) |_| unreachable;
        image.renderer.waitFrame(loaded, &message) catch break :blk .{ .err = .init(message) };
        break :blk .success;
    };
    writeReply(writer, vowproto.DrawImageReply, &reply);
    switch (reply) {
        .success => write(writer, image.renderer.target.readback.pixels),
        .err => image.failed = true,
    }
    flush(writer);
}

fn createdImage(state: *State, request: []const u8, index: u32) *State.Image {
    if (index >= state.images.len) errExit(
        "the app sent image {d}, but vow_config has {d}",
        .{ index, state.images.len },
    );
    return if (state.images[index]) |*image| image else {
        exitApiMisuse("{s} of image {d} when it isn't created", .{ request, index });
    };
}

/// Takes the frame of each window the app submitted one for since the
/// eventfd last woke sop.
fn takeFrames(state: *State, writer: *linux.FdWriter) void {
    for (&state.shared.submitted, 0..) |*submitted, index| {
        if (!submitted.swap(false, .acquire)) continue;
        takeFrame(state, writer, @intCast(index));
    }
}

fn takeFrame(state: *State, writer: *linux.FdWriter, index: u32) void {
    const window = if (state.windows[index]) |*window| window else {
        exitApiMisuse("a frame for window {d} when it isn't attached", .{index});
    };
    if (window.frame_failed) exitApiMisuse(
        "a frame for window {d} after its last one failed, before a resize",
        .{index},
    );
    if (window.renderer == null) exitApiMisuse(
        "a frame for window {d} after its resize failed",
        .{index},
    );
    if (window.gpu_frame != null) exitApiMisuse(
        "a frame for window {d} while its last one is in flight",
        .{index},
    );
    switch (window.presenter) {
        .x11 => |*presenter| {
            if (presenter.frame_pending) exitApiMisuse(
                "a frame for window {d} while its last one is in flight",
                .{index},
            );
            if (presenter.idlePixmap() == null) {
                // drawn once IdleNotify frees one
                presenter.frame_pending = true;
                return;
            }
        },
        .wayland => |*presenter| {
            if (presenter.frame_pending) exitApiMisuse(
                "a frame for window {d} while its last one is in flight",
                .{index},
            );
            if (!presenter.buffers_set) {
                // drawn once the app sends new ones
                presenter.frame_pending = true;
                return;
            }
            if (releasedBuffer(state, index) == null) {
                // seq_cst, with the app's store to released then swap of
                // release_wanted: either this load sees its release, or the
                // app sees release_wanted and wakes sop for drawReleasedFrames
                const shared = vowproto.windowReleases(state.shared, index);
                shared.release_wanted.store(true, .seq_cst);
                if (releasedBuffer(state, index) == null) {
                    presenter.frame_pending = true;
                    return;
                }
                shared.release_wanted.store(false, .seq_cst);
            }
        },
    }
    drawFrame(state, writer, window);
}

/// Draws and presents the window's frame, or sends the app a FrameFailed.
fn drawFrame(state: *State, writer: *linux.FdWriter, window: *State.Window) void {
    const loaded = switch (state.load_state) {
        // attachWindow needs a device, and destroyDevice can't happen while
        // a window is attached
        .init, .vulkan_loaded => unreachable,
        .device_loaded => |*loaded| loaded,
    };
    // takeFrame and the pending frame's callers check there's one
    const buffer: usize = switch (window.presenter) {
        .x11 => |*presenter| presenter.idlePixmap().?,
        .wayland => releasedBuffer(state, window.attached.index).?,
    };
    // a failed resize drops the frame left pending, and takeFrame refuses one
    const renderer = &window.renderer.?;
    var message: vowproto.ErrorMessage = undefined;
    const id = vowproto.idAt(config.WindowId, window.attached.index);
    const rendered = switch (id) {
        inline else => |comptime_id| renderer.render(
            loaded,
            state.shared,
            .{ .window = comptime_id },
            buffer,
            &message,
        ),
    };
    const sync_file = rendered catch return frameFailed(writer, window, &message);
    if (sync_file) |fd| {
        window.gpu_frame = .{ .sync_file = fd, .buffer = buffer };
    } else {
        finishFrame(state, writer, window, buffer);
    }
}

/// Finishes the window's frame on the GPU.
fn finishGpuFrame(
    state: *State,
    writer: *linux.FdWriter,
    window: *State.Window,
    comptime opt: struct {
        /// Waits for its sync file, which the main loop doesn't, since it
        /// calls once it's readable.
        wait: bool,
    },
) void {
    const gpu_frame = window.gpu_frame.?;
    if (opt.wait) {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu_frame.sync_file, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll of a frame's sync file failed, errno {d}", .{e}),
        }
        if (fds[0].revents != std.os.linux.POLL.IN) errExit(
            "poll gave a frame's sync file revents 0x{x}",
            .{fds[0].revents},
        );
    }
    linux.close(.flush_unreachable, gpu_frame.sync_file);
    window.gpu_frame = null;
    finishFrame(state, writer, window, gpu_frame.buffer);
}

/// Waits on the frame's fence, done with when its sync file is readable,
/// then presents it.
fn finishFrame(
    state: *State,
    writer: *linux.FdWriter,
    window: *State.Window,
    buffer: usize,
) void {
    const loaded = switch (state.load_state) {
        // attachWindow needs a device, and destroyDevice can't happen while
        // a window is attached
        .init, .vulkan_loaded => unreachable,
        .device_loaded => |*loaded| loaded,
    };
    var message: vowproto.ErrorMessage = undefined;
    window.renderer.?.waitFrame(loaded, &message) catch
        return frameFailed(writer, window, &message);
    state.shared.rendered[window.attached.index].store(true, .monotonic);
    presentFrame(state, window, buffer);
}

fn frameFailed(
    writer: *linux.FdWriter,
    window: *State.Window,
    message: *const vowproto.ErrorMessage,
) void {
    window.frame_failed = true;
    const failed: vowproto.FrameFailed = .{
        .window = window.attached.index,
        .err = .init(message.*),
    };
    failed.write(&writer.interface) catch writeFailed(writer);
    flush(writer);
}

/// Shows the frame the renderer is done with, drawn into buffer.
fn presentFrame(state: *State, window: *State.Window, buffer: usize) void {
    const renderer = &window.renderer.?;
    switch (window.presenter) {
        .x11 => |*presenter| {
            switch (renderer.target) {
                // the server did the last frame's PutImage before the app
                // was told that frame was shown and woke sop for this one
                .readback => |*readback| @memcpy(
                    presenter.shm.?[0..readback.pixels.len],
                    readback.pixels,
                ),
                // rendered into the pixmap's dma-buf
                .dmabuf => {},
            }
            state.display.x11.present(presenter, window.attached, buffer);
        },
        .wayland => |*presenter| {
            switch (renderer.target) {
                .readback => |*readback| @memcpy(
                    presenter.frames.?[buffer * readback.pixels.len ..][0..readback.pixels.len],
                    readback.pixels,
                ),
                // rendered into the buffer's dma-buf
                .dmabuf => {},
            }
            const shared = vowproto.windowReleases(state.shared, window.attached.index);
            shared.released[buffer].store(false, .seq_cst);
            state.display.wayland.present(window.attached, presenter.buffers[buffer]);
        },
    }
}

fn writeReply(writer: *linux.FdWriter, comptime Reply: type, reply: *const Reply) void {
    writeReplyTo(&writer.interface, Reply, reply) catch writeFailed(writer);
}

fn writeReplyTo(
    writer: *std.Io.Writer,
    comptime Reply: type,
    reply: *const Reply,
) error{WriteFailed}!void {
    try writer.writeByte(@backingInt(vowproto.Header.reply));
    try reply.write(writer);
}

/// Handles the X server's messages the reader has whole, each of which has
/// to be an IdleNotify. One cut short stays buffered, with its rest still in
/// the socket, so poll sees it.
fn takeBufferedIdleNotifies(state: *State, writer: *linux.FdWriter) void {
    const connection = &state.display.x11;
    const reader = &connection.reader.interface;
    while (x11.serverMsgSize(reader.buffered())) |size| {
        if (size > reader.buffer.len) errExit(
            "the X server sent a message of {d} bytes, more than sop's buffer of {d}",
            .{ size, reader.buffer.len },
        );
        if (reader.bufferedLen() < size) return;
        const idle = connection.readIdleNotify();
        pixmapIdle(state, writer, idle.pixmap, idle.serial);
    }
}

fn pixmapIdle(state: *State, writer: *linux.FdWriter, pixmap: x11.Pixmap, serial: u32) void {
    for (&state.windows) |*maybe_window| {
        const window = if (maybe_window.*) |*window| window else continue;
        const presenter = &window.presenter.x11;
        const index = std.mem.indexOfScalar(x11.Pixmap, &presenter.ids.pixmaps, pixmap) orelse
            continue;
        // from a present before a resize, into the pixmap that had this id
        if (serial != presenter.serials[index]) return;
        presenter.idle[index] = true;
        if (presenter.frame_pending) {
            presenter.frame_pending = false;
            drawFrame(state, writer, window);
        }
        return;
    }
    errExit("the X server sent IdleNotify for pixmap {d}, which isn't sop's", .{
        @backingInt(pixmap),
    });
}

fn colorBlendAttachment(blend: ?vowproto.types.Blend) vk.PipelineColorBlendAttachmentState {
    const b = blend orelse return .{
        .blend_enable = .false,
        .src_color_blend_factor = .one,
        .dst_color_blend_factor = .zero,
        .color_blend_op = .add,
        .src_alpha_blend_factor = .one,
        .dst_alpha_blend_factor = .zero,
        .alpha_blend_op = .add,
        .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
    };
    return .{
        .blend_enable = .true,
        .src_color_blend_factor = @field(vk.BlendFactor, @tagName(b.color.src)),
        .dst_color_blend_factor = @field(vk.BlendFactor, @tagName(b.color.dst)),
        .color_blend_op = @field(vk.BlendOp, @tagName(b.color.op)),
        .src_alpha_blend_factor = @field(vk.BlendFactor, @tagName(b.alpha.src)),
        .dst_alpha_blend_factor = @field(vk.BlendFactor, @tagName(b.alpha.dst)),
        .alpha_blend_op = @field(vk.BlendOp, @tagName(b.alpha.op)),
        .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
    };
}

/// The shaders' bindless arrays: textures at binding 0, samplers at 1.
const has_descriptors = vowproto.texture_configs.len + vowproto.sampler_configs.len != 0;
const push_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

/// The pipelines, textures and samplers in vow_config, made with the device.
const Resources = struct {
    pipeline_layouts: [vowproto.pipeline_configs.len]vk.PipelineLayout,
    pipelines: [vowproto.pipeline_configs.len]vk.Pipeline,
    textures: [vowproto.texture_configs.len]Texture,
    samplers: [vowproto.sampler_configs.len]vk.Sampler,
    descriptor_set_layout: vk.DescriptorSetLayout = .null,
    descriptor_pool: vk.DescriptorPool = .null,
    descriptor_set: vk.DescriptorSet = .null,
    /// The app's buffers, imported from the shared memory, which uploads
    /// copy from and shaders read by device address.
    buffer: vk.Buffer = .null,
    buffer_memory: vk.DeviceMemory = .null,
    /// buffer's, 0 with no buffers.
    buffer_address: u64 = 0,
    /// The textures' first layout change, which createDevice doesn't wait
    /// for: frames come after it on the queue.
    layout_pool: vk.CommandPool = .null,
    layout_fence: vk.Fence = .null,

    const Texture = struct {
        image: vk.Image,
        memory: vk.DeviceMemory,
        view: vk.ImageView,
        width: u16,
        height: u16,
        texel_size: u8,
        /// Of its pixels, packed at its width.
        size: usize,
    };

    /// On failure err says what failed, and nothing it made is left.
    fn init(
        vulkan: *const State.Vulkan,
        device: *const State.Device,
        buffer_memory: *[vowproto.buffer_memory_size]u8,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!Resources {
        const instance: vk.InstanceProxy = .init(vulkan.instance, &vulkan.vki);
        const dev: vk.DeviceProxy = .init(device.handle, &device.vkd);
        const memory_properties = instance.getPhysicalDeviceMemoryProperties(device.physical_device);
        var resources: Resources = .{
            .pipeline_layouts = @splat(.null),
            .pipelines = @splat(.null),
            .textures = @splat(.{
                .image = .null,
                .memory = .null,
                .view = .null,
                .width = 0,
                .height = 0,
                .texel_size = 0,
                .size = 0,
            }),
            .samplers = @splat(.null),
        };
        errdefer resources.deinit(device);

        if (has_descriptors) {
            const bindings = [_]vk.DescriptorSetLayoutBinding{ .{
                .binding = 0,
                .descriptor_type = .sampled_image,
                .descriptor_count = vowproto.texture_configs.len,
                .stage_flags = push_stages,
            }, .{
                .binding = 1,
                .descriptor_type = .sampler,
                .descriptor_count = vowproto.sampler_configs.len,
                .stage_flags = push_stages,
            } };
            switch (dev.wrapper.dispatch.vkCreateDescriptorSetLayout.?(dev.handle, &.{
                .binding_count = bindings.len,
                .p_bindings = &bindings,
            }, null, &resources.descriptor_set_layout)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkCreateDescriptorSetLayout = result,
                }),
            }
        }

        inline for (vowproto.pipeline_configs, 0..) |pipeline, index| {
            const push_size = @sizeOf(pipeline.Push);
            var layout: vk.PipelineLayout = undefined;
            switch (dev.wrapper.dispatch.vkCreatePipelineLayout.?(dev.handle, &.{
                .set_layout_count = if (has_descriptors) 1 else 0,
                .p_set_layouts = @ptrCast(&resources.descriptor_set_layout),
                .push_constant_range_count = if (push_size == 0) 0 else 1,
                .p_push_constant_ranges = &.{.{
                    .stage_flags = push_stages,
                    .offset = 0,
                    .size = push_size,
                }},
            }, null, &layout)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreatePipelineLayout = .{
                    .pipeline = index,
                    .result = result,
                } }),
            }
            resources.pipeline_layouts[index] = layout;
            const vertex_code = comptime spirvWords(pipeline.vertex_spirv);
            var vertex: vk.ShaderModule = undefined;
            switch (dev.wrapper.dispatch.vkCreateShaderModule.?(dev.handle, &.{
                .code_size = vertex_code.len * 4,
                .p_code = &vertex_code,
            }, null, &vertex)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateShaderModule = .{
                    .pipeline = index,
                    .stage = .vertex,
                    .result = result,
                } }),
            }
            defer dev.destroyShaderModule(vertex, null);
            const fragment_code = comptime spirvWords(pipeline.fragment_spirv);
            var fragment: vk.ShaderModule = undefined;
            switch (dev.wrapper.dispatch.vkCreateShaderModule.?(dev.handle, &.{
                .code_size = fragment_code.len * 4,
                .p_code = &fragment_code,
            }, null, &fragment)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateShaderModule = .{
                    .pipeline = index,
                    .stage = .fragment,
                    .result = result,
                } }),
            }
            defer dev.destroyShaderModule(fragment, null);
            const stages = [_]vk.PipelineShaderStageCreateInfo{
                .{ .stage = .{ .vertex = true }, .module = vertex, .p_name = "main" },
                .{ .stage = .{ .fragment = true }, .module = fragment, .p_name = "main" },
            };
            const dynamic_states = [_]vk.DynamicState{ .viewport, .scissor };
            const rendering: vk.PipelineRenderingCreateInfo = .{
                .view_mask = 0,
                .color_attachment_count = 1,
                .p_color_attachment_formats = &.{Renderer.format},
                .depth_attachment_format = .undefined,
                .stencil_attachment_format = .undefined,
            };
            switch (dev.wrapper.dispatch.vkCreateGraphicsPipelines.?(dev.handle, .null, 1, &.{.{
                .p_next = &rendering,
                .stage_count = stages.len,
                .p_stages = &stages,
                .p_vertex_input_state = &.{},
                .p_input_assembly_state = &.{
                    .topology = @field(vk.PrimitiveTopology, @tagName(pipeline.topology)),
                    .primitive_restart_enable = .false,
                },
                .p_viewport_state = &.{ .viewport_count = 1, .scissor_count = 1 },
                .p_rasterization_state = &.{
                    .depth_clamp_enable = .false,
                    .rasterizer_discard_enable = .false,
                    .polygon_mode = .fill,
                    .front_face = .counter_clockwise,
                    .depth_bias_enable = .false,
                    .depth_bias_constant_factor = 0,
                    .depth_bias_clamp = 0,
                    .depth_bias_slope_factor = 0,
                    .line_width = 1,
                },
                .p_multisample_state = &.{
                    .rasterization_samples = .{ .@"1" = true },
                    .sample_shading_enable = .false,
                    .min_sample_shading = 1,
                    .alpha_to_coverage_enable = .false,
                    .alpha_to_one_enable = .false,
                },
                .p_color_blend_state = &.{
                    .logic_op_enable = .false,
                    .logic_op = .copy,
                    .attachment_count = 1,
                    .p_attachments = &.{comptime colorBlendAttachment(pipeline.blend)},
                    .blend_constants = .{ 0, 0, 0, 0 },
                },
                .p_dynamic_state = &.{
                    .dynamic_state_count = dynamic_states.len,
                    .p_dynamic_states = &dynamic_states,
                },
                .layout = layout,
                .subpass = 0,
                .base_pipeline_index = -1,
            }}, null, resources.pipelines[index..][0..1])) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateGraphicsPipelines = .{
                    .pipeline = index,
                    .result = result,
                } }),
            }
        }

        inline for (vowproto.texture_configs, &resources.textures, 0..) |texture, *made, index| {
            const format: vk.Format = switch (texture.format) {
                .bgra8_unorm => .b8g8r8a8_unorm,
                .r8_unorm => .r8_unorm,
            };
            switch (dev.wrapper.dispatch.vkCreateImage.?(dev.handle, &.{
                .image_type = .@"2d",
                .format = format,
                .extent = .{ .width = texture.width, .height = texture.height, .depth = 1 },
                .mip_levels = 1,
                .array_layers = 1,
                .samples = .{ .@"1" = true },
                .tiling = .optimal,
                .usage = .{ .sampled = true, .transfer_dst = true },
                .sharing_mode = .exclusive,
                .initial_layout = .undefined,
            }, null, &made.image)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateImage = .{
                    .image = .{ .texture = index },
                    .result = result,
                } }),
            }
            const requirements = dev.getImageMemoryRequirements(made.image);
            switch (dev.wrapper.dispatch.vkAllocateMemory.?(dev.handle, &.{
                .allocation_size = requirements.size,
                .memory_type_index = memoryType(
                    &memory_properties,
                    requirements.memory_type_bits,
                    .{ .device_local = true },
                ) orelse return message.set(.{ .no_memory_type = .{ .texture = index } }),
            }, null, &made.memory)) {
                .success => {},
                else => |result| return message.set(.{ .vkAllocateMemory = .{
                    .memory = .{ .texture = index },
                    .result = result,
                } }),
            }
            switch (dev.wrapper.dispatch.vkBindImageMemory.?(
                dev.handle,
                made.image,
                made.memory,
                0,
            )) {
                .success => {},
                else => |result| return message.set(.{ .vkBindImageMemory = .{
                    .image = .{ .texture = index },
                    .result = result,
                } }),
            }
            switch (dev.wrapper.dispatch.vkCreateImageView.?(dev.handle, &.{
                .image = made.image,
                .view_type = .@"2d",
                .format = format,
                .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
                .subresource_range = color_range,
            }, null, &made.view)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateImageView = .{
                    .image = .{ .texture = index },
                    .result = result,
                } }),
            }
            made.width = texture.width;
            made.height = texture.height;
            made.texel_size = texture.format.texelSize();
            made.size = @as(usize, texture.width) * texture.height * made.texel_size;
        }

        inline for (vowproto.sampler_configs, &resources.samplers, 0..) |sampler, *made, index| {
            const filter: vk.Filter = switch (sampler.filter) {
                .nearest => .nearest,
                .linear => .linear,
            };
            switch (dev.wrapper.dispatch.vkCreateSampler.?(dev.handle, &.{
                .mag_filter = filter,
                .min_filter = filter,
                .mipmap_mode = .nearest,
                .address_mode_u = .clamp_to_edge,
                .address_mode_v = .clamp_to_edge,
                .address_mode_w = .clamp_to_edge,
                .mip_lod_bias = 0,
                .anisotropy_enable = .false,
                .max_anisotropy = 1,
                .compare_enable = .false,
                .compare_op = .always,
                .min_lod = 0,
                .max_lod = 0,
                .border_color = .float_transparent_black,
                .unnormalized_coordinates = .false,
            }, null, made)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateSampler = .{
                    .sampler = index,
                    .result = result,
                } }),
            }
        }

        if (has_descriptors) {
            var pool_sizes: [2]vk.DescriptorPoolSize = undefined;
            var pool_size_count: u32 = 0;
            for ([_]struct { vk.DescriptorType, u32 }{
                .{ .sampled_image, vowproto.texture_configs.len },
                .{ .sampler, vowproto.sampler_configs.len },
            }) |pool_size| if (pool_size[1] != 0) {
                pool_sizes[pool_size_count] = .{ .type = pool_size[0], .descriptor_count = pool_size[1] };
                pool_size_count += 1;
            };
            switch (dev.wrapper.dispatch.vkCreateDescriptorPool.?(dev.handle, &.{
                .max_sets = 1,
                .pool_size_count = pool_size_count,
                .p_pool_sizes = &pool_sizes,
            }, null, &resources.descriptor_pool)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkCreateDescriptorPool = result,
                }),
            }
            switch (dev.wrapper.dispatch.vkAllocateDescriptorSets.?(dev.handle, &.{
                .descriptor_pool = resources.descriptor_pool,
                .descriptor_set_count = 1,
                .p_set_layouts = @ptrCast(&resources.descriptor_set_layout),
            }, @ptrCast(&resources.descriptor_set))) {
                .success => {},
                else => |result| return message.set(.{
                    .vkAllocateDescriptorSets = result,
                }),
            }
            var image_infos: [vowproto.texture_configs.len]vk.DescriptorImageInfo = undefined;
            for (&image_infos, resources.textures) |*info, texture| info.* = .{
                .sampler = .null,
                .image_view = texture.view,
                .image_layout = .shader_read_only_optimal,
            };
            var sampler_infos: [vowproto.sampler_configs.len]vk.DescriptorImageInfo = undefined;
            for (&sampler_infos, resources.samplers) |*info, sampler| info.* = .{
                .sampler = sampler,
                .image_view = .null,
                .image_layout = .undefined,
            };
            var writes: [2]vk.WriteDescriptorSet = undefined;
            var write_count: usize = 0;
            if (image_infos.len != 0) {
                writes[write_count] = .{
                    .dst_set = resources.descriptor_set,
                    .dst_binding = 0,
                    .dst_array_element = 0,
                    .descriptor_count = image_infos.len,
                    .descriptor_type = .sampled_image,
                    .p_image_info = &image_infos,
                    .p_buffer_info = undefined,
                    .p_texel_buffer_view = undefined,
                };
                write_count += 1;
            }
            if (sampler_infos.len != 0) {
                writes[write_count] = .{
                    .dst_set = resources.descriptor_set,
                    .dst_binding = 1,
                    .dst_array_element = 0,
                    .descriptor_count = sampler_infos.len,
                    .descriptor_type = .sampler,
                    .p_image_info = &sampler_infos,
                    .p_buffer_info = undefined,
                    .p_texel_buffer_view = undefined,
                };
                write_count += 1;
            }
            dev.updateDescriptorSets(writes[0..write_count], null);
        }

        if (vowproto.buffer_memory_size != 0) {
            const handle_type: vk.ExternalMemoryHandleTypeFlags = .{ .host_allocation_ext = true };
            var host_properties: vk.MemoryHostPointerPropertiesEXT = .{
                .memory_type_bits = undefined,
            };
            switch (dev.wrapper.dispatch.vkGetMemoryHostPointerPropertiesEXT.?(
                dev.handle,
                handle_type,
                buffer_memory,
                &host_properties,
            )) {
                .success => {},
                else => |result| return message.set(.{
                    .vkGetMemoryHostPointerPropertiesEXT = result,
                }),
            }
            const external: vk.ExternalMemoryBufferCreateInfo = .{ .handle_types = handle_type };
            switch (dev.wrapper.dispatch.vkCreateBuffer.?(dev.handle, &.{
                .p_next = &external,
                .size = vowproto.buffer_memory_size,
                .usage = .{
                    .transfer_src = true,
                    .storage_buffer = true,
                    .shader_device_address = true,
                },
                .sharing_mode = .exclusive,
            }, null, &resources.buffer)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkCreateBuffer = .{
                        .buffer = .buffers,
                        .result = result,
                    },
                }),
            }
            const requirements = dev.getBufferMemoryRequirements(resources.buffer);
            if (requirements.size > vowproto.buffer_memory_size) {
                return message.set(.{ .buffer_memory_requirement = requirements.size });
            }
            const import: vk.ImportMemoryHostPointerInfoEXT = .{
                .handle_type = handle_type,
                .p_host_pointer = buffer_memory,
            };
            const flags: vk.MemoryAllocateFlagsInfo = .{
                .p_next = &import,
                .flags = .{ .device_address = true },
                .device_mask = 0,
            };
            switch (dev.wrapper.dispatch.vkAllocateMemory.?(dev.handle, &.{
                .p_next = &flags,
                .allocation_size = vowproto.buffer_memory_size,
                .memory_type_index = memoryType(
                    &memory_properties,
                    requirements.memory_type_bits & host_properties.memory_type_bits,
                    .{},
                ) orelse return message.set(.{ .no_memory_type = .buffers }),
            }, null, &resources.buffer_memory)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkAllocateMemory = .{
                        .memory = .buffers,
                        .result = result,
                    },
                }),
            }
            switch (dev.wrapper.dispatch.vkBindBufferMemory.?(
                dev.handle,
                resources.buffer,
                resources.buffer_memory,
                0,
            )) {
                .success => {},
                else => |result| return message.set(.{
                    .vkBindBufferMemory = .{
                        .buffer = .buffers,
                        .result = result,
                    },
                }),
            }
            resources.buffer_address = dev.getBufferDeviceAddress(&.{ .buffer = resources.buffer });
        }

        // so a texture the app samples before uploading to it is in the
        // layout the descriptor set says
        if (vowproto.texture_configs.len != 0) {
            var pool: vk.CommandPool = undefined;
            switch (dev.wrapper.dispatch.vkCreateCommandPool.?(dev.handle, &.{
                .flags = .{ .transient = true },
                .queue_family_index = device.queue_family,
            }, null, &pool)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkCreateCommandPool = .{
                        .work = .texture_layout,
                        .result = result,
                    },
                }),
            }
            errdefer dev.destroyCommandPool(pool, null);
            var command_buffer: vk.CommandBuffer = undefined;
            switch (dev.wrapper.dispatch.vkAllocateCommandBuffers.?(dev.handle, &.{
                .command_pool = pool,
                .level = .primary,
                .command_buffer_count = 1,
            }, @ptrCast(&command_buffer))) {
                .success => {},
                else => |result| return message.set(.{
                    .vkAllocateCommandBuffers = .{
                        .work = .texture_layout,
                        .result = result,
                    },
                }),
            }
            switch (dev.wrapper.dispatch.vkBeginCommandBuffer.?(command_buffer, &.{
                .flags = .{ .one_time_submit = true },
            })) {
                .success => {},
                else => |result| return message.set(.{
                    .vkBeginCommandBuffer = .{
                        .work = .texture_layout,
                        .result = result,
                    },
                }),
            }
            var barriers: [vowproto.texture_configs.len]vk.ImageMemoryBarrier = undefined;
            for (&barriers, resources.textures) |*barrier, texture| barrier.* = .{
                .src_access_mask = .{},
                .dst_access_mask = .{ .shader_read = true },
                .old_layout = .undefined,
                .new_layout = .shader_read_only_optimal,
                .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .image = texture.image,
                .subresource_range = color_range,
            };
            dev.cmdPipelineBarrier(
                command_buffer,
                .{ .top_of_pipe = true },
                .{ .fragment_shader = true },
                .{},
                null,
                null,
                &barriers,
            );
            switch (dev.wrapper.dispatch.vkEndCommandBuffer.?(command_buffer)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkEndCommandBuffer = .{
                        .work = .texture_layout,
                        .result = result,
                    },
                }),
            }
            var fence: vk.Fence = undefined;
            switch (dev.wrapper.dispatch.vkCreateFence.?(dev.handle, &.{}, null, &fence)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkCreateFence = .{
                        .work = .texture_layout,
                        .result = result,
                    },
                }),
            }
            errdefer dev.destroyFence(fence, null);
            switch (dev.wrapper.dispatch.vkQueueSubmit.?(device.queue, 1, &.{.{
                .command_buffer_count = 1,
                .p_command_buffers = @ptrCast(&command_buffer),
            }}, fence)) {
                .success => {},
                else => |result| return message.set(.{
                    .vkQueueSubmit = .{
                        .work = .texture_layout,
                        .result = result,
                    },
                }),
            }
            resources.layout_pool = pool;
            resources.layout_fence = fence;
        }
        return resources;
    }

    fn deinit(resources: *const Resources, device: *const State.Device) void {
        const dev: vk.DeviceProxy = .init(device.handle, &device.vkd);
        // done already once any frame is, since it's earlier on the queue
        if (resources.layout_fence != .null) switch (dev.wrapper.dispatch.vkWaitForFences.?(
            dev.handle,
            1,
            &.{resources.layout_fence},
            .true,
            std.math.maxInt(u64),
        )) {
            .success => {},
            // its work went with it
            .error_device_lost => {},
            else => |result| errExit(
                "vkWaitForFences for the textures' layout change failed with {f}",
                .{vowproto.fmtVkResult(result)},
            ),
        };
        dev.destroyFence(resources.layout_fence, null);
        dev.destroyCommandPool(resources.layout_pool, null);
        dev.destroyBuffer(resources.buffer, null);
        dev.freeMemory(resources.buffer_memory, null);
        dev.destroyDescriptorPool(resources.descriptor_pool, null);
        for (resources.samplers) |sampler| dev.destroySampler(sampler, null);
        for (resources.textures) |texture| {
            dev.destroyImageView(texture.view, null);
            dev.destroyImage(texture.image, null);
            dev.freeMemory(texture.memory, null);
        }
        for (resources.pipelines, resources.pipeline_layouts) |pipeline, layout| {
            dev.destroyPipeline(pipeline, null);
            dev.destroyPipelineLayout(layout, null);
        }
        dev.destroyDescriptorSetLayout(resources.descriptor_set_layout, null);
    }

    /// A pipeline's index in pipelines.
    fn pipelineIndex(comptime module_name: []const u8, comptime pipeline_name: []const u8) usize {
        var index: usize = 0;
        for (config.modules) |module| for (module.pipelines) |pipeline| {
            if (std.mem.eql(u8, module.name, module_name) and
                std.mem.eql(u8, pipeline.name, pipeline_name)) return index;
            index += 1;
        };
        unreachable;
    }

    /// A texture's index in textures.
    fn textureIndex(texture: vowproto.TextureId) usize {
        switch (texture) {
            inline else => |slot, module| switch (slot) {
                inline else => |s| return comptime vowproto.textureIndex(
                    @unionInit(vowproto.TextureId, @tagName(module), s),
                ),
            },
        }
    }

    fn bufferRange(buffer: vowproto.BufferId) struct { offset: usize, size: usize } {
        switch (buffer) {
            inline else => |slot, module| switch (slot) {
                inline else => |s| {
                    const id = @unionInit(vowproto.BufferId, @tagName(module), s);
                    return .{
                        .offset = comptime vowproto.bufferOffset(id),
                        .size = comptime vowproto.bufferSize(id),
                    };
                },
            },
        }
    }
};

const color_range: vk.ImageSubresourceRange = .{
    .aspect_mask = .{ .color = true },
    .base_mip_level = 0,
    .level_count = 1,
    .base_array_layer = 0,
    .layer_count = 1,
};

/// SPIR-V as the 32-bit words Vulkan takes, aligned.
fn spirvWords(comptime spirv: []const u8) [spirv.len / 4]u32 {
    if (spirv.len % 4 != 0) @compileError("SPIR-V whose size isn't a multiple of 4");
    var words: [spirv.len / 4]u32 = undefined;
    @memcpy(std.mem.asBytes(&words), spirv);
    return words;
}

/// Leaves the fence unsignaled again.
fn memoryType(
    properties: *const vk.PhysicalDeviceMemoryProperties,
    type_bits: u32,
    flags: vk.MemoryPropertyFlags,
) ?u32 {
    for (properties.memory_types[0..properties.memory_type_count], 0..) |memory_type, index| {
        if (type_bits & (@as(u32, 1) << @intCast(index)) != 0 and
            memory_type.property_flags.contains(flags)) return @intCast(index);
    }
    return null;
}

/// Renders a window's or an image's frames.
const Renderer = struct {
    width: u16,
    height: u16,
    target: union(enum) {
        /// Rendered into an image of its own, then copied into a buffer the
        /// CPU copies from.
        readback: Readback,
        /// Rendered straight into the dma-buf of the window buffer about to
        /// be committed.
        dmabuf: [vowproto.window_buffer_count]DmabufImage,
    },
    command_pool: vk.CommandPool,
    command_buffer: vk.CommandBuffer,
    fence: vk.Fence,
    /// Signaled with fence, for its sync file. Null without sync files.
    semaphore: vk.Semaphore,

    const Readback = struct {
        image: vk.Image,
        image_memory: vk.DeviceMemory,
        view: vk.ImageView,
        buffer: vk.Buffer,
        buffer_memory: vk.DeviceMemory,
        /// buffer_memory, mapped.
        pixels: []const u8,
        /// Whether image has a frame in it, in transfer_src_optimal, for a
        /// pass that doesn't clear to keep.
        drawn: bool = false,
    };

    const DmabufImage = struct {
        image: vk.Image,
        memory: vk.DeviceMemory,
        view: vk.ImageView,
        /// Whether it has a frame in it, in general, given to the compositor.
        drawn: bool = false,

        fn deinit(image: *const DmabufImage, device: vk.DeviceProxy) void {
            device.destroyImageView(image.view, null);
            device.destroyImage(image.image, null);
            device.freeMemory(image.memory, null);
        }
    };

    /// The bytes of X11's 32 bits per pixel images: blue, green, red, unused.
    const format: vk.Format = .b8g8r8a8_unorm;

    /// modifiers: those a window's images can have, from windowModifiers;
    /// without any, the frames are copied into memory the CPU reads.
    /// sync_file: whether render gives a sync file for each frame. On failure,
    /// message says what failed, and nothing it made is left.
    fn init(
        loaded: *const State.Loaded,
        width: u16,
        height: u16,
        modifiers: []const u64,
        sync_file: bool,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!Renderer {
        const instance: vk.InstanceProxy = .init(loaded.vulkan.instance, &loaded.vulkan.vki);
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        const memory_properties = instance.getPhysicalDeviceMemoryProperties(
            loaded.device.physical_device,
        );
        var command_pool: vk.CommandPool = undefined;
        switch (device.wrapper.dispatch.vkCreateCommandPool.?(device.handle, &.{
            .flags = .{ .reset_command_buffer = true },
            .queue_family_index = loaded.device.queue_family,
        }, null, &command_pool)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateCommandPool = .{
                    .work = .frames,
                    .result = result,
                },
            }),
        }
        errdefer device.destroyCommandPool(command_pool, null);
        var command_buffer: vk.CommandBuffer = undefined;
        switch (device.wrapper.dispatch.vkAllocateCommandBuffers.?(device.handle, &.{
            .command_pool = command_pool,
            .level = .primary,
            .command_buffer_count = 1,
        }, @ptrCast(&command_buffer))) {
            .success => {},
            else => |result| return message.set(.{
                .vkAllocateCommandBuffers = .{
                    .work = .frames,
                    .result = result,
                },
            }),
        }
        var fence: vk.Fence = undefined;
        switch (device.wrapper.dispatch.vkCreateFence.?(device.handle, &.{}, null, &fence)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateFence = .{
                    .work = .frames,
                    .result = result,
                },
            }),
        }
        errdefer device.destroyFence(fence, null);
        const export_semaphore: vk.ExportSemaphoreCreateInfo = .{
            .handle_types = .{ .sync_fd = true },
        };
        var semaphore: vk.Semaphore = .null;
        if (sync_file) switch (device.wrapper.dispatch.vkCreateSemaphore.?(
            device.handle,
            &.{ .p_next = &export_semaphore },
            null,
            &semaphore,
        )) {
            .success => {},
            else => |result| return message.set(.{ .vkCreateSemaphore = result }),
        };
        errdefer device.destroySemaphore(semaphore, null);
        return .{
            .width = width,
            .height = height,
            .target = if (modifiers.len != 0) .{ .dmabuf = blk: {
                var images: [vowproto.window_buffer_count]DmabufImage = undefined;
                for (&images, 0..) |*image, made| {
                    image.* = initDmabufImage(
                        device,
                        &memory_properties,
                        modifiers,
                        width,
                        height,
                        message,
                    ) catch |e| {
                        for (images[0..made]) |*made_image| made_image.deinit(device);
                        return e;
                    };
                }
                break :blk images;
            } } else .{
                .readback = try initReadback(device, &memory_properties, width, height, message),
            },
            .command_pool = command_pool,
            .command_buffer = command_buffer,
            .fence = fence,
            .semaphore = semaphore,
        };
    }

    fn initDmabufImage(
        device: vk.DeviceProxy,
        memory_properties: *const vk.PhysicalDeviceMemoryProperties,
        modifiers: []const u64,
        width: u16,
        height: u16,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!DmabufImage {
        const modifier_list: vk.ImageDrmFormatModifierListCreateInfoEXT = .{
            .drm_format_modifier_count = @intCast(modifiers.len),
            .p_drm_format_modifiers = modifiers.ptr,
        };
        const external: vk.ExternalMemoryImageCreateInfo = .{
            .p_next = &modifier_list,
            .handle_types = .{ .dma_buf_ext = true },
        };
        var image: vk.Image = undefined;
        switch (device.wrapper.dispatch.vkCreateImage.?(device.handle, &.{
            .p_next = &external,
            .image_type = .@"2d",
            .format = format,
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .mip_levels = 1,
            .array_layers = 1,
            .samples = .{ .@"1" = true },
            // the driver picks one of the modifiers
            .tiling = .drm_format_modifier_ext,
            .usage = .{ .color_attachment = true },
            .sharing_mode = .exclusive,
            .initial_layout = .undefined,
        }, null, &image)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateImage = .{
                    .image = .dmabuf,
                    .result = result,
                },
            }),
        }
        errdefer device.destroyImage(image, null);
        const requirements = device.getImageMemoryRequirements(image);
        const dedicated: vk.MemoryDedicatedAllocateInfo = .{ .image = image };
        const export_info: vk.ExportMemoryAllocateInfo = .{
            .p_next = &dedicated,
            .handle_types = .{ .dma_buf_ext = true },
        };
        var memory: vk.DeviceMemory = undefined;
        switch (device.wrapper.dispatch.vkAllocateMemory.?(device.handle, &.{
            .p_next = &export_info,
            .allocation_size = requirements.size,
            .memory_type_index = memoryType(
                memory_properties,
                requirements.memory_type_bits,
                .{ .device_local = true },
            ) orelse return message.set(.{ .no_memory_type = .dmabuf }),
        }, null, &memory)) {
            .success => {},
            else => |result| return message.set(.{
                .vkAllocateMemory = .{
                    .memory = .dmabuf,
                    .result = result,
                },
            }),
        }
        errdefer device.freeMemory(memory, null);
        switch (device.wrapper.dispatch.vkBindImageMemory.?(device.handle, image, memory, 0)) {
            .success => {},
            else => |result| return message.set(.{
                .vkBindImageMemory = .{
                    .image = .dmabuf,
                    .result = result,
                },
            }),
        }
        var view: vk.ImageView = undefined;
        switch (createView(device, image, &view)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateImageView = .{
                    .image = .dmabuf,
                    .result = result,
                },
            }),
        }
        return .{ .image = image, .memory = memory, .view = view };
    }

    fn createView(
        device: vk.DeviceProxy,
        image: vk.Image,
        view: *vk.ImageView,
    ) vk.Result {
        return device.wrapper.dispatch.vkCreateImageView.?(device.handle, &.{
            .image = image,
            .view_type = .@"2d",
            .format = format,
            .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
            .subresource_range = color_range,
        }, null, view);
    }

    fn initReadback(
        device: vk.DeviceProxy,
        memory_properties: *const vk.PhysicalDeviceMemoryProperties,
        width: u16,
        height: u16,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!Readback {
        var image: vk.Image = undefined;
        switch (device.wrapper.dispatch.vkCreateImage.?(device.handle, &.{
            .image_type = .@"2d",
            .format = format,
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .mip_levels = 1,
            .array_layers = 1,
            .samples = .{ .@"1" = true },
            .tiling = .optimal,
            .usage = .{ .color_attachment = true, .transfer_src = true },
            .sharing_mode = .exclusive,
            .initial_layout = .undefined,
        }, null, &image)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateImage = .{
                    .image = .frame,
                    .result = result,
                },
            }),
        }
        errdefer device.destroyImage(image, null);
        const image_requirements = device.getImageMemoryRequirements(image);
        var image_memory: vk.DeviceMemory = undefined;
        switch (device.wrapper.dispatch.vkAllocateMemory.?(device.handle, &.{
            .allocation_size = image_requirements.size,
            .memory_type_index = memoryType(
                memory_properties,
                image_requirements.memory_type_bits,
                .{ .device_local = true },
            ) orelse return message.set(.{ .no_memory_type = .frame_image }),
        }, null, &image_memory)) {
            .success => {},
            else => |result| return message.set(.{
                .vkAllocateMemory = .{
                    .memory = .frame_image,
                    .result = result,
                },
            }),
        }
        errdefer device.freeMemory(image_memory, null);
        switch (device.wrapper.dispatch.vkBindImageMemory.?(
            device.handle,
            image,
            image_memory,
            0,
        )) {
            .success => {},
            else => |result| return message.set(.{
                .vkBindImageMemory = .{
                    .image = .frame,
                    .result = result,
                },
            }),
        }
        var view: vk.ImageView = undefined;
        switch (createView(device, image, &view)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateImageView = .{
                    .image = .frame,
                    .result = result,
                },
            }),
        }
        errdefer device.destroyImageView(view, null);

        const size = @as(u64, width) * height * 4;
        var buffer: vk.Buffer = undefined;
        switch (device.wrapper.dispatch.vkCreateBuffer.?(device.handle, &.{
            .size = size,
            .usage = .{ .transfer_dst = true },
            .sharing_mode = .exclusive,
        }, null, &buffer)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateBuffer = .{
                    .buffer = .frame,
                    .result = result,
                },
            }),
        }
        errdefer device.destroyBuffer(buffer, null);
        const buffer_requirements = device.getBufferMemoryRequirements(buffer);
        var buffer_memory: vk.DeviceMemory = undefined;
        switch (device.wrapper.dispatch.vkAllocateMemory.?(device.handle, &.{
            .allocation_size = buffer_requirements.size,
            // the CPU reads every frame, which is slow from uncached memory
            .memory_type_index = memoryType(
                memory_properties,
                buffer_requirements.memory_type_bits,
                .{ .host_visible = true, .host_coherent = true, .host_cached = true },
            ) orelse memoryType(
                memory_properties,
                buffer_requirements.memory_type_bits,
                .{ .host_visible = true, .host_coherent = true },
            ) orelse return message.set(.{ .no_memory_type = .frame_buffer }),
        }, null, &buffer_memory)) {
            .success => {},
            else => |result| return message.set(.{
                .vkAllocateMemory = .{
                    .memory = .frame_buffer,
                    .result = result,
                },
            }),
        }
        errdefer device.freeMemory(buffer_memory, null);
        switch (device.wrapper.dispatch.vkBindBufferMemory.?(
            device.handle,
            buffer,
            buffer_memory,
            0,
        )) {
            .success => {},
            else => |result| return message.set(.{
                .vkBindBufferMemory = .{
                    .buffer = .frame,
                    .result = result,
                },
            }),
        }
        var mapped: ?*anyopaque = undefined;
        switch (device.wrapper.dispatch.vkMapMemory.?(
            device.handle,
            buffer_memory,
            0,
            vk.WHOLE_SIZE,
            .{},
            &mapped,
        )) {
            .success => {},
            else => |result| return message.set(.{
                .vkMapMemory = .{
                    .buffer = .frame,
                    .result = result,
                },
            }),
        }
        const pixels: [*]const u8 = @ptrCast(mapped orelse
            std.debug.panic("vkMapMemory gave null", .{}));
        return .{
            .image = image,
            .image_memory = image_memory,
            .view = view,
            .buffer = buffer,
            .buffer_memory = buffer_memory,
            .pixels = pixels[0..size],
        };
    }

    fn deinit(renderer: *const Renderer, loaded: *const State.Loaded) void {
        // every frame's fence is waited on, so the GPU is done with all of
        // these, and the compositor keeps a dma-buf's memory alive through
        // its own fd
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        device.destroySemaphore(renderer.semaphore, null);
        device.destroyFence(renderer.fence, null);
        device.destroyCommandPool(renderer.command_pool, null);
        switch (renderer.target) {
            .readback => |*readback| {
                device.destroyBuffer(readback.buffer, null);
                device.freeMemory(readback.buffer_memory, null);
                device.destroyImageView(readback.view, null);
                device.destroyImage(readback.image, null);
                device.freeMemory(readback.image_memory, null);
            },
            .dmabuf => |*images| for (images) |*image| image.deinit(device),
        }
    }

    /// The dma-bufs' fds, new ones the caller closes, and how to read them.
    /// On failure none are open.
    fn exportImages(
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!struct {
        vowproto.WindowImages,
        [vowproto.window_buffer_count]std.os.linux.fd_t,
    } {
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        var images: vowproto.WindowImages = undefined;
        var fds: [vowproto.window_buffer_count]std.os.linux.fd_t = undefined;
        var fds_open: usize = 0;
        errdefer for (fds[0..fds_open]) |fd| linux.close(.flush_unreachable, fd);
        for (&renderer.target.dmabuf, 0..) |*image, index| {
            switch (device.wrapper.dispatch.vkGetMemoryFdKHR.?(device.handle, &.{
                .memory = image.memory,
                .handle_type = .{ .dma_buf_ext = true },
            }, &fds[index])) {
                .success => {},
                else => |result| return message.set(.{
                    .vkGetMemoryFdKHR = result,
                }),
            }
            fds_open += 1;
            var properties: vk.ImageDrmFormatModifierPropertiesEXT = .{ .drm_format_modifier = 0 };
            switch (device.wrapper.dispatch.vkGetImageDrmFormatModifierPropertiesEXT.?(
                device.handle,
                image.image,
                &properties,
            )) {
                .success => {},
                else => |result| return message.set(.{
                    .vkGetImageDrmFormatModifierPropertiesEXT = result,
                }),
            }
            const layout = device.getImageSubresourceLayout(image.image, &.{
                .aspect_mask = .{ .memory_plane_0_ext = true },
                .mip_level = 0,
                .array_layer = 0,
            });
            images.modifiers[index] = properties.drm_format_modifier;
            images.offsets[index] = @intCast(layout.offset);
            images.strides[index] = @intCast(layout.row_pitch);
        }
        return .{ images, fds };
    }

    /// Records and submits the owner's frame in shared, whose fence waitFrame
    /// waits on. With a semaphore, returns a sync file that's readable once
    /// the work is done, or null when it's done already.
    fn render(
        renderer: *Renderer,
        loaded: *const State.Loaded,
        shared: *const vowproto.Shared,
        comptime owner: FrameOwner,
        /// For a dmabuf target, which window buffer's image the frame goes in.
        window_buffer: ?usize,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!?std.os.linux.fd_t {
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        const resources = &loaded.resources;
        const frame = switch (owner) {
            .window => |id| &@field(shared.frames, @tagName(id)),
            .image => |id| &@field(shared.image_frames, @tagName(id)),
        };
        const command_buffer = renderer.command_buffer;
        switch (device.wrapper.dispatch.vkBeginCommandBuffer.?(
            command_buffer,
            &.{ .flags = .{ .one_time_submit = true } },
        )) {
            .success => {},
            else => |result| return message.set(.{ .vkBeginCommandBuffer = .{
                .work = .frames,
                .result = result,
            } }),
        }

        if (frame.uploads.len != 0) {
            if (frame.upload_count > frame.uploads.len) exitApiMisuse(
                "a frame for {f} with {d} uploads, but vow_config allows {d}",
                .{ owner, frame.upload_count, frame.uploads.len },
            );
            for (frame.uploads[0..frame.upload_count]) |upload| {
                const texture = &resources.textures[Resources.textureIndex(upload.texture)];
                const buffer = Resources.bufferRange(upload.buffer);
                if (upload.offset % texture.texel_size != 0 or upload.offset > buffer.size or
                    buffer.size - upload.offset < texture.size)
                {
                    exitApiMisuse(
                        "upload of {d} bytes of {d} byte texels at {d} in a {d} byte buffer",
                        .{ texture.size, texture.texel_size, upload.offset, buffer.size },
                    );
                }
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .fragment_shader = true },
                    .{ .transfer = true },
                    .{},
                    null,
                    null,
                    &.{.{
                        .src_access_mask = .{ .shader_read = true },
                        .dst_access_mask = .{ .transfer_write = true },
                        .old_layout = .shader_read_only_optimal,
                        .new_layout = .transfer_dst_optimal,
                        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .image = texture.image,
                        .subresource_range = color_range,
                    }},
                );
                device.cmdCopyBufferToImage(
                    command_buffer,
                    resources.buffer,
                    texture.image,
                    .transfer_dst_optimal,
                    &.{.{
                        .buffer_offset = buffer.offset + upload.offset,
                        .buffer_row_length = 0,
                        .buffer_image_height = 0,
                        .image_subresource = .{
                            .aspect_mask = .{ .color = true },
                            .mip_level = 0,
                            .base_array_layer = 0,
                            .layer_count = 1,
                        },
                        .image_offset = .{ .x = 0, .y = 0, .z = 0 },
                        .image_extent = .{
                            .width = texture.width,
                            .height = texture.height,
                            .depth = 1,
                        },
                    }},
                );
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .transfer = true },
                    .{ .fragment_shader = true },
                    .{},
                    null,
                    null,
                    &.{.{
                        .src_access_mask = .{ .transfer_write = true },
                        .dst_access_mask = .{ .shader_read = true },
                        .old_layout = .transfer_dst_optimal,
                        .new_layout = .shader_read_only_optimal,
                        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .image = texture.image,
                        .subresource_range = color_range,
                    }},
                );
            }
        }

        const color: struct { image: vk.Image, view: vk.ImageView, drawn: *bool } =
            switch (renderer.target) {
                .readback => |*readback| .{
                    .image = readback.image,
                    .view = readback.view,
                    .drawn = &readback.drawn,
                },
                .dmabuf => |*images| .{
                    .image = images[window_buffer.?].image,
                    .view = images[window_buffer.?].view,
                    .drawn = &images[window_buffer.?].drawn,
                },
            };
        // a dma-buf is taken back from the compositor, which released the
        // buffer
        const from_compositor = renderer.target == .dmabuf and color.drawn.*;
        device.cmdPipelineBarrier(
            command_buffer,
            switch (renderer.target) {
                .readback => .{ .transfer = true },
                .dmabuf => .{ .top_of_pipe = true },
            },
            .{ .color_attachment_output = true },
            .{},
            null,
            null,
            &.{.{
                .src_access_mask = .{},
                .dst_access_mask = .{ .color_attachment_read = true, .color_attachment_write = true },
                .old_layout = if (!color.drawn.*) .undefined else switch (renderer.target) {
                    .readback => .transfer_src_optimal,
                    .dmabuf => .general,
                },
                .new_layout = .color_attachment_optimal,
                .src_queue_family_index = if (from_compositor)
                    vk.QUEUE_FAMILY_FOREIGN_EXT
                else
                    vk.QUEUE_FAMILY_IGNORED,
                .dst_queue_family_index = if (from_compositor)
                    loaded.device.queue_family
                else
                    vk.QUEUE_FAMILY_IGNORED,
                .image = color.image,
                .subresource_range = color_range,
            }},
        );
        if (frame.pass_count > frame.passes.len) exitApiMisuse(
            "a frame for {f} with {d} passes, but vow_config allows {d}",
            .{ owner, frame.pass_count, frame.passes.len },
        );
        const area: vk.Rect2D = .{
            .offset = .{ .x = 0, .y = 0 },
            .extent = .{ .width = renderer.width, .height = renderer.height },
        };
        for (frame.passes[0..frame.pass_count]) |*pass| {
            device.cmdBeginRendering(command_buffer, &.{
                .render_area = area,
                .layer_count = 1,
                .view_mask = 0,
                .color_attachment_count = 1,
                .p_color_attachments = &.{.{
                    .image_view = color.view,
                    .image_layout = .color_attachment_optimal,
                    .resolve_mode = .{},
                    .resolve_image_layout = .undefined,
                    .load_op = if (pass.clear == null) .load else .clear,
                    .store_op = .store,
                    .clear_value = .{ .color = .{ .float_32 = pass.clear orelse .{ 0, 0, 0, 0 } } },
                }},
            });
            device.cmdSetViewport(command_buffer, 0, &.{.{
                .x = 0,
                .y = 0,
                .width = @floatFromInt(renderer.width),
                .height = @floatFromInt(renderer.height),
                .min_depth = 0,
                .max_depth = 1,
            }});
            if (pass.draws.len != 0) {
                if (pass.draw_count > pass.draws.len) exitApiMisuse(
                    "a pass in {f}'s frame with {d} draws, but vow_config allows {d}",
                    .{ owner, pass.draw_count, pass.draws.len },
                );
                for (pass.draws[0..pass.draw_count]) |*draw| {
                    recordDraw(device, command_buffer, resources, area, draw);
                }
            }
            device.cmdEndRendering(command_buffer);
        }

        switch (renderer.target) {
            .readback => |*readback| {
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .color_attachment_output = true },
                    .{ .transfer = true },
                    .{},
                    null,
                    null,
                    &.{.{
                        .src_access_mask = .{ .color_attachment_write = true },
                        .dst_access_mask = .{ .transfer_read = true },
                        .old_layout = .color_attachment_optimal,
                        .new_layout = .transfer_src_optimal,
                        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .image = readback.image,
                        .subresource_range = color_range,
                    }},
                );
                device.cmdCopyImageToBuffer(
                    command_buffer,
                    readback.image,
                    .transfer_src_optimal,
                    readback.buffer,
                    &.{.{
                        .buffer_offset = 0,
                        .buffer_row_length = 0,
                        .buffer_image_height = 0,
                        .image_subresource = .{
                            .aspect_mask = .{ .color = true },
                            .mip_level = 0,
                            .base_array_layer = 0,
                            .layer_count = 1,
                        },
                        .image_offset = .{ .x = 0, .y = 0, .z = 0 },
                        .image_extent = .{
                            .width = renderer.width,
                            .height = renderer.height,
                            .depth = 1,
                        },
                    }},
                );
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .transfer = true },
                    .{ .host = true },
                    .{},
                    null,
                    &.{.{
                        .src_access_mask = .{ .transfer_write = true },
                        .dst_access_mask = .{ .host_read = true },
                        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                        .buffer = readback.buffer,
                        .offset = 0,
                        .size = vk.WHOLE_SIZE,
                    }},
                    null,
                );
            },
            // given to the compositor, which reads it once the buffer is
            // committed
            .dmabuf => device.cmdPipelineBarrier(
                command_buffer,
                .{ .color_attachment_output = true },
                .{ .bottom_of_pipe = true },
                .{},
                null,
                null,
                &.{.{
                    .src_access_mask = .{ .color_attachment_write = true },
                    .dst_access_mask = .{},
                    .old_layout = .color_attachment_optimal,
                    .new_layout = .general,
                    .src_queue_family_index = loaded.device.queue_family,
                    .dst_queue_family_index = vk.QUEUE_FAMILY_FOREIGN_EXT,
                    .image = color.image,
                    .subresource_range = color_range,
                }},
            ),
        }
        switch (device.wrapper.dispatch.vkEndCommandBuffer.?(command_buffer)) {
            .success => {},
            else => |result| return message.set(.{ .vkEndCommandBuffer = .{
                .work = .frames,
                .result = result,
            } }),
        }
        if (test_hooks.enabled and owner == .window) {
            if (test_hooks.onSubmitFrame(
                device,
                loaded.device.queue,
                command_buffer,
                renderer.fence,
            )) return null;
        }
        const sync_file = renderer.semaphore != .null;
        switch (device.wrapper.dispatch.vkQueueSubmit.?(loaded.device.queue, 1, &.{.{
            .command_buffer_count = 1,
            .p_command_buffers = @ptrCast(&command_buffer),
            .signal_semaphore_count = if (sync_file) 1 else 0,
            .p_signal_semaphores = @ptrCast(&renderer.semaphore),
        }}, renderer.fence)) {
            .success => {},
            else => |result| return message.set(.{ .vkQueueSubmit = .{
                .work = .frames,
                .result = result,
            } }),
        }
        color.drawn.* = true;
        if (!sync_file) return null;
        // which unsignals the semaphore for the next frame
        var fd: std.os.linux.fd_t = undefined;
        switch (device.wrapper.dispatch.vkGetSemaphoreFdKHR.?(device.handle, &.{
            .semaphore = renderer.semaphore,
            .handle_type = .{ .sync_fd = true },
        }, &fd)) {
            .success => {},
            else => |result| return message.set(.{
                .vkGetSemaphoreFdKHR = result,
            }),
        }
        // the work is done already
        if (fd == -1) return null;
        return fd;
    }

    /// Waits for the frame render submitted, and resets its fence.
    fn waitFrame(
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!void {
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        switch (device.wrapper.dispatch.vkWaitForFences.?(
            device.handle,
            1,
            &.{renderer.fence},
            .true,
            std.math.maxInt(u64),
        )) {
            .success => {},
            else => |result| return message.set(.{ .vkWaitForFences = .{
                .work = .frames,
                .result = result,
            } }),
        }
        switch (device.wrapper.dispatch.vkResetFences.?(device.handle, 1, &.{renderer.fence})) {
            .success => {},
            else => |result| return message.set(.{ .vkResetFences = result }),
        }
    }

    fn recordDraw(
        device: vk.DeviceProxy,
        command_buffer: vk.CommandBuffer,
        resources: *const Resources,
        /// The window's or image's.
        area: vk.Rect2D,
        draw: *const vowproto.Draw,
    ) void {
        switch (draw.*) {
            inline else => |*module_draw, module| switch (module_draw.*) {
                inline else => |*pipeline_draw, pipeline| {
                    device.cmdSetScissor(command_buffer, 0, &.{if (pipeline_draw.clip) |*clip| .{
                        .offset = .{ .x = clip.x, .y = clip.y },
                        .extent = .{ .width = clip.width, .height = clip.height },
                    } else area});
                    const index = comptime Resources.pipelineIndex(@tagName(module), @tagName(pipeline));
                    const layout = resources.pipeline_layouts[index];
                    device.cmdBindPipeline(command_buffer, .graphics, resources.pipelines[index]);
                    if (has_descriptors) device.cmdBindDescriptorSets(
                        command_buffer,
                        .graphics,
                        layout,
                        0,
                        &.{resources.descriptor_set},
                        null,
                    );
                    const push_size = @sizeOf(@TypeOf(pipeline_draw.push));
                    if (push_size != 0) device.cmdPushConstants(
                        command_buffer,
                        layout,
                        push_stages,
                        0,
                        push_size,
                        &pipeline_draw.push,
                    );
                    device.cmdDraw(
                        command_buffer,
                        pipeline_draw.vertex_count,
                        pipeline_draw.instance_count,
                        0,
                        0,
                    );
                },
            },
        }
    }
};

/// sop's half of the app's Wayland connection, which only the app reads.
/// sop's requests make no objects, since libwayland servers need a
/// client's new ids made in order and the app makes them all. wayland-zig
/// never splits a request across sends, and a unix stream socket queues a
/// send this small whole or not at all, even when Gpu.deinit kills sop in
/// it, so the app's messages and sop's can't land in the middle of each
/// other's.
const Wayland = struct {
    writer: linux.FdWriter,
    /// The compositor hung up, which the app sees too.
    closed: bool = false,

    fn present(wayland: *Wayland, window: vowproto.Request.Window, buffer: u32) void {
        if (wayland.closed) return;
        const writer = &wayland.writer.interface;
        const surface: wl.object = @fromBackingInt(window.handle);
        wl.surface.attach(writer, surface, @fromBackingInt(buffer), 0, 0) catch
            return wayland.writeFailed();
        wl.surface.damage(writer, surface, 0, 0, window.width, window.height) catch
            return wayland.writeFailed();
        wl.surface.commit(writer, surface) catch return wayland.writeFailed();
        writer.flush() catch return wayland.writeFailed();
    }

    fn writeFailed(wayland: *Wayland) void {
        switch (wayland.writer.errno) {
            .PIPE, .CONNRESET => wayland.closed = true,
            else => |e| errExit("send to the Wayland compositor failed, errno {d}", .{e}),
        }
    }
};

/// sop's own connection to the X server, which the app opened.
const X11 = struct {
    reader: linux.FdReader,
    writer: linux.FdWriter,
    sink: x11.RequestSink,
    source: x11.Source,
    ids: x11.IdRange,
    /// The windows'.
    depth: x11.Depth,
    shm_opcode: u8,
    shm_event_base: u8,
    present_opcode: u8,
    /// Null without DRI3 1.2, when windows show frames through MIT-SHM.
    dri3_opcode: ?u8,
    serial: u32 = 0,

    const Window = struct {
        ids: WindowIds,
        /// Without dma-bufs, the window's memfd, mapped, at least a frame's
        /// size. Null when its pixmaps are the renderer's dma-bufs.
        shm: ?[]align(std.heap.page_size_min) u8,
        /// Which of ids.segs shm is attached as.
        seg: u1 = 0,
        /// Whether the server is done with each pixmap.
        idle: [2]bool = @splat(true),
        /// The serial of each pixmap's last present.
        serials: [2]u32 = @splat(0),
        /// The app published a frame while neither pixmap was idle.
        frame_pending: bool = false,

        fn idlePixmap(window: *const Window) ?usize {
            return std.mem.indexOfScalar(bool, &window.idle, true);
        }
    };

    /// A window's ids, the same on every attach, from its index: what each
    /// names is freed by the detach, so the next attach can take it again.
    const WindowIds = struct {
        /// Two, since a resize that grows the memory attaches the new memory
        /// as one before it detaches the old.
        segs: [2]x11.shm.Seg,
        gc: x11.GraphicsContext,
        pixmaps: [2]x11.Pixmap,
        /// Its Present event context, for IdleNotify.
        present_event: u32,

        const count = 6;
    };

    fn windowIds(connection: *const X11, index: u32) WindowIds {
        const base = index * WindowIds.count;
        // main checks the last window's last id fits
        const resource = struct {
            fn at(ids: x11.IdRange, offset: u32) x11.Resource {
                return ids.add(@intCast(offset)).?;
            }
        }.at;
        return .{
            .segs = .{
                @fromBackingInt(@backingInt(resource(connection.ids, base))),
                @fromBackingInt(@backingInt(resource(connection.ids, base + 1))),
            },
            .gc = resource(connection.ids, base + 2).graphicsContext(),
            .pixmaps = .{
                resource(connection.ids, base + 3).pixmap(),
                resource(connection.ids, base + 4).pixmap(),
            },
            .present_event = @backingInt(resource(connection.ids, base + 5)),
        };
    }

    /// Makes the window's pixmaps: of the renderer's dma-bufs, or of its
    /// memfd.
    fn attachWindow(
        connection: *X11,
        window: vowproto.Request.Window,
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!Window {
        const ids = connection.windowIds(window.index);
        const shm = switch (renderer.target) {
            .dmabuf => shm: {
                const images, const fds = try renderer.exportImages(loaded, message);
                defer for (fds) |fd| linux.close(.flush_unreachable, fd);
                connection.pixmapsFromImages(ids.pixmaps, window, &images, &fds);
                break :shm null;
            },
            .readback => shm: {
                const shm = try connection.attachShm(window, ids.segs[0], message);
                connection.createPixmaps(ids.pixmaps, window);
                connection.sink.CreateGc(ids.gc, ids.pixmaps[0].drawable(), .{}) catch
                    connection.writeFailed();
                break :shm shm;
            },
        };
        x11.present.selectInput(
            &connection.sink,
            connection.present_opcode,
            ids.present_event,
            @fromBackingInt(window.handle),
            .{ .idle_notify = true },
        ) catch connection.writeFailed();
        return .{ .ids = ids, .shm = shm };
    }

    fn detachWindow(
        connection: *X11,
        window: *const Window,
        attached: vowproto.Request.Window,
    ) void {
        // an empty mask destroys the event context
        x11.present.selectInput(
            &connection.sink,
            connection.present_opcode,
            window.ids.present_event,
            @fromBackingInt(attached.handle),
            .{},
        ) catch connection.writeFailed();
        for (window.ids.pixmaps) |pixmap| connection.sink.FreePixmap(pixmap) catch
            connection.writeFailed();
        if (window.shm) |shm| connection.freeShm(window, shm);
    }

    /// Makes the window's pixmaps the new size, under the same ids, of the
    /// renderer made for it. On failure the window is as it was.
    fn resizeWindow(
        connection: *X11,
        window: *Window,
        resized: vowproto.Request.Window,
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!void {
        switch (renderer.target) {
            .dmabuf => {
                const images, const fds = try renderer.exportImages(loaded, message);
                defer for (fds) |fd| linux.close(.flush_unreachable, fd);
                if (window.shm) |shm| {
                    connection.freeShm(window, shm);
                    window.shm = null;
                }
                for (window.ids.pixmaps) |pixmap| connection.sink.FreePixmap(pixmap) catch
                    connection.writeFailed();
                connection.pixmapsFromImages(window.ids.pixmaps, resized, &images, &fds);
            },
            .readback => {
                if (window.shm) |old_shm| {
                    // The server can still read the memory for a PutImage it
                    // hasn't done yet, which shrinking the memfd would cut
                    // from under it, so it only grows. The new memory is
                    // attached first, as the other seg, so a failure leaves
                    // the old one.
                    if (frameSize(resized) > old_shm.len) {
                        const seg = 1 - window.seg;
                        const shm = try connection.attachShm(
                            resized,
                            window.ids.segs[seg],
                            message,
                        );
                        x11.shm.request.Detach(
                            &connection.sink,
                            connection.shm_opcode,
                            window.ids.segs[window.seg],
                        ) catch connection.writeFailed();
                        linux.munmap(old_shm);
                        window.shm = shm;
                        window.seg = seg;
                    }
                } else {
                    window.shm = try connection.attachShm(resized, window.ids.segs[0], message);
                    window.seg = 0;
                    connection.sink.CreateGc(
                        window.ids.gc,
                        window.ids.pixmaps[0].drawable(),
                        .{},
                    ) catch connection.writeFailed();
                }
                for (window.ids.pixmaps) |pixmap| connection.sink.FreePixmap(pixmap) catch
                    connection.writeFailed();
                connection.createPixmaps(window.ids.pixmaps, resized);
            },
        }
        window.idle = @splat(true);
    }

    /// Without dma-bufs, frees the graphics context and the memfd's seg and
    /// mapping, which PutImage uses.
    fn freeShm(
        connection: *X11,
        window: *const Window,
        shm: []align(std.heap.page_size_min) u8,
    ) void {
        connection.sink.FreeGc(window.ids.gc) catch connection.writeFailed();
        x11.shm.request.Detach(
            &connection.sink,
            connection.shm_opcode,
            window.ids.segs[window.seg],
        ) catch connection.writeFailed();
        linux.munmap(shm);
    }

    fn pixmapsFromImages(
        connection: *X11,
        pixmaps: [2]x11.Pixmap,
        window: vowproto.Request.Window,
        images: *const vowproto.WindowImages,
        fds: *const [vowproto.window_buffer_count]std.os.linux.fd_t,
    ) void {
        for (pixmaps, 0..) |pixmap, index| x11.dri3.pixmapFromBuffers(
            &connection.sink,
            vowproto.fds.display,
            connection.dri3_opcode.?,
            .{
                .pixmap = pixmap,
                .window = @fromBackingInt(window.handle),
                .width = window.width,
                .height = window.height,
                .planes = &.{.{
                    .fd = fds[index],
                    .stride = images.strides[index],
                    .offset = images.offsets[index],
                }},
                .depth = connection.depth.byte(),
                .bpp = 32,
                .modifier = images.modifiers[index],
            },
        ) catch |e| switch (e) {
            error.WriteFailed => connection.writeFailed(),
            else => errExit("DRI3 PixmapFromBuffers failed: {t}", .{e}),
        };
    }

    /// Sizes the window's memfd for a frame, maps it and attaches it as seg.
    fn attachShm(
        connection: *X11,
        window: vowproto.Request.Window,
        seg: x11.shm.Seg,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}![]align(std.heap.page_size_min) u8 {
        const memfd = vowproto.fds.window_base + @as(std.os.linux.fd_t, @intCast(window.index));
        const size = frameSize(window);
        const truncate_errno = linux.ftruncate(memfd, size);
        if (truncate_errno != .SUCCESS) {
            return message.set(.{ .ftruncate_window_memfd = .{
                .process = .sop,
                .size = size,
                .errno = @backingInt(truncate_errno),
            } });
        }
        const shm = switch (linux.mmap(.shared_rw, memfd, size)) {
            .mapped => |mapped| mapped,
            .errno => |e| return message.set(.{ .mmap_window_memfd = @backingInt(e) }),
        };
        x11.shm.request.AttachFd(
            &connection.sink,
            vowproto.fds.display,
            connection.shm_opcode,
            seg,
            memfd,
            true,
        ) catch |e| errExit("MIT-SHM AttachFd failed: {t}", .{e});
        return shm;
    }

    fn createPixmaps(connection: *X11, pixmaps: [2]x11.Pixmap, window: vowproto.Request.Window) void {
        const x11_window: x11.Window = @fromBackingInt(window.handle);
        for (pixmaps) |pixmap| connection.sink.CreatePixmap(
            pixmap,
            x11_window.resource().drawable(),
            .{ .depth = connection.depth, .width = window.width, .height = window.height },
        ) catch connection.writeFailed();
    }

    /// The app checks the X server's pixmaps of the window's depth have 32
    /// bits per pixel.
    fn frameSize(window: vowproto.Request.Window) u63 {
        return @as(u63, window.width) * window.height * 4;
    }

    /// Shows the frame in the idle pixmap at index: the renderer drew it into
    /// the pixmap's dma-buf, or copied it into the window's shared memory.
    fn present(
        connection: *X11,
        window: *Window,
        attached: vowproto.Request.Window,
        index: usize,
    ) void {
        const pixmap = window.ids.pixmaps[index];
        if (window.shm != null) x11.shm.request.PutImage(&connection.sink, connection.shm_opcode, .{
            .drawable = pixmap.drawable(),
            .gc_id = window.ids.gc,
            .total_width = attached.width,
            .total_height = attached.height,
            .src_width = attached.width,
            .src_height = attached.height,
            .dst_x = 0,
            .dst_y = 0,
            .depth = connection.depth,
            .format = .z_pixmap,
            .send_event = false,
            .seg = window.ids.segs[window.seg],
            .offset = 0,
        }) catch connection.writeFailed();
        connection.serial +%= 1;
        window.idle[index] = false;
        window.serials[index] = connection.serial;
        x11.present.presentPixmap(
            &connection.sink,
            connection.present_opcode,
            @fromBackingInt(attached.handle),
            pixmap,
            connection.serial,
            .{},
            0,
            0,
            0,
        ) catch connection.writeFailed();
        connection.writer.interface.flush() catch connection.writeFailed();
    }

    const Message = union(enum) {
        idle_notify: x11.stage3.present_IdleNotify,
        reply: x11.servermsg.Reply,
    };

    /// Reads the next message: a Present IdleNotify, or the reply to a
    /// request, whose rest the caller reads.
    fn readMessage(connection: *X11) Message {
        const kind = connection.source.readKind() catch |e| connection.readFailed(e);
        switch (kind) {
            .Error => {
                const err = connection.source.read2(.Error) catch |e| connection.readFailed(e);
                errExit("the X server sent error {f}", .{err});
            },
            .Reply => return .{
                .reply = connection.source.read2(.Reply) catch |e| connection.readFailed(e),
            },
            .GenericEvent => {
                const event = connection.source.read2(.GenericEvent) catch |e|
                    connection.readFailed(e);
                if (!event.isPresentIdleNotify(connection.present_opcode)) {
                    errExit("the X server sent unexpected generic event {}", .{event});
                }
                return .{ .idle_notify = connection.source.read3Full(.present_IdleNotify) catch |e|
                    connection.readFailed(e) };
            },
            else => errExit("the X server sent unexpected message {}", .{kind}),
        }
    }

    /// Reads the next message, which has to be a Present IdleNotify.
    fn readIdleNotify(connection: *X11) x11.stage3.present_IdleNotify {
        return switch (connection.readMessage()) {
            .idle_notify => |idle| idle,
            .reply => |reply| errExit(
                "the X server sent a reply to request {d}, which wants none",
                .{reply.sequence},
            ),
        };
    }

    fn writeFailed(connection: *const X11) noreturn {
        errExit("send to the X server failed, errno {d}", .{connection.writer.errno});
    }

    fn readFailed(connection: *const X11, e: error{ ReadFailed, EndOfStream, Protocol }) noreturn {
        switch (e) {
            error.EndOfStream => errExit("the X server closed sop's connection", .{}),
            error.ReadFailed => errExit(
                "read from the X server failed, errno {d}",
                .{connection.reader.errno},
            ),
            error.Protocol => errExit("the X server broke the protocol", .{}),
        }
    }
};

/// Of a path to libvulkan.so.1 in vulkan_search_dirs, with its terminator.
const vulkan_path_size_max = blk: {
    var dir_size_max: usize = 0;
    for (vowproto.vulkan_search_dirs) |dir| dir_size_max = @max(dir_size_max, dir.len);
    break :blk dir_size_max + "/".len + vowproto.vulkan_name.len + 1;
};

/// dlerror's text, which a failed dlopen or dlsym always sets.
fn dlerrorText() vowproto.Dlerror {
    const text = std.mem.span(dlerror() orelse
        errExit("dlopen or dlsym failed with no dlerror", .{}));
    var result: vowproto.Dlerror = .{ .buf = undefined, .len = @min(255, text.len) };
    @memcpy(result.buf[0..result.len], text[0..result.len]);
    return result;
}

fn write(writer: *linux.FdWriter, bytes: []const u8) void {
    writer.interface.writeAll(bytes) catch writeFailed(writer);
}

fn flush(writer: *linux.FdWriter) void {
    writer.interface.flush() catch writeFailed(writer);
}

fn writeFailed(writer: *const linux.FdWriter) noreturn {
    switch (writer.errno) {
        .PIPE, .CONNRESET => {
            log.warn("the app hung up before reading sop's reply", .{});
            exit(.success);
        },
        else => |e| errExit("send to the app failed, errno {d}", .{e}),
    }
}

/// Moves the compositor's modifiers the driver can render B8G8R8A8_UNORM
/// window images with, as dma-bufs of one plane, to the front, and returns
/// how many. It logs why each other one is dropped.
fn keepDriverModifiers(
    compositor_modifiers: []u64,
    driver_modifiers: []const vk.DrmFormatModifierPropertiesEXT,
) usize {
    var count: usize = 0;
    for (compositor_modifiers) |modifier| {
        const driver_modifier = for (driver_modifiers) |m| {
            if (m.drm_format_modifier == modifier) break m;
        } else {
            log.debug("dma-buf modifier 0x{x} dropped: the driver doesn't take it", .{modifier});
            continue;
        };
        if (!windowImageModifier(&driver_modifier)) continue;
        log.info(
            "dma-buf modifier 0x{x}: the driver and the compositor both take it",
            .{modifier},
        );
        compositor_modifiers[count] = modifier;
        count += 1;
    }
    return count;
}

/// X11: keeps those of the driver's modifiers it renders window images
/// with, in modifiers, where driver_modifiers can start. Returns how many.
fn keepWindowImageModifiers(
    modifiers: []u64,
    driver_modifiers: []const vk.DrmFormatModifierPropertiesEXT,
) usize {
    var count: usize = 0;
    for (driver_modifiers) |*driver_modifier| {
        if (!windowImageModifier(driver_modifier)) continue;
        log.info(
            "dma-buf modifier 0x{x}: the driver renders window images with it",
            .{driver_modifier.drm_format_modifier},
        );
        // count stays behind the driver modifier read, which is two u64s
        modifiers[count] = driver_modifier.drm_format_modifier;
        count += 1;
    }
    return count;
}

/// Whether the driver renders window images with the modifier: one plane,
/// and a color attachment.
// TODO: render into an image of its own and copy into a dma-buf of a
// modifier only the compositor takes, linear for one, for a GPU that can't
// render into it, such as NVIDIA's in a hybrid laptop
fn windowImageModifier(driver_modifier: *const vk.DrmFormatModifierPropertiesEXT) bool {
    const modifier = driver_modifier.drm_format_modifier;
    if (driver_modifier.drm_format_modifier_plane_count != 1) {
        log.debug("dma-buf modifier 0x{x} dropped: it has {d} planes", .{
            modifier,
            driver_modifier.drm_format_modifier_plane_count,
        });
        return false;
    }
    if (!driver_modifier.drm_format_modifier_tiling_features.color_attachment) {
        log.debug("dma-buf modifier 0x{x} dropped: the driver can't render to it", .{modifier});
        return false;
    }
    return true;
}

/// For exporting images as dma-bufs.
const dma_buf_extensions = [_][*:0]const u8{
    vk.device_extensions.khr_external_memory_fd.name,
    vk.device_extensions.ext_external_memory_dma_buf.name,
    vk.device_extensions.ext_image_drm_format_modifier.name,
    vk.device_extensions.ext_queue_family_foreign.name,
};

fn graphicsQueueFamily(
    instance: vk.InstanceProxy,
    physical_device: vk.PhysicalDevice,
    families: []vk.QueueFamilyProperties,
) ?u32 {
    var family_count: u32 = @intCast(families.len);
    instance.getPhysicalDeviceQueueFamilyProperties(physical_device, &family_count, families.ptr);
    for (families[0..family_count], 0..) |family, index| {
        if (family.queue_flags.graphics) return @intCast(index);
    }
    return null;
}

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buffer: [512]u8 = undefined;
    // TODO: also take the stderr lock in the memory shared with the app
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    // like std.log.defaultLog, it drops what stderr can't take
    std.log.defaultLogFileTerminal(level, scope, format, args, stderr) catch {};
}

fn panicFn(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (crashing) std.process.abort();
    crashing = true;
    // TODO: also take the stderr lock in the memory shared with the app
    const stderr = std.debug.lockStderr(&crash_buffer).terminal();
    // like Zig's handler, it prints what it can
    stderr.writer.print("panic: {s}\n", .{msg}) catch {};
    std.debug.writeCurrentStackTrace(
        .{ .first_address = first_trace_addr orelse @returnAddress() },
        stderr,
    ) catch {};
    std.debug.unlockStderr();
    std.process.abort();
}

/// Outside the stack, since a crash signal may be handled on a small one.
var crash_buffer: [512]u8 = undefined;
var crashing = false;

/// For bytes that follow a request, which the app sends with it.
fn panicMidRequestReadError(
    reader: *const linux.FdReader,
    e: error{ ReadFailed, EndOfStream },
) noreturn {
    switch (e) {
        error.EndOfStream => std.debug.panic("the app hung up mid request", .{}),
        error.ReadFailed => std.debug.panic(
            "read from the app failed, errno {d}",
            .{reader.errno},
        ),
    }
}

/// sop's stack trace wouldn't show the app's call, so only the message.
fn exitApiMisuse(comptime format: []const u8, args: anytype) noreturn {
    const Args = @TypeOf(args);
    const message: std.fmt.Alt(Args, struct {
        fn write(message_args: Args, writer: *std.Io.Writer) error{WriteFailed}!void {
            try writer.print(format, message_args);
        }
    }.write) = .{ .data = args };
    errExit("the app misused vow's API: {f}", .{message});
}

fn numberArg(comptime T: type, args: *std.process.Args.Iterator, name: []const u8) T {
    const arg = args.next() orelse errExit("missing the {s} on the command-line", .{name});
    return std.fmt.parseInt(T, arg, 10) catch
        errExit("invalid {s} on command-line '{s}'", .{ name, arg });
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    log.err(format, args);
    exit(.fail);
}

fn exit(status: enum(u8) { success = 0, fail = 1 }) noreturn {
    // TODO: once there are pipelines, check whether exiting without
    // vkDestroyInstance loses shader cache writes the driver queued
    // not std.process.exit: in a single threaded build it ends only this
    // thread, and the driver's threads would keep sop alive
    std.os.linux.exit_group(@backingInt(status));
}

// from the system's libc, which Gpu.init puts in place of libc_stub.zig
extern fn dlopen(path: ?[*:0]const u8, flags: c_int) ?*anyopaque;
extern fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn dlerror() ?[*:0]const u8;
const rtld_now = 2;

/// Marks sop's lines among the app's on a shared stderr.
const log = std.log.scoped(.sop);

const std = @import("std");
const linux = @import("linux");
const vk = @import("vulkan");
const vowproto = @import("vowproto");
const config = @import("vow_config");
const wl = @import("wl");
const x11 = @import("x11");
const test_hooks = @import("test_hooks");
