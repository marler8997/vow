//! GPU rendering for a static Linux app, through sop, a dynamically linked
//! process embedded in it.

pub const config = @import("vow_config");

const window_count = @typeInfo(config.WindowId).@"enum".field_names.len;
const image_count = @typeInfo(config.ImageId).@"enum".field_names.len;

pub const Draw = vowproto.Draw;
pub const Clip = vowproto.Clip;
pub const TextureId = vowproto.TextureId;
pub const SamplerId = vowproto.SamplerId;
pub const BufferId = vowproto.BufferId;
pub const textureIndex = vowproto.textureIndex;
pub const samplerIndex = vowproto.samplerIndex;
pub const Upload = vowproto.Upload;
pub const Pass = vowproto.Pass;
pub const Frame = vowproto.Frame;
pub const ImageFrame = vowproto.ImageFrame;

pub const Display = union(enum) {
    x11: struct {
        /// A second connection to the X server, set up, for sop to
        /// present from. Gpu.init closes it.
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
        /// Null without DRI3 1.2: windows then show frames through MIT-SHM.
        dri3_opcode: ?u8,
    },
    wayland: struct {
        /// The app's connection, which sop gets a dup of.
        socket: std.os.linux.fd_t,
    },
    /// No display server: windows can't be attached.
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

/// XRGB8888 images of one size in one memfd, for a wl_shm pool to map.
pub const WindowImages = struct {
    width: u16,
    height: u16,
    memory: union(enum) {
        /// For a wl_shm pool.
        shm: struct {
            memfd: std.os.linux.fd_t,
            /// The memfd's size, which the pool maps.
            size: u32,
            /// The bytes from one row to the next.
            stride: u32,
            /// Where each image starts in the memfd.
            offsets: []const u32,
        },
        /// For zwp_linux_dmabuf_v1: a dma-buf of one plane per image, whose
        /// fds setWindowBuffers closes.
        dmabuf: struct {
            fds: []const std.os.linux.fd_t,
            modifiers: []const u64,
            offsets: []const u32,
            strides: []const u32,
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

pub const SopExit = vowproto.SopExit;

pub const Device = vowproto.Device;

pub const Presenting = vowproto.Presenting;

pub const DispatchError = struct {
    kind: Kind,
    message: vowproto.ErrorMessage,

    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
    };

    pub fn set(err: *DispatchError, exit: SopExit) error{DispatchError} {
        err.* = .{ .kind = .sop_exited, .message = .{ .sop_exited = exit } };
        return error.DispatchError;
    }

    pub fn format(
        err: *const DispatchError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const LoadVulkanError = vowproto.LoadVulkanError;

pub const AllocDeviceListError = vowproto.AllocDeviceListError;

pub const DeallocDeviceListError = struct {
    kind: Kind,
    message: vowproto.ErrorMessage,

    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
    };

    pub fn set(err: *DeallocDeviceListError, exit: SopExit) error{DeallocDeviceListError} {
        err.* = .{ .kind = .sop_exited, .message = .{ .sop_exited = exit } };
        return error.DeallocDeviceListError;
    }

    pub fn format(
        err: *const DeallocDeviceListError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const ReadDeviceError = struct {
    kind: Kind,
    message: vowproto.ErrorMessage,

    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
    };

    pub fn set(err: *ReadDeviceError, exit: SopExit) error{ReadDeviceError} {
        err.* = .{ .kind = .sop_exited, .message = .{ .sop_exited = exit } };
        return error.ReadDeviceError;
    }

    pub fn format(
        err: *const ReadDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const CreateDeviceError = vowproto.CreateDeviceError;

pub const DestroyDeviceError = struct {
    kind: Kind,
    message: vowproto.ErrorMessage,

    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
    };

    pub fn set(err: *DestroyDeviceError, exit: SopExit) error{DestroyDeviceError} {
        err.* = .{ .kind = .sop_exited, .message = .{ .sop_exited = exit } };
        return error.DestroyDeviceError;
    }

    pub fn format(
        err: *const DestroyDeviceError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const AttachWindowError = vowproto.AttachWindowError;

pub const DetachWindowError = struct {
    kind: Kind,
    message: vowproto.ErrorMessage,

    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
    };

    pub fn set(err: *DetachWindowError, exit: SopExit) error{DetachWindowError} {
        err.* = .{ .kind = .sop_exited, .message = .{ .sop_exited = exit } };
        return error.DetachWindowError;
    }

    pub fn format(
        err: *const DetachWindowError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const ResizeWindowError = vowproto.ResizeWindowError;

pub const NewWindowImagesError = vowproto.NewWindowImagesError;

pub const SetWindowBuffersError = struct {
    kind: Kind,
    message: vowproto.ErrorMessage,

    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
    };

    pub fn set(err: *SetWindowBuffersError, exit: SopExit) error{SetWindowBuffersError} {
        err.* = .{ .kind = .sop_exited, .message = .{ .sop_exited = exit } };
        return error.SetWindowBuffersError;
    }

    pub fn format(
        err: *const SetWindowBuffersError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const FrameError = vowproto.FrameError;

pub const CreateImageError = vowproto.CreateImageError;

pub const DestroyImageError = struct {
    kind: Kind,
    message: vowproto.ErrorMessage,

    pub const Kind = enum(u8) {
        /// A new Gpu starts a new sop.
        sop_exited,
    };

    pub fn set(err: *DestroyImageError, exit: SopExit) error{DestroyImageError} {
        err.* = .{ .kind = .sop_exited, .message = .{ .sop_exited = exit } };
        return error.DestroyImageError;
    }

    pub fn format(
        err: *const DestroyImageError,
        writer: *std.Io.Writer,
    ) error{WriteFailed}!void {
        try writer.print("{f}", .{&err.message});
    }
};

pub const DrawImageError = vowproto.DrawImageError;

pub const Gpu = struct {
    // TODO: a stderr lock in shared that sop takes around its writes, and
    // lockStderr and unlockStderr for the app to take it in its logFn if it
    // wants
    /// Mapped from a memfd sop maps too.
    shared: *vowproto.Shared,
    /// The app's end of the socketpair to sop. It hangs up when sop
    /// exits.
    socket: std.os.linux.fd_t,
    reader: linux.FdReader,
    writer: linux.FdWriter,
    frame_eventfd: std.os.linux.fd_t,
    sop: std.os.linux.fd_t,
    attached: std.EnumSet(config.WindowId) = .empty,
    /// The attached windows'.
    presentings: [window_count]Presenting = undefined,
    /// Wayland: each window's memfd, which the app's wl_shm pool maps.
    wayland_windows: ?[window_count]WaylandWindow,
    /// Wayland: whether windows get dma-bufs instead of their memfds, from
    /// createDevice.
    dmabuf_window_images: bool = false,
    /// The device address of the app's buffers, from createDevice. 0 with
    /// no device, or no buffers.
    buffer_address: u64 = 0,
    /// Each window's last frame. A failure sop sends can come before any
    /// reply, so whatever reads it from sop keeps it here.
    frames: [window_count]FrameSlot = @splat(.idle),
    /// The devices from allocDeviceList still to read with readDevice.
    devices_unread: u32 = 0,
    /// The created images'.
    images: [image_count]?Image = @splat(null),
    test_hooks: if (test_hooks.enabled) test_hooks.App else void,

    const Image = struct {
        width: u16,
        height: u16,
        /// Whether its last draw failed, after which it takes none until it's
        /// created again.
        failed: bool = false,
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

    const WaylandWindow = struct {
        memfd: std.os.linux.fd_t,
        memfd_size: u32 = 0,
        width: u16 = 0,
        height: u16 = 0,
        offsets: [vowproto.window_buffer_count]u32 = undefined,
        /// Whether sop has buffers for the window's size, or the images
        /// for them are waiting for the app to make them.
        buffers: enum { none, new_images, set } = .none,
        /// With dma-bufs, the new images, while their fds are open.
        dmabuf_images: vowproto.WindowImages = undefined,
        dmabuf_fds: ?[vowproto.window_buffer_count]std.os.linux.fd_t = null,
    };

    /// Sizes for Options.sop_read_buffer and sop_write_buffer that fit
    /// any one message.
    pub const sop_read_buffer_size = vowproto.reply_buffer_size;
    pub const sop_write_buffer_size = vowproto.request_buffer_size;

    pub const Options = struct {
        environ: std.process.Environ,
        display: Display,
        /// Where sop's logs and its panic and crash traces go, with
        /// what the libraries it loads print.
        sop_stderr: union(enum) {
            /// The app's stderr.
            inherit,
            /// An fd the app made, such as a pipe's write end or a log file.
            /// Gpu.init doesn't close it.
            fd: std.os.linux.fd_t,
        },
        /// For what the Gpu reads from sop and writes to it, until
        /// deinit. Any size works; bigger ones take fewer syscalls.
        sop_read_buffer: []u8,
        sop_write_buffer: []u8,
    };

    /// Starts sop from the copy embedded in the app.
    pub fn init(err: *InitError, options: Options) error{InitError}!Gpu {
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
        const hooks = if (test_hooks.enabled) test_hooks.init() else {};
        errdefer if (test_hooks.enabled) hooks[0].deinit();
        defer if (test_hooks.enabled) linux.close(.socket, hooks[1]);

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

        var window_memfds: [window_count]std.os.linux.fd_t = undefined;
        for (&window_memfds, 0..) |*memfd, made| {
            memfd.* = switch (linux.memfdCreate("vow window", .{})) {
                .fd => |window_memfd| window_memfd,
                .errno => |e| {
                    for (window_memfds[0..made]) |made_memfd| linux.close(.memfd, made_memfd);
                    return systemError(err, "memfd_create", "a window's frames", e);
                },
            };
        }
        // sop has its own copies once it starts, and on Wayland the app
        // keeps its own for the pools it makes
        defer if (options.display != .wayland) {
            for (window_memfds) |memfd| linux.close(.memfd, memfd);
        };
        errdefer if (options.display == .wayland) {
            for (window_memfds) |memfd| linux.close(.memfd, memfd);
        };

        const shared_memfd = switch (linux.memfdCreate("vow shared", .{})) {
            .fd => |memfd| memfd,
            .errno => |e| return systemError(err, "memfd_create", "the shared memory", e),
        };
        // sop has its own copy once it starts, and the mapping keeps it
        defer linux.close(.memfd, shared_memfd);
        const truncate_errno = linux.ftruncate(shared_memfd, @sizeOf(vowproto.Shared));
        if (truncate_errno != .SUCCESS) {
            return systemError(err, "ftruncate", "the shared memory", truncate_errno);
        }
        const shared = switch (linux.mmap(.shared_rw, shared_memfd, @sizeOf(vowproto.Shared))) {
            .mapped => |mapped| mapped,
            .errno => |e| return systemError(err, "mmap", "the shared memory", e),
        };
        errdefer linux.munmap(shared);

        var arg_buffers: [7][16]u8 = undefined;
        const argv: [9:null]?[*:0]const u8 = switch (options.display) {
            .x11 => |*x11| .{
                "sop",
                "x11",
                std.mem.printSentinel(&arg_buffers[0], "{d}", .{x11.resource_id_base}, 0) catch unreachable,
                std.mem.printSentinel(&arg_buffers[1], "{d}", .{x11.resource_id_mask}, 0) catch unreachable,
                std.mem.printSentinel(&arg_buffers[2], "{d}", .{x11.depth}, 0) catch unreachable,
                std.mem.printSentinel(&arg_buffers[3], "{d}", .{x11.shm_opcode}, 0) catch unreachable,
                std.mem.printSentinel(&arg_buffers[4], "{d}", .{x11.shm_event_base}, 0) catch unreachable,
                std.mem.printSentinel(&arg_buffers[5], "{d}", .{x11.present_opcode}, 0) catch unreachable,
                // extension opcodes start at 128, so 0 is none
                std.mem.printSentinel(
                    &arg_buffers[6],
                    "{d}",
                    .{x11.dri3_opcode orelse 0},
                    0,
                ) catch unreachable,
            },
            inline .wayland, .headless => |_, display| .{
                "sop",
                @tagName(display),
                null,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
                undefined,
            },
        };
        const pid = switch (linux.fork()) {
            .child => {
                // only syscalls from here, since the app's other threads may
                // have held locks at the fork

                // to vowproto.fds' numbers, and stderr's, without close-on-exec;
                // one of those numbers can hold a source still to be moved, so
                // first every source moves above them all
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
                    shared_memfd,
                } ++ window_memfds ++
                    if (test_hooks.enabled) [_]std.os.linux.fd_t{hooks[1]} else .{};
                const targets = [_]std.os.linux.fd_t{
                    vowproto.fds.socket,
                    vowproto.fds.frame_eventfd,
                    vowproto.fds.exe,
                    vowproto.fds.display,
                    2,
                    vowproto.fds.shared,
                } ++ comptime blk: {
                    var window_targets: [window_count]std.os.linux.fd_t = undefined;
                    for (&window_targets, 0..) |*target, index| {
                        target.* = vowproto.fds.window_base + index;
                    }
                    break :blk window_targets;
                } ++ if (test_hooks.enabled) [_]std.os.linux.fd_t{vowproto.fds.end} else .{};
                const above_targets = comptime std.mem.max(std.os.linux.fd_t, &targets) + 1;
                var moved: [sources.len]std.os.linux.fd_t = undefined;
                for (sources, &moved) |source, *high| if (source) |from| {
                    high.* = switch (linux.dup(from, .{ .min = above_targets })) {
                        .fd => |dup_fd| dup_fd,
                        .errno => |e| execFailed("dup", e),
                    };
                };
                for (sources, moved, targets) |source, high, target| if (source != null) {
                    const dup_errno = linux.dup2(high, target);
                    if (dup_errno != .SUCCESS) execFailed("dup2", dup_errno);
                };
                // the moved copies, and any fd the app opened without
                // close-on-exec
                switch (linux.closeRange(above_targets, std.math.maxInt(std.os.linux.fd_t))) {
                    .SUCCESS => {},
                    // Linux before 5.9, or a seccomp filter that refuses it
                    .NOSYS, .PERM => closeFrom(above_targets),
                    else => |e| execFailed("close_range", e),
                }
                execFailed(
                    "execveat",
                    linux.execve(.fd, vowproto.fds.exe, &argv, options.environ.block.slice.ptr),
                );
            },
            .parent => |pid| pid,
            .parent_errno => |e| return systemError(err, "fork", "sop", e),
        };
        const sop = switch (linux.pidfdOpen(pid)) {
            .fd => |pidfd| pidfd,
            .errno => |e| return systemError(err, "pidfd_open", "sop", e),
        };
        return .{
            .shared = @ptrCast(shared.ptr),
            .socket = sockets[0],
            .reader = .init(sockets[0], options.sop_read_buffer),
            .writer = .init(sockets[0], options.sop_write_buffer, .{ .drain = .sendmsg }),
            .frame_eventfd = frame_eventfd,
            .sop = sop,
            .test_hooks = if (test_hooks.enabled) hooks[0] else {},
            .wayland_windows = switch (options.display) {
                .x11, .headless => null,
                .wayland => blk: {
                    var windows: [window_count]WaylandWindow = undefined;
                    for (&windows, window_memfds) |*window, memfd| window.* = .{ .memfd = memfd };
                    break :blk windows;
                },
            },
        };
    }

    /// Kills sop, which can be stuck in the GPU's driver.
    pub fn deinit(gpu: *Gpu) void {
        switch (std.os.linux.errno(std.os.linux.pidfd_send_signal(gpu.sop, .KILL, null, 0))) {
            .SUCCESS => {},
            // it exited already
            .SRCH => {},
            else => |e| std.debug.panic("pidfd_send_signal failed, errno {d}", .{@backingInt(e)}),
        }
        linux.close(.socket, gpu.socket);
        switch (linux.waitid(gpu.sop, .reap)) {
            .exit => {},
            .errno => |e| std.debug.panic("waitid sop failed, errno {d}", .{e}),
        }
        linux.close(.eventfd, gpu.frame_eventfd);
        linux.close(.pidfd, gpu.sop);
        if (test_hooks.enabled) gpu.test_hooks.deinit();
        if (gpu.wayland_windows) |*windows| for (windows) |*window| {
            linux.close(.memfd, window.memfd);
            if (window.dmabuf_fds) |fds| for (fds) |dmabuf| linux.close(.flush_unreachable, dmabuf);
        };
        linux.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(gpu.shared)))[0..@sizeOf(vowproto.Shared)]);
    }

    /// Readable when dispatch has something to do: a frame failure, or
    /// sop exiting.
    pub fn fd(gpu: *const Gpu) std.os.linux.fd_t {
        return gpu.socket;
    }

    pub fn dispatch(gpu: *Gpu, err: *DispatchError) error{DispatchError}!void {
        gpu.reader.interface.fillMore() catch |e| return err.set(gpu.socketExit(e));
        gpu.takeBufferedMessages();
    }

    /// Reads up to the next reply, keeping any frame failures before it.
    fn awaitReply(gpu: *Gpu) error{ ReadFailed, EndOfStream }!void {
        while (true) {
            var message: [1]u8 = undefined;
            try gpu.reader.interface.readSliceAll(&message);
            switch (parseHeader(message[0])) {
                .reply => return,
                .frame_failed => {
                    var bytes: [vowproto.frame_failed_size - 1]u8 = undefined;
                    try gpu.reader.interface.readSliceAll(&bytes);
                    gpu.frameFailed(&bytes);
                },
            }
        }
    }

    /// Keeps the frame failures the reader has whole, after a reply or
    /// with none expected. One cut short has the rest still in the socket,
    /// so polling fd sees it.
    fn takeBufferedMessages(gpu: *Gpu) void {
        while (gpu.reader.interface.bufferedLen() != 0) {
            const buffered = gpu.reader.interface.buffered();
            switch (parseHeader(buffered[0])) {
                .reply => std.debug.panic("sop sent a reply to no request", .{}),
                .frame_failed => {
                    if (buffered.len < vowproto.frame_failed_size) return;
                    gpu.frameFailed(buffered[1..vowproto.frame_failed_size]);
                    gpu.reader.interface.toss(vowproto.frame_failed_size);
                },
            }
        }
    }

    fn frameFailed(gpu: *Gpu, bytes: *const [vowproto.frame_failed_size - 1]u8) void {
        const failed: vowproto.FrameFailed = .parse(bytes);
        if (failed.window >= window_count) std.debug.panic(
            "sop sent a failed frame for window {d}, but vow_config has {d}",
            .{ failed.window, window_count },
        );
        const slot = &gpu.frames[failed.window];
        if (slot.* != .in_flight) std.debug.panic(
            "sop sent a failed frame for window {d}, which has none in flight",
            .{failed.window},
        );
        slot.* = .{ .failed = failed.err };
    }

    /// Has sop load Vulkan, before any other request. It can be called
    /// again only after it fails.
    pub fn loadVulkan(gpu: *Gpu, err: *LoadVulkanError) error{LoadVulkanError}!void {
        gpu.send(.load_vulkan, &.{}) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.awaitReply() catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        const reply = vowproto.LoadVulkanReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.takeBufferedMessages();
        switch (reply) {
            .success => {},
            .err => |failed| {
                err.* = failed;
                return error.LoadVulkanError;
            },
        }
    }

    /// Has sop list Vulkan's devices and keep the list until
    /// deallocDeviceList, with one list at a time. Returns how many there
    /// are. Read each with readDevice before the next request.
    pub fn allocDeviceList(
        gpu: *Gpu,
        err: *AllocDeviceListError,
    ) error{AllocDeviceListError}!u32 {
        gpu.send(.alloc_device_list, &.{}) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.awaitReply() catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        const reply = vowproto.AllocDeviceListReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        switch (reply) {
            .success => |count| {
                // the devices follow the reply
                gpu.devices_unread = count;
                if (count == 0) gpu.takeBufferedMessages();
                return count;
            },
            .err => |failed| {
                err.* = failed;
                return error.AllocDeviceListError;
            },
        }
    }

    pub fn deallocDeviceList(
        gpu: *Gpu,
        err: *DeallocDeviceListError,
    ) error{DeallocDeviceListError}!void {
        gpu.send(.dealloc_device_list, &.{}) catch |e|
            return err.set(gpu.socketExit(e));
    }

    pub fn readDevice(gpu: *Gpu, err: *ReadDeviceError) error{ReadDeviceError}!Device {
        if (gpu.devices_unread == 0) std.debug.panic("readDevice with every device read", .{});
        const device = gpu.receive(Device) catch |e|
            return err.set(gpu.socketExit(e));
        gpu.devices_unread -= 1;
        if (gpu.devices_unread == 0) gpu.takeBufferedMessages();
        return device;
    }

    /// Has sop create the device at index in the list from
    /// allocDeviceList, one missing nothing.
    /// dmabuf_modifiers: on Wayland the modifiers the compositor takes for
    /// XRGB8888 dma-bufs, at most 65535. On X11 none: sop asks the X
    /// server.
    pub fn createDevice(
        gpu: *Gpu,
        err: *CreateDeviceError,
        index: u32,
        dmabuf_modifiers: []const u64,
    ) error{CreateDeviceError}!void {
        const modifier_count = std.math.cast(u16, dmabuf_modifiers.len) orelse std.debug.panic(
            "{d} dma-buf modifiers, vow takes at most {d}",
            .{ dmabuf_modifiers.len, std.math.maxInt(u16) },
        );
        gpu.send(
            .{ .create_device = .{ .index = index, .modifier_count = modifier_count } },
            std.mem.sliceAsBytes(dmabuf_modifiers),
        ) catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        // TODO: consider having sop send a device_created message that
        // dispatch takes, like frame_failed, so the app's loop keeps running
        // while sop creates the device and its pipelines
        gpu.awaitReply() catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        const reply = vowproto.CreateDeviceReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.takeBufferedMessages();
        switch (reply) {
            .success => |*created| {
                gpu.dmabuf_window_images = created.dmabuf;
                gpu.buffer_address = created.buffer_address;
            },
            .err => |failed| {
                err.* = failed;
                return error.CreateDeviceError;
            },
        }
    }

    /// Every window has to be detached and every image destroyed first.
    pub fn destroyDevice(gpu: *Gpu, err: *DestroyDeviceError) error{DestroyDeviceError}!void {
        var attached = gpu.attached.iterator();
        if (attached.next()) |id| std.debug.panic(
            "destroyDevice while window {t}, which renders with it, is attached",
            .{id},
        );
        for (gpu.images, 0..) |image, index| if (image != null) std.debug.panic(
            "destroyDevice while image {t}, which renders with it, is created",
            .{vowproto.idAt(config.ImageId, index)},
        );
        gpu.buffer_address = 0;
        gpu.send(.destroy_device, &.{}) catch |e| return err.set(gpu.socketExit(e));
    }

    /// The body is what follows the request, for the ones vowproto says
    /// have one.
    fn send(gpu: *Gpu, request: vowproto.Request, body: []const u8) error{WriteFailed}!void {
        try request.write(&gpu.writer.interface);
        try gpu.writer.interface.writeAll(body);
        try gpu.writer.interface.flush();
    }

    fn receive(gpu: *Gpu, comptime T: type) error{ ReadFailed, EndOfStream }!T {
        var value: T = undefined;
        try gpu.reader.interface.readSliceAll(std.mem.asBytes(&value));
        return value;
    }

    /// How sop exited, if e is its end of the socket closing, which
    /// happens only when sop exits.
    fn socketExit(gpu: *Gpu, e: error{ ReadFailed, WriteFailed, EndOfStream }) SopExit {
        switch (e) {
            error.EndOfStream => {},
            error.ReadFailed => switch (gpu.reader.errno) {
                // with what the app sent still unread
                .CONNRESET => {},
                else => |errno| std.debug.panic("read from sop failed, errno {d}", .{errno}),
            },
            error.WriteFailed => switch (gpu.writer.errno) {
                .PIPE, .CONNRESET => {},
                else => |errno| std.debug.panic("send to sop failed, errno {d}", .{errno}),
            },
        }
        return gpu.sopExit();
    }

    /// Waits for sop to exit, and returns how. deinit reaps it.
    fn sopExit(gpu: *Gpu) SopExit {
        return switch (linux.waitid(gpu.sop, .keep)) {
            .exit => |exit| switch (exit) {
                .exited => |code| .{ .code = code },
                .killed => |signal| .{ .signal = @backingInt(signal) },
                .dumped => |signal| .{ .signal_core_dumped = @backingInt(signal) },
            },
            .errno => |e| std.debug.panic("waitid sop failed, errno {d}", .{e}),
        };
    }

    /// On Wayland, give the window its images right after: newWindowImages,
    /// then setWindowBuffers.
    pub fn attachWindow(
        gpu: *Gpu,
        err: *AttachWindowError,
        id: config.WindowId,
        window: Window,
    ) error{AttachWindowError}!void {
        {
            var message: vowproto.ErrorMessage = undefined;
            gpu.newImages(id, window.width, window.height, &message) catch
                return err.set(message);
        }
        gpu.send(.{ .attach_window = .{
            .index = @backingInt(id),
            .handle = switch (window.handle) {
                inline else => |handle| handle,
            },
            .width = window.width,
            .height = window.height,
        } }, &.{}) catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.awaitReply() catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        const reply = vowproto.AttachWindowReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.takeBufferedMessages();
        switch (reply) {
            .success => |path| {
                gpu.attached.insert(id);
                gpu.presentings[@backingInt(id)] = path;
                gpu.frames[@backingInt(id)] = .idle;
            },
            .err => |failed| {
                if (gpu.wayland_windows) |*windows| windows[@backingInt(id)].buffers = .none;
                err.* = failed;
                return error.AttachWindowError;
            },
        }
    }

    /// Has sop stop presenting into the window and free what it has for
    /// it, before the app destroys it. It takes no frame in flight.
    pub fn detachWindow(
        gpu: *Gpu,
        err: *DetachWindowError,
        id: config.WindowId,
    ) error{DetachWindowError}!void {
        if (!gpu.attached.contains(id)) std.debug.panic(
            "detachWindow of window {t}, which isn't attached",
            .{id},
        );
        if (gpu.frames[@backingInt(id)] == .in_flight) std.debug.panic(
            "detachWindow of window {t} while its frame is in flight",
            .{id},
        );
        gpu.send(.{ .detach_window = @backingInt(id) }, &.{}) catch |e|
            return err.set(gpu.socketExit(e));
        gpu.attached.remove(id);
        gpu.frames[@backingInt(id)] = .idle;
        if (gpu.wayland_windows) |*windows| {
            const window = &windows[@backingInt(id)];
            window.buffers = .none;
            if (window.dmabuf_fds) |fds| {
                for (fds) |dmabuf| linux.close(.flush_unreachable, dmabuf);
                window.dmabuf_fds = null;
            }
        }
    }

    /// On Wayland, give the window its new images right after, as for
    /// attachWindow, without waiting for a frame in flight: sop draws a
    /// frame left pending into them. sop commits none of the old buffers
    /// once this returns, so they can be destroyed.
    pub fn resizeWindow(
        gpu: *Gpu,
        err: *ResizeWindowError,
        id: config.WindowId,
        width: u16,
        height: u16,
    ) error{ResizeWindowError}!void {
        {
            var message: vowproto.ErrorMessage = undefined;
            gpu.newImages(id, width, height, &message) catch
                return err.set(message);
        }
        gpu.send(.{ .resize_window = .{
            .index = @backingInt(id),
            .width = width,
            .height = height,
        } }, &.{}) catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.awaitReply() catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        const reply = vowproto.ResizeWindowReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.takeBufferedMessages();
        const slot = &gpu.frames[@backingInt(id)];
        switch (reply) {
            .success => switch (slot.*) {
                // sop made the window's renderer again
                .failed, .resize_failed => slot.* = .idle,
                .idle, .in_flight => {},
            },
            .err => |failed| {
                // sop dropped any frame it had pending
                slot.* = .resize_failed;
                if (gpu.wayland_windows) |*windows| windows[@backingInt(id)].buffers = .none;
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
        id: config.WindowId,
        width: u16,
        height: u16,
        message: *vowproto.ErrorMessage,
    ) error{ErrorMessage}!void {
        const windows = if (gpu.wayland_windows) |*windows| windows else return;
        const window = &windows[@backingInt(id)];
        window.width = width;
        window.height = height;
        window.buffers = .new_images;
        if (window.dmabuf_fds) |fds| {
            for (fds) |dmabuf| linux.close(.flush_unreachable, dmabuf);
            window.dmabuf_fds = null;
        }
        // sop makes them
        if (gpu.dmabuf_window_images) return;
        const frame_size = vowproto.frameSize(width, height);
        const size = frame_size * vowproto.window_buffer_count;
        if (size > window.memfd_size) {
            const truncate_errno = linux.ftruncate(window.memfd, size);
            if (truncate_errno != .SUCCESS) {
                window.buffers = .none;
                return message.set(.{ .ftruncate_window_memfd = .{
                    .process = .vow,
                    .size = size,
                    .errno = @backingInt(truncate_errno),
                } });
            }
            window.memfd_size = size;
        }
        for (&window.offsets, 0..) |*offset, index| {
            offset.* = frame_size * @as(u32, @intCast(index));
        }
    }

    /// Wayland: the images for the window's buffers, after it's attached or
    /// resized, until setWindowBuffers.
    pub fn newWindowImages(
        gpu: *Gpu,
        err: *NewWindowImagesError,
        id: config.WindowId,
    ) error{NewWindowImagesError}!?WindowImages {
        const windows = if (gpu.wayland_windows) |*windows| windows else return null;
        const window = &windows[@backingInt(id)];
        if (window.buffers != .new_images) return null;
        if (!gpu.dmabuf_window_images) return .{
            .width = window.width,
            .height = window.height,
            .memory = .{ .shm = .{
                .memfd = window.memfd,
                .size = window.memfd_size,
                .stride = vowproto.frameStride(window.width),
                .offsets = &window.offsets,
            } },
        };
        if (window.dmabuf_fds == null) try gpu.receiveWindowImages(err, id, window);
        return .{
            .width = window.width,
            .height = window.height,
            .memory = .{ .dmabuf = .{
                .fds = &window.dmabuf_fds.?,
                .modifiers = &window.dmabuf_images.modifiers,
                .offsets = &window.dmabuf_images.offsets,
                .strides = &window.dmabuf_images.strides,
            } },
        };
    }

    fn receiveWindowImages(
        gpu: *Gpu,
        err: *NewWindowImagesError,
        id: config.WindowId,
        window: *WaylandWindow,
    ) error{NewWindowImagesError}!void {
        gpu.send(.{ .window_images = @backingInt(id) }, &.{}) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        // on success the fds come with the reply's Header, and a read that
        // reaches it through the reader would close them, so recvmsgs of
        // their own read up to it, frame failures before it included
        gpu.takeBufferedMessages();
        const partial = gpu.reader.interface.buffered();
        if (partial.len != 0) {
            var failed: [vowproto.frame_failed_size]u8 = undefined;
            @memcpy(failed[0..partial.len], partial);
            gpu.reader.interface.toss(partial.len);
            gpu.recvWithoutFds(failed[partial.len..]) catch |e|
                return err.set(.{ .sop_exited = gpu.socketExit(e) });
            gpu.frameFailed(failed[1..]);
        }
        var fds: [vowproto.window_buffer_count]std.os.linux.fd_t = undefined;
        const fds_count = while (true) {
            var header: [1]u8 = undefined;
            const fds_count = gpu.recvAll(&header, &fds) catch |e|
                return err.set(.{ .sop_exited = gpu.socketExit(e) });
            switch (parseHeader(header[0])) {
                .reply => break fds_count,
                .frame_failed => {
                    if (fds_count != 0) std.debug.panic("sop sent fds with a failed frame", .{});
                    var failed: [vowproto.frame_failed_size - 1]u8 = undefined;
                    gpu.recvWithoutFds(&failed) catch |e|
                        return err.set(.{ .sop_exited = gpu.socketExit(e) });
                    gpu.frameFailed(&failed);
                },
            }
        };
        const reply = vowproto.WindowImagesReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.takeBufferedMessages();
        const expected_fds: usize = switch (reply) {
            .success => fds.len,
            .err => 0,
        };
        if (fds_count != expected_fds) std.debug.panic(
            "sop sent {d} fds with a window's images reply, not {d}",
            .{ fds_count, expected_fds },
        );
        switch (reply) {
            .success => |images| {
                window.dmabuf_images = images;
                window.dmabuf_fds = fds;
            },
            .err => |failed| {
                err.* = failed;
                return error.NewWindowImagesError;
            },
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
            const received = switch (linux.recvWithFds(gpu.socket, bytes[size..], fds, 0)) {
                .received => |received| received,
                .errno => |e| {
                    gpu.reader.errno = e;
                    return error.ReadFailed;
                },
            };
            if (received.size == 0) return error.EndOfStream;
            if (received.fds_truncated) std.debug.panic("sop sent more fds than expected", .{});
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

    /// Wayland: the wl_buffer ids for the images newWindowImages returned, in
    /// their order.
    pub fn setWindowBuffers(
        gpu: *Gpu,
        err: *SetWindowBuffersError,
        id: config.WindowId,
        buffers: []const u32,
    ) error{SetWindowBuffersError}!void {
        const window = &gpu.wayland_windows.?[@backingInt(id)];
        if (window.buffers != .new_images) std.debug.panic(
            "setWindowBuffers for window {t}, which has no new images",
            .{id},
        );
        if (buffers.len != vowproto.window_buffer_count) std.debug.panic(
            "setWindowBuffers with {d} buffers, for {d} images",
            .{ buffers.len, vowproto.window_buffer_count },
        );
        // the compositor has its own copies once the buffers are made
        if (window.dmabuf_fds) |fds| {
            for (fds) |dmabuf| linux.close(.flush_unreachable, dmabuf);
            window.dmabuf_fds = null;
        }
        gpu.send(.{ .window_buffers = .{
            .index = @backingInt(id),
            .buffers = buffers[0..vowproto.window_buffer_count].*,
        } }, &.{}) catch |e| return err.set(gpu.socketExit(e));
        window.buffers = .set;
    }

    /// Wayland: the compositor is done reading one of the attached window's
    /// buffers. It wakes sop only if sop has a frame waiting for one.
    pub fn releaseWindowBuffer(gpu: *Gpu, id: config.WindowId, index: u32) void {
        if (index >= vowproto.window_buffer_count) std.debug.panic(
            "releaseWindowBuffer of window {t}'s buffer {d}, but windows have {d}",
            .{ id, index, vowproto.window_buffer_count },
        );
        if (gpu.wayland_windows == null) {
            std.debug.panic("releaseWindowBuffer of window {t} off Wayland", .{id});
        }
        if (!gpu.attached.contains(id)) std.debug.panic(
            "releaseWindowBuffer of window {t}, which isn't attached",
            .{id},
        );
        // seq_cst, with sop's store to release_wanted then load of released:
        // one of the two sees the other's store
        const shared = vowproto.windowReleases(gpu.shared, @backingInt(id));
        if (shared.released[index].swap(true, .seq_cst)) std.debug.panic(
            "releaseWindowBuffer of window {t}'s buffer {d}, which isn't in use",
            .{ id, index },
        );
        if (shared.release_wanted.swap(false, .seq_cst)) gpu.wakeSop();
    }

    /// How sop presents the attached window's frames.
    pub fn presenting(gpu: *const Gpu, id: config.WindowId) Presenting {
        if (!gpu.attached.contains(id)) {
            std.debug.panic("presenting of window {t}, which isn't attached", .{id});
        }
        return gpu.presentings[@backingInt(id)];
    }

    /// Whether a frame can be presented into the window.
    pub fn windowReady(gpu: *Gpu, id: config.WindowId) bool {
        if (!gpu.attached.contains(id)) return false;
        const windows = if (gpu.wayland_windows) |*windows| windows else return true;
        return windows[@backingInt(id)].buffers == .set;
    }

    /// The window's frame, for the app to write while it has none in flight.
    pub fn frame(gpu: *Gpu, comptime id: config.WindowId) *Frame(id) {
        return &@field(gpu.shared.frames, @tagName(id));
    }

    /// The buffer, for the app to write while no frame that reads it is in
    /// flight.
    pub fn buffer(gpu: *Gpu, comptime id: BufferId) *[vowproto.bufferSize(id)]u8 {
        const offset = comptime vowproto.bufferOffset(id);
        return gpu.shared.buffer_memory[offset..][0..comptime vowproto.bufferSize(id)];
    }

    /// The buffer's device address, at a multiple of 16, for shaders to read
    /// it through push constants. Each createDevice gives a new one.
    pub fn bufferAddress(gpu: *Gpu, comptime id: BufferId) u64 {
        if (gpu.buffer_address == 0) std.debug.panic("bufferAddress with no device", .{});
        return gpu.buffer_address + comptime vowproto.bufferOffset(id);
    }

    /// Has sop draw and present the window's frame. It's in flight until
    /// the app calls frameShown, once the display server says it's shown, or
    /// frameFailure returns its failure.
    pub fn submit(gpu: *Gpu, id: config.WindowId) void {
        const slot = &gpu.frames[@backingInt(id)];
        switch (slot.*) {
            .idle => {},
            .in_flight => std.debug.panic(
                "submit for window {t} while its last frame is in flight",
                .{id},
            ),
            .failed => std.debug.panic(
                "submit for window {t} after its last frame failed, before resizeWindow",
                .{id},
            ),
            .resize_failed => std.debug.panic(
                "submit for window {t} after its resize failed, before one succeeds",
                .{id},
            ),
        }
        gpu.shared.rendered[@backingInt(id)].store(false, .monotonic);
        gpu.shared.submitted[@backingInt(id)].store(true, .release);
        gpu.wakeSop();
        slot.* = .in_flight;
    }

    /// With the frame eventfd.
    fn wakeSop(gpu: *Gpu) void {
        const add_errno = linux.eventfd.add(gpu.frame_eventfd, 1);
        if (add_errno != .SUCCESS) std.debug.panic("eventfd write failed, errno {d}", .{add_errno});
    }

    /// Whether the GPU finished the window's frame in flight. One that never
    /// does means the GPU or its driver hung: the app decides how long to
    /// wait, then gives up with deinit.
    pub fn frameRendered(gpu: *const Gpu, id: config.WindowId) bool {
        switch (gpu.frames[@backingInt(id)]) {
            .in_flight, .resize_failed => {},
            .idle, .failed => std.debug.panic(
                "frameRendered for window {t}, which has no frame in flight",
                .{id},
            ),
        }
        return gpu.shared.rendered[@backingInt(id)].load(.monotonic);
    }

    /// The display server showed the window's frame in flight, so sop is
    /// done with it.
    pub fn frameShown(gpu: *Gpu, id: config.WindowId) void {
        const slot = &gpu.frames[@backingInt(id)];
        switch (slot.*) {
            .in_flight => slot.* = .idle,
            // one sop presented before a resize failed
            .resize_failed => {},
            .idle, .failed => std.debug.panic(
                "frameShown for window {t}, which has no frame in flight",
                .{id},
            ),
        }
    }

    /// The failure of the window's last frame, which never gets shown. Any
    /// call that reads from sop can take one, so the app checks before it
    /// waits on fd. The window takes no frame until resizeWindow.
    pub fn frameFailure(gpu: *const Gpu, id: config.WindowId) ?*const FrameError {
        return switch (gpu.frames[@backingInt(id)]) {
            .failed => |*failed| failed,
            .idle, .in_flight, .resize_failed => null,
        };
    }

    /// An image of width by height for frames that aren't shown, after
    /// createDevice. One already created has to be destroyed first.
    pub fn createImage(
        gpu: *Gpu,
        err: *CreateImageError,
        id: config.ImageId,
        width: u16,
        height: u16,
    ) error{CreateImageError}!void {
        if (gpu.images[@backingInt(id)] != null) std.debug.panic(
            "createImage of image {t}, which is created",
            .{id},
        );
        if (width == 0 or height == 0) std.debug.panic(
            "createImage of image {t} at {d}x{d}, with no pixels",
            .{ id, width, height },
        );
        gpu.send(.{ .create_image = .{
            .index = @backingInt(id),
            .width = width,
            .height = height,
        } }, &.{}) catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.awaitReply() catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        const reply = vowproto.CreateImageReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.takeBufferedMessages();
        switch (reply) {
            .success => gpu.images[@backingInt(id)] = .{ .width = width, .height = height },
            .err => |failed| {
                err.* = failed;
                return error.CreateImageError;
            },
        }
    }

    pub fn destroyImage(
        gpu: *Gpu,
        err: *DestroyImageError,
        id: config.ImageId,
    ) error{DestroyImageError}!void {
        if (gpu.images[@backingInt(id)] == null) std.debug.panic(
            "destroyImage of image {t}, which isn't created",
            .{id},
        );
        gpu.images[@backingInt(id)] = null;
        gpu.send(.{ .destroy_image = @backingInt(id) }, &.{}) catch |e|
            return err.set(gpu.socketExit(e));
    }

    /// The image's frame, for the app to write before drawImage.
    pub fn imageFrame(gpu: *Gpu, comptime id: config.ImageId) *ImageFrame(id) {
        return &@field(gpu.shared.image_frames, @tagName(id));
    }

    /// Has sop draw the image's frame, and waits for its pixels: BGRA rows
    /// packed at its width, width * height * 4 bytes. After a failure the
    /// image takes no draw until it's destroyed and created again.
    pub fn drawImage(
        gpu: *Gpu,
        err: *DrawImageError,
        id: config.ImageId,
        pixels: []u8,
    ) error{DrawImageError}!void {
        const image = if (gpu.images[@backingInt(id)]) |*image| image else std.debug.panic(
            "drawImage of image {t}, which isn't created",
            .{id},
        );
        if (image.failed) std.debug.panic(
            "drawImage of image {t} after its last draw failed, before it's created again",
            .{id},
        );
        const size = @as(usize, image.width) * image.height * 4;
        if (pixels.len != size) std.debug.panic(
            "drawImage of image {t} with {d} bytes for its pixels, not {d}",
            .{ id, pixels.len, size },
        );
        gpu.send(.{ .draw_image = @backingInt(id) }, &.{}) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        gpu.awaitReply() catch |e| return err.set(.{ .sop_exited = gpu.socketExit(e) });
        const reply = vowproto.DrawImageReply.read(&gpu.reader.interface) catch |e|
            return err.set(.{ .sop_exited = gpu.socketExit(e) });
        switch (reply) {
            .success => gpu.reader.interface.readSliceAll(pixels) catch |e|
                return err.set(.{ .sop_exited = gpu.socketExit(e) }),
            .err => |failed| {
                gpu.takeBufferedMessages();
                image.failed = true;
                err.* = failed;
                return error.DrawImageError;
            },
        }
        gpu.takeBufferedMessages();
    }
};

fn parseHeader(byte: u8) vowproto.Header {
    return std.enums.fromInt(vowproto.Header, byte) orelse
        std.debug.panic("sop sent unknown header {d}", .{byte});
}

/// sop, built with the same vow_config.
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
        .{ .base = sop_bytes[interp_end..].ptr, .len = sop_layout.libc_offset - interp_end },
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
    var buf: [linux.DirIterator.min_buf_size]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    var it: linux.DirIterator = .{ .fd = dir, .buf = &buf };
    while (true) switch (it.next()) {
        .entry => |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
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
    err.* = .{ .syscall = .{ .call = call, .object = object, .errno = @backingInt(errno) } };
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

const std = @import("std");
const linux = @import("linux");
const placeholders = @import("placeholders");
const vowproto = @import("vowproto");
const sop_layout = @import("sop_layout");
const test_hooks = @import("test_hooks");
