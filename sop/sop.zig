//! The process that owns the GPU for a vow app. It reads the app's
//! configuration from the memfd at proto.fds.config.

// sop usually shares stderr with the app, so it writes each log line in one
// write, which the app's writes can't land in the middle of, and its panic
// and crash traces through a buffer, in as few writes as it can.

pub const std_options: std.Options = .{
    // main installs it after setting every signal's action, in every build
    // mode, so a crash in a release build prints its trace
    .enable_segfault_handler = false,
    // every level, for the app to pick from with Options.sop_log_level
    .log_level = .debug,
    .logFn = logFn,
};

pub const panic = std.debug.FullPanic(panicFn);

pub const std_options_debug_threaded_io: *std.Io.Threaded = &debug_threaded_io;
var debug_threaded_io: std.Io.Threaded = undefined;

/// sop's debug information is in sop, or stripped from it on purpose, so
/// its traces never look for it in the app's environment or files.
pub fn std_options_elf_debug_info_search_paths(
    exe_path: []const u8,
) std.debug.ElfFile.DebugInfoSearchPaths {
    _ = exe_path;
    return .none;
}

pub const debug = struct {
    pub fn handleSegfault(
        addr: ?usize,
        name: []const u8,
        context: ?std.debug.CpuContextPtr,
    ) noreturn {
        switch (claimCrash()) {
            .claimed => {},
            .nested => std.process.abort(),
            .other_thread => awaitOtherCrash(),
        }
        const stderr = std.debug.lockStderr(&crash_buffer).terminal();
        // like Zig's handler, it prints what it can
        if (addr) |a| {
            stderr.writer.print("{s} at address 0x{x}\n", .{ name, a }) catch {};
        } else {
            stderr.writer.print("{s}\n", .{name}) catch {};
        }
        printThread(stderr.writer) catch {};
        if (context) |c| printContext(stderr, c) else {
            stderr.writer.writeAll("no CPU context to unwind from\n") catch {};
        }
        std.debug.unlockStderr();
        std.process.abort();
    }
};

// sop starts through the system libc's __libc_start_main, as a program
// linked against that libc does, in place of Zig's start code. musl sets up
// program_invocation_name, environ and getauxval only there, and the driver
// uses them.
pub export fn _start() callconv(.naked) noreturn {
    // Unwinders stop at this frame.
    if (builtin.unwind_tables != .none or !builtin.strip_debug_info) asm volatile (switch (builtin.cpu.arch) {
            .x86_64 => ".cfi_undefined %%rip",
            .aarch64 => ".cfi_undefined lr",
            else => @compileError("unsupported arch"),
        });
    // The dynamic linker passes its rtld_fini in rdx on x86_64 and x0 on
    // aarch64.
    asm volatile (switch (builtin.cpu.arch) {
            .x86_64 =>
            \\ xorl %%ebp, %%ebp
            \\ movq %%rdx, %%rsi
            \\ movq %%rsp, %%rdi
            \\ andq $-16, %%rsp
            \\ callq %[startWithLibc:P]
            ,
            .aarch64 =>
            \\ mov fp, #0
            \\ mov lr, #0
            \\ mov x1, x0
            \\ mov x0, sp
            \\ and sp, x0, #-16
            \\ b %[startWithLibc]
            ,
            else => @compileError("unsupported arch"),
        }
        :
        : [startWithLibc] "X" (&startWithLibc),
    );
}

fn startWithLibc(
    stack: [*]usize,
    rtld_fini: ?*const fn () callconv(.c) void,
) callconv(.c) noreturn {
    const argc = stack[0];
    const argv: [*][*:0]u8 = @ptrCast(stack + 1);
    const envp: [*:null]?[*:0]u8 = @ptrCast(argv + argc + 1);
    const env_count = std.mem.len(envp);
    // std finds the vDSO for clock_gettime through the aux vector.
    std.os.linux.elf_aux_maybe = @ptrCast(@alignCast(envp + env_count + 1));
    // std.debug reads the environment through its Io to detect the terminal.
    debug_threaded_io = .init(.failing, .{ .environ = .{ .block = .{ .slice = envp[0..env_count :null] } } });
    _ = __libc_start_main(&libcMain, @intCast(argc), argv, null, null, rtld_fini, stack);
    std.debug.panic("__libc_start_main returned", .{});
}

fn libcMain(
    argc: c_int,
    argv: [*]const [*:0]const u8,
) callconv(.c) c_int {
    // sop's pthread_create gives each driver thread a signal stack, and this
    // gives the main thread one.
    std.Thread.maybeAttachSignalStack();
    // every standard signal's action, and then no signal blocked, whatever sop
    // started with; the real-time signals are libc's and the driver's.
    // test/run_examples checks the result.
    {
        const none = std.os.linux.sigemptyset();
        for (std.enums.values(std.os.linux.SIG)) |sig| {
            const action: std.os.linux.Sigaction = switch (sig) {
                .KILL, .STOP => continue,
                // A terminal sends these to the app's whole process group, and
                // `kill %1` and a systemd stop send TERM to it. sop ends only
                // with the app, at its hang-up or its death, so it destroys its
                // device whenever the app lets it.
                .INT,
                .QUIT,
                .TSTP,
                .HUP,
                .TERM,
                // a log line to a stderr pipe whose reader is gone fails instead,
                // and logFn drops it
                .PIPE,
                => .{
                    .handler = .{ .handler = std.os.linux.SIG.IGN },
                    .mask = none,
                    .flags = 0,
                },
                proto.stack_signal => .{
                    .handler = .{ .sigaction = printStackAndExit },
                    .mask = none,
                    .flags = std.os.linux.SA.SIGINFO | std.os.linux.SA.RESTART | std.os.linux.SA.ONSTACK,
                },
                // Without SA.RESETHAND, a second thread's crash waits for the
                // first's trace, rather than ending sop in the middle of it.
                .SEGV, .ILL, .BUS, .FPE => .{
                    .handler = .{ .sigaction = printCrash },
                    .mask = none,
                    .flags = std.os.linux.SA.SIGINFO | std.os.linux.SA.RESTART | std.os.linux.SA.ONSTACK,
                },
                // a driver's assert raises it
                .ABRT => .{
                    .handler = .{ .sigaction = printAbort },
                    .mask = none,
                    .flags = std.os.linux.SA.SIGINFO | std.os.linux.SA.ONSTACK,
                },
                else => .{
                    .handler = .{ .handler = std.os.linux.SIG.DFL },
                    .mask = none,
                    .flags = 0,
                },
            };
            switch (std.os.linux.errno(std.os.linux.sigaction(sig, &action, null))) {
                .SUCCESS => {},
                else => |e| errExit("sigaction of signal {d} failed, errno {d}", .{
                    @backingInt(sig),
                    @backingInt(e),
                }),
            }
        }
        switch (pthread_once(&thread_signal_stacks_once, &initThreadSignalStacks)) {
            0 => {},
            else => |e| errExit("pthread_once failed, errno {d}", .{e}),
        }
        switch (std.os.linux.errno(std.os.linux.sigprocmask(
            std.os.linux.SIG.SETMASK,
            &none,
            null,
        ))) {
            .SUCCESS => {},
            else => |e| errExit("sigprocmask failed, errno {d}", .{@backingInt(e)}),
        }
    }
    var args = (std.process.Args{ .vector = argv[0..@intCast(argc)] }).iterate();
    _ = args.skip();
    // a whole message, the largest a GetSupportedModifiers reply, of 8 bytes
    // a modifier; it never reads Wayland's
    var x11_read_buffer: [4096]u8 = undefined;
    // a frame's requests are about 112 bytes
    const x11_write_buffer_size = 256;
    // a frame's requests are 52 bytes
    const wayland_write_buffer_size = 64;
    const display_write_buffer_size = @max(x11_write_buffer_size, wayland_write_buffer_size);
    var display_write_buffer: [display_write_buffer_size]u8 = undefined;
    const config = mapConfig();
    const shared_memory = blk: {
        const seals = std.os.linux.fcntl(proto.fds.shared, std.os.linux.F.GET_SEALS, 0);
        switch (std.os.linux.errno(seals)) {
            .SUCCESS => {},
            else => |e| errExit("fcntl F_GET_SEALS of the shared memfd failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        const wanted = std.os.linux.F.SEAL_GROW | std.os.linux.F.SEAL_SHRINK;
        if (seals & wanted != wanted) errExit(
            "the shared memfd has seals 0x{x}, which leave it resizable",
            .{seals},
        );
        const size = switch (linux.fileSize(proto.fds.shared)) {
            .size => |size| size,
            .errno => |e| errExit("statx of the shared memfd failed, errno {d}", .{e}),
        };
        if (size != config.layout.size) errExit(
            "the app's shared memory is {d} bytes, but its configuration lays out {d}",
            .{ size, config.layout.size },
        );
        // writable for the flags sop sets and clears
        break :blk switch (linux.mmap(.shared_rw, proto.fds.shared, config.layout.size)) {
            .mapped => |mapped| mapped,
            .errno => |e| errExit("mmap of the shared memfd failed, errno {d}", .{e}),
        };
    };
    const level_arg = args.next() orelse
        errExit("missing the log level on the command-line", .{});
    log_level = std.meta.stringToEnum(std.log.Level, level_arg) orelse
        errExit("invalid log level on command-line '{s}'", .{level_arg});
    const display_arg = args.next() orelse
        errExit("missing the display, x11, wayland or headless, on the command-line", .{});
    var state: State = .{
        .config = config,
        .shared = config.shared(shared_memory),
        .arrays = .map(&config, shared_memory),
        .display = if (std.mem.eql(u8, display_arg, "x11")) .{ .x11 = .{
            .reader = .init(proto.fds.display, &x11_read_buffer),
            .writer = .init(proto.fds.display, &display_write_buffer, .{ .drain = .sendmsg }),
            .sink = undefined,
            .source = undefined,
            .ids = x11.IdRange.init(
                @fromBackingInt(numberArg(u32, &args, "X11 resource id base")),
                @fromBackingInt(numberArg(u32, &args, "X11 resource id mask")),
            ) catch errExit("invalid X11 resource ids on the command-line", .{}),
            .depth = x11.Depth.init(numberArg(u8, &args, "X11 depth")) orelse
                errExit("invalid X11 depth on the command-line", .{}),
            .shm_opcode = numberArg(u8, &args, "MIT-SHM opcode"),
            .present_opcode = numberArg(u8, &args, "Present opcode"),
            .dri3 = dri3Arg(&args),
            .root = @fromBackingInt(numberArg(u32, &args, "X11 root window")),
            .serial = serial: {
                const base = numberArg(u32, &args, "X11 Present serial base");
                if (base & serial_count_mask != 0) errExit(
                    "invalid X11 Present serial base on command-line {d}",
                    .{base},
                );
                break :serial base;
            },
        } } else if (std.mem.eql(u8, display_arg, "wayland")) .{ .wayland = .{
            .writer = .init(proto.fds.display, &display_write_buffer, .{ .drain = .sendmsg }),
        } } else if (std.mem.eql(u8, display_arg, "headless"))
            .headless
        else
            errExit("invalid display on command-line '{s}'", .{display_arg}),
    };
    if (state.display == .wayland) {
        state.display_device = .fromDevT(numberArg(u64, &args, "Wayland main device"));
        if (state.display_device) |device| {
            log.info("the compositor renders with DRM device {d}:{d}", .{
                device.major,
                device.minor,
            });
        } else log.info("the compositor didn't say which GPU it renders with", .{});
    }
    if (args.next()) |arg| errExit("extra argument on command-line '{s}'", .{arg});
    switch (state.display) {
        .x11 => |*connection| {
            connection.sink = .{ .writer = &connection.writer.interface };
            connection.source = .initAfterSetup(&connection.reader.interface);
            const id_count = state.config.windows.len *
                X11.WindowIds.count(state.config.window_buffering.count(u8));
            if (id_count != 0 and connection.ids.add(@intCast(id_count - 1)) == null) errExit(
                "the X server gave sop too few ids for its {d} windows, which take {d}",
                .{ state.config.windows.len, id_count },
            );
            if (connection.dri3) |dri3| {
                if (!dri3.modifiers) log.info(
                    "the X server has no DRI3 1.2, which takes dma-bufs with modifiers",
                    .{},
                );
                connection.sendDri3Open(state.shared.status, dri3.opcode);
            } else log.info("the X server has no DRI3", .{});
        },
        .wayland, .headless => {},
    }

    // vow's dup2s onto these cleared it. So a process the driver starts can't
    // hold the socket open after sop exits, which is how the app sees sop
    // exit, or anything else of sop's.
    linux.close(.memfd, proto.fds.exe);
    linux.setCloexec(proto.fds.socket);
    if (state.display != .headless) linux.setCloexec(proto.fds.display);
    linux.setCloexec(proto.fds.frame_eventfd);
    linux.setCloexec(proto.fds.config);
    linux.setCloexec(proto.fds.shared);
    for (0..config.windows.len + config.images.len) |index| {
        linux.setCloexec(proto.fds.window_base + @as(std.os.linux.fd_t, @intCast(index)));
    }

    var read_buffer: [proto.request_buffer_size]u8 = undefined;
    var write_buffer: [proto.reply_buffer_size]u8 = undefined;
    var reader: linux.FdReader = .init(proto.fds.socket, &read_buffer);
    var writer: linux.FdWriter = .init(proto.fds.socket, &write_buffer, .{ .drain = .sendmsg });
    // sop's start ends here, or with the X server's reply to DRI3 Open
    if (!state.waitingOnX11()) returnFromOperating(&state, &writer);
    main: while (true) {
        // the app's next request waits for the X server's reply to the last,
        // which finishes it
        parse: while (!state.waitingOnX11()) switch (proto.Request.parse(
            reader.interface.buffered(),
        )) {
            .complete => |parsed| {
                reader.interface.toss(parsed.size);
                const request = std.meta.activeTag(parsed.request);
                switch (state.shared.status.owner.load(.acquire)) {
                    .request, .request_return_wanted => {},
                    else => |owner| exitApiMisuse(
                        "the request {t} while vow has sop {f}, not claimed for a request",
                        .{ request, owner },
                    ),
                }
                storeOperationAlways(&state, .request, @backingInt(request));
                if (proto.Request.replies(request)) {
                    writeHeader(&writer, .ofRequest(.ack, request));
                    flush(&writer);
                }
                switch (parsed.request) {
                    .load_vulkan => loadVulkan(&state, &writer),
                    .alloc_device_list => allocDeviceList(&state, &writer),
                    .dealloc_device_list => deallocDeviceList(&state),
                    .create_device => |create| createDevice(&state, &writer, &reader, create),
                    .destroy_device => destroyDevice(&state, &writer),
                    .attach_window => |window| attachWindow(&state, &writer, window),
                    .detach_window => |index| detachWindow(&state, &writer, index, .{}),
                    .detach_destroyed_window => |index| detachWindow(
                        &state,
                        &writer,
                        index,
                        .{ .destroyed = true },
                    ),
                    .resize_window => |resize| resizeWindow(&state, &writer, resize),
                    .window_buffers => |set| windowBuffers(&state, &writer, set),
                    .window_images => |index| windowImages(&state, &writer, index),
                    .window_frames => |index| windowFrames(&state, &writer, index),
                    .create_image => |image| createImage(&state, &writer, image),
                    .destroy_image => |index| destroyImage(&state, &writer, index),
                    .draw_image => |index| drawImage(&state, &writer, index),
                }
                if (!state.waitingOnX11()) releaseRequest(&state, &writer);
            },
            .incomplete => break :parse,
        };
        const poll_count = PollList.fill(&state);
        switch (linux.poll(state.arrays.poll_fds[0..poll_count], -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{e}),
        }
        // with the X server's reply to come, sop is still in a request or its
        // start
        if (!state.waitingOnX11()) while (true) {
            switch (state.shared.status.owner.load(.acquire)) {
                .idle => if (state.shared.status.owner.cmpxchgStrong(
                    .idle,
                    .operating,
                    .acq_rel,
                    .acquire,
                ) == null) break,
                // vow claimed sop first, and sends the request now, which
                // parse takes
                .request, .request_return_wanted => {
                    readClaimedRequest(&state, &reader);
                    continue :main;
                },
                else => |owner| errExit("vow has sop {f} as sop leaves its main loop", .{owner}),
            }
        };
        fds: for (
            state.arrays.poll_fds[0..poll_count],
            state.arrays.poll_owners[0..poll_count],
        ) |fd, owner| {
            if (fd.revents == 0) continue;
            const index = owner.index;
            switch (owner.kind) {
                .window => {
                    storeOperation(&state, .finish_frame, index);
                    checkSyncFileRevents(fd, "a frame's");
                    const loaded = &state.load_state.device_loaded;
                    finishGpuFrame(&state, &writer, loaded, loaded.lists.windows.get(index));
                },
                .image => {
                    storeOperation(&state, .finish_image_draw, index);
                    checkSyncFileRevents(fd, "an image's");
                    const loaded = &state.load_state.device_loaded;
                    finishImageDraw(&writer, loaded, loaded.lists.images.get(index));
                },
                .retired_window => {
                    storeOperation(&state, .free_retired_window, index);
                    checkSyncFileRevents(fd, "a window's retired renderer's");
                    const loaded = &state.load_state.device_loaded;
                    const retired = &loaded.lists.retired_windows;
                    freeRetiredRenderer(loaded, retired, retired.get(index));
                    // the window may have been detached since
                    if (loaded.lists.windows.contains(index)) {
                        drawPendingFrame(&state, &writer, loaded, loaded.lists.windows.get(index));
                    }
                },
                .retired_image => {
                    storeOperation(&state, .free_retired_image, index);
                    checkSyncFileRevents(fd, "an image's retired renderer's");
                    const loaded = &state.load_state.device_loaded;
                    const retired = &loaded.lists.retired_images;
                    freeRetiredRenderer(loaded, retired, retired.get(index));
                },
                .display => {
                    storeOperation(&state, .display_messages, 0);
                    state.display.x11.receive();
                    takeX11Messages(&state, &writer);
                },
                .release_eventfd => {
                    if (fd.revents != std.os.linux.POLL.IN) errExit(
                        "poll gave the release eventfd revents 0x{x}",
                        .{fd.revents},
                    );
                    storeOperation(&state, .read_release_eventfd, 0);
                    switch (linux.eventfd.take(fd.fd)) {
                        .value => drawReleasedFrames(&state, &writer),
                        .errno => |e| errExit("eventfd read failed, errno {d}", .{e}),
                    }
                },
                // a hang-up or an error reads as one too
                .socket => {
                    // one read, of what the app has sent so far
                    // vow sends only to a sop it claimed, so this is the app
                    // hanging up, or a request parse takes as misuse
                    reader.interface.fillMore() catch |e| hangUp(&state, &reader, e);
                    break :fds;
                },
                .frame_eventfd => {
                    if (fd.revents != std.os.linux.POLL.IN) errExit(
                        "poll gave the frame eventfd revents 0x{x}",
                        .{fd.revents},
                    );
                    // the frames it was written for can be taken already, and
                    // the returned header has to name an operation
                    storeOperation(&state, .read_frame_eventfd, 0);
                    switch (linux.eventfd.take(proto.fds.frame_eventfd)) {
                        .value => {
                            if (state.display == .wayland) drawReleasedFrames(&state, &writer);
                            takeFrames(&state, &writer);
                        },
                        .errno => |e| errExit("eventfd read failed, errno {d}", .{e}),
                    }
                },
            }
        }
        // back in the main loop, unless the X server's reply is still to finish
        // the request or sop's start
        if (!state.waitingOnX11()) switch (state.shared.status.owner.load(.acquire)) {
            .idle => {},
            .request, .request_return_wanted => releaseRequest(&state, &writer),
            .operating, .operating_return_wanted => returnFromOperating(&state, &writer),
            _ => |owner| errExit("vow has sop {f} at the end of its main loop", .{owner}),
        };
    }
}

/// For vow to time and log, when it waits for sop to return. While sop serves a
/// request, which can take the X server's reply, what else it does is the
/// request's, so the record keeps the request, which sop's reply and released
/// name. The start, which can take the X server's reply to DRI3 Open, keeps
/// its record the same way.
fn storeOperation(state: *State, kind: proto.Operation.Kind, index: usize) void {
    switch (state.shared.status.owner.load(.acquire)) {
        .request, .request_return_wanted => return,
        else => {},
    }
    if (state.shared.status.operation.load(.monotonic).kind == .start) return;
    storeOperationAlways(state, kind, index);
}

fn storeOperationAlways(state: *State, kind: proto.Operation.Kind, index: usize) void {
    state.shared.status.operation_since_ns.store(monotonicNs(), .monotonic);
    state.shared.status.operation.store(.{ .kind = kind, .index = @intCast(index) }, .release);
}

/// A flag of vow's in the shared memory, named what.
fn isSet(flag: proto.Flag, comptime what: []const u8) bool {
    return switch (flag) {
        .clear => false,
        .set => true,
        _ => errExit("vow wrote {d} to a window's {s} flag", .{ @backingInt(flag), what }),
    };
}

/// The request sop serves, from its operation record.
fn servedRequest(state: *const State) proto.RequestTag {
    const operation = state.shared.status.operation.load(.monotonic);
    if (operation.kind != .request) errExit("sop replied while {f}", .{operation});
    // sop stored a request's tag, so only a write by vow makes it another
    return std.enums.fromInt(proto.RequestTag, operation.index) orelse errExit(
        "the shared memory's operation record holds request {d}, which is no request",
        .{operation.index},
    );
}

fn writeHeader(writer: *linux.FdWriter, header: proto.Header) void {
    writer.interface.writeByte(@bitCast(header)) catch writeFailed(writer);
}

fn monotonicNs() u64 {
    var time: std.os.linux.timespec = undefined;
    switch (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &time))) {
        .SUCCESS => {},
        else => |e| errExit("clock_gettime failed, errno {d}", .{@backingInt(e)}),
    }
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// Back in the main loop from operations of sop's own, and tells vow if it's
/// waiting.
fn returnFromOperating(state: *State, writer: *linux.FdWriter) void {
    const last = state.shared.status.operation.load(.monotonic).kind;
    storeOperationAlways(state, .idle, 0);
    // vow wants the returned event once it moves operating on
    if (state.shared.status.owner.cmpxchgStrong(.operating, .idle, .acq_rel, .acquire)) |owner| {
        if (owner != .operating_return_wanted) errExit("vow has sop {f}, which operated", .{owner});
        state.shared.status.owner.store(.idle, .release);
        writeHeader(writer, .returnedFrom(last));
        flush(writer);
    }
}

/// Once sop served the request it was claimed for.
fn releaseRequest(state: *State, writer: *linux.FdWriter) void {
    const request = servedRequest(state);
    storeOperationAlways(state, .idle, 0);
    switch (state.shared.status.owner.swap(.idle, .acq_rel)) {
        .request => {},
        .request_return_wanted => {
            writeHeader(writer, .ofRequest(.released, request));
            flush(writer);
        },
        else => |owner| errExit("vow has sop {f}, which served a request", .{owner}),
    }
}

/// vow claimed sop for a request, which comes right after.
fn readClaimedRequest(state: *State, reader: *linux.FdReader) void {
    while (proto.Request.parse(reader.interface.buffered()) == .incomplete) {
        reader.interface.fillMore() catch |e| hangUp(state, reader, e);
    }
}

fn hangUp(state: *State, reader: *linux.FdReader, e: error{ ReadFailed, EndOfStream }) noreturn {
    switch (e) {
        // the app exited or called Gpu.deinit
        error.EndOfStream => {},
        error.ReadFailed => switch (reader.errno) {
            // the same, with what sop sent still unread
            .CONNRESET => {},
            else => |errno| errExit("read from the app failed, errno {d}", .{errno}),
        },
    }
    if (reader.interface.bufferedLen() != 0) errExit("the app hung up mid request", .{});
    storeOperationAlways(state, .hang_up, 0);
    switch (state.load_state) {
        .init, .vulkan_loaded => {},
        .device_loaded => |*loaded| for (loaded.lists.windows.items) |*window| {
            if (window.frame == .pending) log.info("window {s}'s frame never drew: {s}", .{
                state.config.name(.window, window.index),
                pendingReason(loaded, window),
            });
        },
    }
    freeVulkanAtHangUp(state);
    state.shared.status.driver_step.store(.exit, .monotonic);
    exit(.success);
}

/// Maps the app's configuration and checks it.  The memfd's seals keep it
/// unchanged after the check.
fn mapConfig() proto.ConfigView {
    const seals = std.os.linux.fcntl(proto.fds.config, std.os.linux.F.GET_SEALS, 0);
    switch (std.os.linux.errno(seals)) {
        .SUCCESS => {},
        else => |e| errExit("fcntl F_GET_SEALS of the configuration's memfd failed, errno {d}", .{
            @backingInt(e),
        }),
    }
    const wanted = std.os.linux.F.SEAL_WRITE | std.os.linux.F.SEAL_GROW |
        std.os.linux.F.SEAL_SHRINK;
    if (seals & wanted != wanted) errExit(
        "the configuration's memfd has seals 0x{x}, which leave it writable or resizable",
        .{seals},
    );
    const size = switch (linux.fileSize(proto.fds.config)) {
        .size => |size| size,
        .errno => |e| errExit("statx of the configuration's memfd failed, errno {d}", .{e}),
    };
    // mmap refuses 0 bytes; ConfigView.init checks any other size
    if (size == 0) errExit("{f}", .{proto.ConfigError{ .small = size }});
    // kernels before 6.7 refuse to map a write-sealed memfd shared, even
    // read-only, when it was opened for writing
    const memory = switch (linux.mmap(.private_read, proto.fds.config, size)) {
        .mapped => |mapped| mapped,
        .errno => |e| errExit("mmap of the configuration's memfd failed, errno {d}", .{e}),
    };
    var err: proto.ConfigError = undefined;
    return proto.ConfigView.init(memory, &err) catch errExit("{f}", .{err});
}

/// The arrays the configuration sizes, all in one mapping that sop makes at
/// start and keeps until it exits.
const Arrays = struct {
    lists: State.Lists.Memory,
    /// X11: each window's memfd's size, which only grows, since a renderer
    /// retired while the GPU may still copy into it imports the memory up to
    /// its own size.
    x11_memfd_sizes: []u32,
    /// X11: each window's pixmaps.  Window i's start at i times the window
    /// buffering's count.
    x11_pixmaps: []X11.Pixmap,
    /// Wayland, with explicit sync: each window's images' timelines.  Window
    /// i's start at i times the window buffering's count.
    timelines: []Timeline,
    /// Two spans per window, one for its renderer and one for its retired
    /// renderer.  Each span holds the window buffering's count of images,
    /// and window i's spans start at span 2 * i.
    dmabuf_images: []Renderer.DmabufImage,
    linear_images: []Renderer.LinearImage,
    poll_fds: []std.os.linux.pollfd,
    poll_owners: []PollList.Owner,
    /// Every window's frame, then every image's, in the shared memory.
    frames: []proto.Frame,
    buffer_offsets: []usize,
    pipelines: []vk.Pipeline,
    textures: []Resources.Texture,
    samplers: []vk.Sampler,
    image_infos: []vk.DescriptorImageInfo,
    sampler_infos: []vk.DescriptorImageInfo,
    texture_barriers: []vk.ImageMemoryBarrier,

    /// count Ts at offset in the mapping.
    fn Span(comptime T: type) type {
        return struct {
            offset: usize,
            count: usize,

            /// Places it after size bytes, and adds its own size to size.
            fn init(size: *usize, count: usize) @This() {
                const offset = std.mem.alignForward(usize, size.*, @alignOf(T));
                size.* = offset + @sizeOf(T) * count;
                return .{ .offset = offset, .count = count };
            }

            /// Uninitialized.
            fn at(span: @This(), base: [*]u8) []T {
                const items: [*]T = @ptrCast(@alignCast(base + span.offset));
                return items[0..span.count];
            }
        };
    }

    fn map(
        config: *const proto.ConfigView,
        shared_memory: []align(std.heap.page_size_min) u8,
    ) Arrays {
        var size: usize = 0;
        const poll_capacity = PollList.capacity(config.windows.len, config.images.len);
        const windows: Packed(State.Window).Layout = .init(&size, config.windows.len);
        const images: Packed(State.Image).Layout = .init(&size, config.images.len);
        const retired_windows: Packed(State.RetiredRenderer).Layout =
            .init(&size, config.windows.len);
        const retired_images: Packed(State.RetiredRenderer).Layout =
            .init(&size, config.images.len);
        const x11_memfd_sizes: Span(u32) = .init(&size, config.windows.len);
        const window_images = config.windows.len * config.window_buffering.count(u8);
        const x11_pixmaps: Span(X11.Pixmap) = .init(&size, window_images);
        const timelines: Span(Timeline) = .init(&size, window_images);
        const dmabuf_images: Span(Renderer.DmabufImage) = .init(&size, 2 * window_images);
        const linear_images: Span(Renderer.LinearImage) = .init(&size, 2 * window_images);
        const poll_fds: Span(std.os.linux.pollfd) = .init(&size, poll_capacity);
        const poll_owners: Span(PollList.Owner) = .init(&size, poll_capacity);
        const frames: Span(proto.Frame) =
            .init(&size, config.windows.len + config.images.len);
        const buffer_offsets: Span(usize) = .init(&size, config.buffers.len);
        const pipelines: Span(vk.Pipeline) = .init(&size, config.pipelines.len);
        const textures: Span(Resources.Texture) = .init(&size, config.textures.len);
        const samplers: Span(vk.Sampler) = .init(&size, config.samplers.len);
        const image_infos: Span(vk.DescriptorImageInfo) = .init(&size, config.textures.len);
        const sampler_infos: Span(vk.DescriptorImageInfo) = .init(&size, config.samplers.len);
        const texture_barriers: Span(vk.ImageMemoryBarrier) = .init(&size, config.textures.len);
        // mmap refuses 0 bytes, but poll_fds always has room for the socket
        const address = std.os.linux.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        switch (std.os.linux.errno(address)) {
            .SUCCESS => {},
            else => |e| errExit("mmap of {d} bytes for sop's arrays failed, errno {d}", .{
                size,
                @backingInt(e),
            }),
        }
        const base: [*]u8 = @ptrFromInt(address);
        return .{
            .lists = .{
                .base = base,
                .windows = windows,
                .images = images,
                .retired_windows = retired_windows,
                .retired_images = retired_images,
            },
            .x11_memfd_sizes = zeroed(u32, x11_memfd_sizes.at(base)),
            .x11_pixmaps = x11_pixmaps.at(base),
            .timelines = timelines.at(base),
            .dmabuf_images = dmabuf_images.at(base),
            .linear_images = linear_images.at(base),
            .frames = mapFrames(frames.at(base), config, shared_memory),
            .buffer_offsets = bufferOffsets(buffer_offsets.at(base), config.buffers),
            // the rest are written before they're read
            .poll_fds = poll_fds.at(base),
            .poll_owners = poll_owners.at(base),
            .pipelines = pipelines.at(base),
            .textures = textures.at(base),
            .samplers = samplers.at(base),
            .image_infos = image_infos.at(base),
            .sampler_infos = sampler_infos.at(base),
            .texture_barriers = texture_barriers.at(base),
        };
    }

    fn mapFrames(
        uninitialized: []proto.Frame,
        config: *const proto.ConfigView,
        shared_memory: []align(std.heap.page_size_min) u8,
    ) []proto.Frame {
        config.mapFrames(shared_memory.ptr, uninitialized);
        return uninitialized;
    }

    fn bufferOffsets(uninitialized: []usize, buffers: []const proto.Config.Buffer) []usize {
        var offset: usize = 0;
        for (uninitialized, buffers) |*buffer_offset, buffer| {
            buffer_offset.* = offset;
            offset += proto.bufferSpan(buffer.size);
        }
        return uninitialized;
    }
};

fn zeroed(comptime T: type, slice: []T) []T {
    @memset(slice, std.mem.zeroes(T));
    return slice;
}

/// The live windows, images or retired renderers of one kind, packed at the
/// front so that loops visit only the ones in use.
fn Packed(comptime T: type) type {
    return struct {
        /// In no order, with room after them for positions.len in all.
        items: []T,
        /// Each item's position in items, by its configuration index, or
        /// absent.
        positions: []u32,

        const absent = std.math.maxInt(u32);

        const Layout = struct {
            items: Arrays.Span(T),
            positions: Arrays.Span(u32),

            fn init(size: *usize, capacity: usize) Layout {
                return .{ .items = .init(size, capacity), .positions = .init(size, capacity) };
            }
        };

        fn init(layout: Layout, base: [*]u8) @This() {
            const positions = layout.positions.at(base);
            @memset(positions, absent);
            return .{ .items = layout.items.at(base)[0..0], .positions = positions };
        }

        fn contains(list: *const @This(), index: u32) bool {
            return list.positions[index] != absent;
        }

        /// The item at index, which must be live.
        fn get(list: *const @This(), index: u32) *T {
            const position = list.positions[index];
            std.debug.assert(position != absent);
            return &list.items[position];
        }

        fn add(list: *@This(), item: T) void {
            std.debug.assert(list.items.len < list.positions.len);
            std.debug.assert(list.positions[item.index] == absent);
            list.items.len += 1;
            list.items[list.items.len - 1] = item;
            list.positions[item.index] = @intCast(list.items.len - 1);
        }

        /// Moves the last item into the removed one's place.
        fn remove(list: *@This(), item: *T) void {
            const position: u32 = @intCast(item - list.items.ptr);
            std.debug.assert(list.positions[item.index] == position);
            list.positions[item.index] = absent;
            const last = list.items[list.items.len - 1];
            list.items.len -= 1;
            if (position == list.items.len) return;
            item.* = last;
            list.positions[last.index] = position;
        }

        fn clear(list: *@This()) void {
            for (list.items) |item| list.positions[item.index] = absent;
            list.items.len = 0;
        }
    };
}

/// The main loop's poll fds, only those in use, each with what it's for.
const PollList = struct {
    /// One for each window, image and retired renderer the configuration
    /// allows, plus the display, the release eventfd, the socket and the
    /// frame eventfd.
    fn capacity(window_count: usize, image_count: usize) usize {
        return 2 * (window_count + image_count) + 4;
    }

    const Owner = struct { kind: Kind, index: u32 };

    /// In the order they're handled.
    const Kind = enum {
        window,
        image,
        retired_window,
        retired_image,
        display,
        release_eventfd,
        socket,
        frame_eventfd,
    };

    /// Writes the fds to poll into Arrays' poll_fds and poll_owners, and
    /// returns how many it wrote.
    fn fill(state: *const State) usize {
        var count: usize = 0;
        const loaded = switch (state.load_state) {
            .init, .vulkan_loaded => null,
            .device_loaded => |*loaded| loaded,
        };
        if (loaded) |device_loaded| {
            const lists = &device_loaded.lists;
            for (lists.windows.items) |*window| switch (window.frame) {
                .on_gpu => |on_gpu| {
                    add(&state.arrays, &count, on_gpu.sync_file, .window, window.index);
                },
                .idle, .pending, .failed => {},
            };
            for (lists.images.items) |*image| switch (image.draw) {
                .on_gpu => |sync_file| add(&state.arrays, &count, sync_file, .image, image.index),
                .none, .drawn, .failed => {},
            };
            for (lists.retired_windows.items) |*retired| {
                add(&state.arrays, &count, retired.syncFile(), .retired_window, retired.index);
            }
            for (lists.retired_images.items) |*retired| {
                add(&state.arrays, &count, retired.syncFile(), .retired_image, retired.index);
            }
        }
        if (state.display == .x11) add(&state.arrays, &count, proto.fds.display, .display, 0);
        if (loaded) |device_loaded| if (device_loaded.device.drm) |*drm| {
            add(&state.arrays, &count, drm.release_eventfd, .release_eventfd, 0);
        };
        add(&state.arrays, &count, proto.fds.socket, .socket, 0);
        add(&state.arrays, &count, proto.fds.frame_eventfd, .frame_eventfd, 0);
        return count;
    }

    fn add(
        arrays: *const Arrays,
        count: *usize,
        fd: std.os.linux.fd_t,
        kind: Kind,
        index: u32,
    ) void {
        arrays.poll_fds[count.*] = .{ .fd = fd, .events = std.os.linux.POLL.IN, .revents = 0 };
        arrays.poll_owners[count.*] = .{ .kind = kind, .index = index };
        count.* += 1;
    }
};

fn checkSyncFileRevents(fd: std.os.linux.pollfd, what: []const u8) void {
    if (fd.revents != std.os.linux.POLL.IN) errExit(
        "poll gave {s} sync file revents 0x{x}",
        .{ what, fd.revents },
    );
}

/// Which of a renderer's submits, and when, from 1.
const Submit = struct {
    number: u64,
    at: linux.MonoInstant(.MONOTONIC),
};

/// Waits for the fence, after its work's sync file fired if it has one.
/// NVIDIA times out work the GPU doesn't finish, failing its sync file with
/// ETIMEDOUT, but can leave the fence unsignaled with no device loss, so a
/// fence still unsignaled then is waited on only once the sync file says the
/// work finished, and sop exits if it says it failed.
fn waitFenceAfter(
    device: *const State.Device,
    fence: vk.Fence,
    sync_file: ?std.os.linux.fd_t,
    what: []const u8,
    submit: ?Submit,
) vk.Result {
    const wait = device.vkd.dispatch.vkWaitForFences.?;
    const result = result: {
        if (sync_file) |fd| switch (wait(device.handle, 1, &.{fence}, .true, 0)) {
            .timeout => checkSyncFileStatus(fd, what, submit),
            else => |result| break :result result,
        };
        break :result wait(device.handle, 1, &.{fence}, .true, std.math.maxInt(u64));
    };
    if (result == .error_device_lost) {
        var buffer: [128]u8 = undefined;
        logDeviceFault(device, if (submit) |s| std.fmt.bufPrint(
            &buffer,
            "the wait for {s} submit {d}, {d} ms after it,",
            .{
                what,
                s.number,
                s.at.elapsedNs(linux.MonoInstant(.MONOTONIC).now()) / std.time.ns_per_ms,
            },
        ) catch unreachable else std.fmt.bufPrint(
            &buffer,
            "the wait for {s} work",
            .{what},
        ) catch unreachable);
    }
    return result;
}

/// Why the driver says the device was lost, with sop's pid, which some
/// kernel drivers name in their log of the fault, such as NVIDIA's Xid lines.
fn logDeviceFault(device: *const State.Device, found_by: []const u8) void {
    log.err("{s} found the device lost; sop's pid is {d}", .{
        found_by,
        std.os.linux.getpid(),
    });
    if (!device.device_fault) {
        return log.err("the driver has no VK_EXT_device_fault to say why", .{});
    }
    const get = device.vkd.dispatch.vkGetDeviceFaultInfoEXT.?;
    var counts: vk.DeviceFaultCountsEXT = .{};
    // NVIDIA's fails with error_unknown for a device that isn't lost, as
    // under the test layer. The log says so, and the recovery goes on.
    switch (get(device.handle, &counts, null)) {
        .success => {},
        else => |result| return log.err(
            "vkGetDeviceFaultInfoEXT for its counts failed with {f}",
            .{proto.fmtVkResult(result)},
        ),
    }
    const address_count = counts.address_info_count;
    const vendor_count = counts.vendor_info_count;
    var addresses: [16]vk.DeviceFaultAddressInfoEXT = undefined;
    var vendors: [16]vk.DeviceFaultVendorInfoEXT = undefined;
    counts.address_info_count = @min(address_count, addresses.len);
    counts.vendor_info_count = @min(vendor_count, vendors.len);
    counts.vendor_binary_size = 0;
    var info: vk.DeviceFaultInfoEXT = .{
        // NVIDIA 580.196.07 sometimes leaves it unwritten
        .description = @splat(0),
        .p_address_infos = @ptrCast(&addresses),
        .p_vendor_infos = @ptrCast(&vendors),
    };
    switch (get(device.handle, &counts, &info)) {
        .success, .incomplete => {},
        else => |result| return log.err(
            "vkGetDeviceFaultInfoEXT failed with {f}",
            .{proto.fmtVkResult(result)},
        ),
    }
    // NVIDIA 580.196.07's is empty for the device it loses now and then in a
    // process's first GPU work
    log.err("VK_EXT_device_fault: '{s}', {d} addresses, {d} vendor reports", .{
        std.mem.sliceTo(&info.description, 0),
        address_count,
        vendor_count,
    });
    for (addresses[0..counts.address_info_count]) |address| log.err(
        "  {s} address 0x{x}, to within 0x{x}",
        .{
            std.enums.tagName(vk.DeviceFaultAddressTypeKHR, address.address_type) orelse
                "unknown",
            address.reported_address,
            address.address_precision,
        },
    );
    if (address_count > addresses.len) {
        log.err("  and {d} more addresses", .{address_count - addresses.len});
    }
    for (vendors[0..counts.vendor_info_count]) |vendor| log.err(
        "  {s}: code 0x{x}, data 0x{x}",
        .{
            std.mem.sliceTo(&vendor.description, 0),
            vendor.vendor_fault_code,
            vendor.vendor_fault_data,
        },
    );
    if (vendor_count > vendors.len) {
        log.err("  and {d} more vendor reports", .{vendor_count - vendors.len});
    }
}

/// For work whose fence is still unsignaled.
fn checkSyncFileStatus(sync_file: std.os.linux.fd_t, what: []const u8, submit: ?Submit) void {
    var info = std.mem.zeroes(SyncFileInfo);
    const rc = std.os.linux.ioctl(
        sync_file,
        std.os.linux.IOCTL.IOWR('>', 4, SyncFileInfo),
        @intFromPtr(&info),
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| errExit(
            "SYNC_IOC_FILE_INFO of {s} sync file failed, errno {d}",
            .{ what, @backingInt(e) },
        ),
    }
    switch (info.status) {
        1 => {},
        0 => errExit("{s} sync file fired, but says it's still pending", .{what}),
        else => |status| if (status < 0) {
            const s = submit orelse errExit(
                "the GPU failed {s} work: its fence is unsignaled, and its sync file " ++
                    "fired with errno {d}",
                .{ what, -status },
            );
            errExit(
                "the GPU failed {s} work, submit {d}: {d} ms after the submit its fence " ++
                    "is unsignaled, and its sync file fired with errno {d}",
                .{
                    what,
                    s.number,
                    s.at.elapsedNs(linux.MonoInstant(.MONOTONIC).now()) / std.time.ns_per_ms,
                    -status,
                },
            );
        } else errExit("{s} sync file has status {d}", .{ what, status }),
    }
}

/// struct sync_file_info, of linux/sync_file.h.
const SyncFileInfo = extern struct {
    name: [32]u8,
    /// 1 signaled, 0 pending, or a negative errno.
    status: i32,
    flags: u32,
    num_fences: u32,
    pad: u32,
    sync_fence_info: u64,
};

const State = struct {
    config: proto.ConfigView,
    shared: proto.Shared,
    display: union(enum) { x11: X11, wayland: Wayland, headless },
    arrays: Arrays,
    load_state: union(enum) {
        init,
        vulkan_loaded: Vulkan,
        device_loaded: Loaded,
    } = .init,
    device_list: ?DeviceList = null,
    /// The display server's GPU, the one dma-bufs need. Null when it doesn't
    /// say, and headless.
    display_device: ?DrmDevice = null,

    fn waitingOnX11(state: *const State) bool {
        return switch (state.display) {
            .x11 => |*connection| connection.round_trip != null,
            .wayland, .headless => false,
        };
    }

    const RetiredRenderer = struct {
        /// Its window's or image's configuration index.
        index: u32,
        renderer: Renderer,
        done: Done,

        const Done = union(enum) {
            /// Its frame's sync file.
            frame: std.os.linux.fd_t,
            /// For a frame that gave none.
            marker: Marker,
        };

        fn syncFile(retired: *const RetiredRenderer) std.os.linux.fd_t {
            return switch (retired.done) {
                .frame => |sync_file| sync_file,
                .marker => |*marker| marker.sync_file,
            };
        }

        /// Once its sync file is readable, or the device is idle.
        fn deinit(retired: *const RetiredRenderer, device: *const State.Device) void {
            switch (retired.done) {
                .frame => |sync_file| {
                    retired.renderer.waitSubmitted(device, sync_file);
                    linux.close(.flush_unreachable, sync_file);
                },
                .marker => |*marker| {
                    marker.deinit(device);
                    // submitted before the marker, so done with it
                    retired.renderer.waitSubmitted(device, null);
                },
            }
            retired.renderer.deinit(device);
        }
    };
    const Window = struct {
        /// Its index in Config.windows.
        index: u32,
        /// The X11 window id, or the wl_surface's object id.
        handle: u32,
        presenter: Presenter,
        /// None after a resize fails, until one succeeds.
        renderer: ?Renderer,
        frame: union(enum) {
            idle,
            /// To draw once there's a buffer for it and the GPU is done with
            /// the renderer from before.
            pending,
            /// The GPU is working on it, and it's presented once it's done.
            on_gpu: GpuFrame,
            /// It takes no frame until a resize makes its renderer again.
            failed,
        } = .idle,

        const Presenter = union(enum) { x11: X11.Window, wayland: WaylandWindow };

        /// The request that attached it, at a size.
        fn request(window: *const Window, width: u16, height: u16) proto.Request.Window {
            return .{
                .index = window.index,
                .handle = window.handle,
                .width = width,
                .height = height,
            };
        }
    };
    const Image = struct {
        index: u32,
        /// Its target is the image's memfd, which each draw's pixels go in.
        renderer: Renderer,
        draw: union(enum) {
            none,
            /// Readable once the GPU is done.
            on_gpu: std.os.linux.fd_t,
            /// Its pixels are in its memfd.
            drawn,
            /// It takes no draw until it's created again.
            failed,
        } = .none,
    };
    const GpuFrame = struct {
        /// Readable once the frame's work is done.
        sync_file: std.os.linux.fd_t,
        /// The window buffer, or X11 pixmap, it's drawn into.
        buffer: usize,
    };
    const WaylandWindow = struct {
        /// The app's wl_buffers for the window's size, in its
        /// WindowImageSlots, buffer i on the renderer's dma-buf i, or on
        /// frame i in the window's memfd. None from a resize until the app
        /// sends new ones, while it can still release the old ones.
        buffers: ?Buffers = null,
        /// With explicit sync, each buffer's timeline, from windowImages: the
        /// window's span of Arrays.timelines.
        timelines: ?[]Timeline = null,

        const Buffers = struct {
            /// With explicit sync, the window's
            /// wp_linux_drm_syncobj_surface_v1, else 0.
            syncobj_surface: u32,
        };
    };
    const Vulkan = struct { vki: vk.InstanceWrapper, instance: vk.Instance };
    const Loaded = struct { vulkan: Vulkan, device: Device, resources: Resources, lists: Lists };
    /// The device's windows, images and retired renderers.
    const Lists = struct {
        windows: Packed(Window),
        images: Packed(Image),
        /// Renderers that windows replaced in a resize or a detach, kept until
        /// the GPU is done with them.  A window draws no frame while it has one
        /// here, so it never has two.
        retired_windows: Packed(RetiredRenderer),
        /// Renderers of destroyed images, kept the same way.
        retired_images: Packed(RetiredRenderer),

        /// A new renderer's images for the window, in all, which holds two
        /// spans per window: the span its retired renderer doesn't use.
        fn rendererImages(
            lists: *const Lists,
            comptime T: type,
            all: []T,
            count: usize,
            window: u32,
        ) []T {
            const spans = all[2 * count * window ..][0 .. 2 * count];
            if (lists.retired_windows.contains(window)) {
                const retired = &lists.retired_windows.get(window).renderer;
                if (retired.imagesAddress() == @intFromPtr(spans.ptr)) return spans[count..];
            }
            return spans[0..count];
        }

        /// Their place in Arrays' mapping, which each new device's lists start
        /// empty in.
        const Memory = struct {
            base: [*]u8,
            windows: Packed(Window).Layout,
            images: Packed(Image).Layout,
            retired_windows: Packed(RetiredRenderer).Layout,
            retired_images: Packed(RetiredRenderer).Layout,

            fn empty(memory: *const Memory) Lists {
                return .{
                    .windows = .init(memory.windows, memory.base),
                    .images = .init(memory.images, memory.base),
                    .retired_windows = .init(memory.retired_windows, memory.base),
                    .retired_images = .init(memory.retired_images, memory.base),
                };
            }
        };
    };
    const DeviceList = struct {
        arena: std.heap.ArenaAllocator,
        physical_devices: []const vk.PhysicalDevice,
        checks: []const Check,
        /// For graphicsQueueFamily, as many as any of the devices has.
        families: []vk.QueueFamilyProperties,

        const Check = struct {
            missing: proto.Device.Missing,
            /// It can export dma-bufs, and it's the display server's GPU.
            dma_buf: bool = false,
            display: bool = false,
            /// It can import a memfd's mapping, for host_memory memfd.
            host_import: bool = false,
            /// It can export memory as dma-bufs, for host_memory dma_buf.
            memory_exports: bool = false,
            /// It has VK_EXT_device_fault, for logDeviceFault.
            device_fault: bool = false,
            /// Its semaphores export as sync files, for Device.sync_files.
            sync_files: bool = false,
            /// The render node of the display server's GPU, for Device.drm.
            render_node: ?DrmDevice = null,
        };
    };
    const Device = struct {
        vkd: vk.DeviceWrapper,
        handle: vk.Device,
        physical_device: vk.PhysicalDevice,
        memory_properties: vk.PhysicalDeviceMemoryProperties,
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
        /// From importProbe.
        host_memory: proto.HostMemory,
        /// On an X server without DRI3 1.2: whether windows get linear
        /// dma-bufs, which the GPU copies each frame into.
        linear_copies: bool,
        /// Whether VK_EXT_device_fault is enabled, for logDeviceFault.
        device_fault: bool,
        /// Windows and images wider or taller fail.
        max_image_dimension_2d: u32,
        /// With explicit sync: the app asked for it, windows get dma-bufs and
        /// the render node has syncobj timelines.
        drm: ?Drm,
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
    const reply: proto.LoadVulkanReply = blk: {
        const library = dlopen(proto.vulkan_name, rtld_now) orelse library: {
            const search_error = dlerrorText();
            // a libvulkan.so.1 that's there but broken isn't hidden by one in
            // the search dirs; sop has the C locale, which this text is in
            if (!std.mem.endsWith(
                u8,
                search_error.buf[0..search_error.size],
                ": No such file or directory",
            )) break :blk .{ .err = .{ .dlopen_vulkan = search_error } };
            var path_buffer: [vulkan_path_size_max]u8 = undefined;
            for (proto.vulkan_search_dirs, 0..) |dir, index| {
                const path = std.fmt.bufPrintSentinel(
                    &path_buffer,
                    "{s}/{s}",
                    .{ dir, proto.vulkan_name },
                    0,
                ) catch unreachable;
                switch (linux.access(.cwd, path, .{})) {
                    .SUCCESS => break :library dlopen(path, rtld_now) orelse
                        break :blk .{ .err = .{
                            .dlopen_vulkan = dlerrorText(),
                        } },
                    .NOENT, .NOTDIR => {},
                    else => |e| break :blk .{ .err = .{ .access_vulkan_candidate = .{
                        .dir = @intCast(index),
                        .errno = @backingInt(e),
                    } } },
                }
            }
            break :blk .{ .err = .{ .find_vulkan = search_error } };
        };
        // aarch64 functions are 4-byte aligned, which dlsym's result doesn't say
        const get_instance_proc_addr: vk.PfnGetInstanceProcAddr = @ptrCast(@alignCast(
            dlsym(library, "vkGetInstanceProcAddr") orelse break :blk .{ .err = .{
                .dlsym_get_instance_proc_addr = dlerrorText(),
            } },
        ));
        const vkb: vk.BaseWrapper = .load(get_instance_proc_addr);
        var instance: vk.Instance = undefined;
        const result = vkb.dispatch.vkCreateInstance.?(&.{
            .p_application_info = &.{
                .p_application_name = state.config.application_name,
                .application_version = state.config.application_version,
                .p_engine_name = "vow",
                .engine_version = 0,
                .api_version = @bitCast(vk.API_VERSION_1_3),
            },
        }, null, &instance);
        if (result != .success) break :blk .{ .err = .{ .vkCreateInstance = result } };
        state.load_state = .{ .vulkan_loaded = .{
            .vki = .load(instance, get_instance_proc_addr),
            .instance = instance,
        } };
        break :blk .success;
    };
    writeReply(state, writer, proto.LoadVulkanReply, &reply);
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
    const reply: proto.AllocDeviceListReply = blk: {
        const physical_devices = while (true) {
            var count: u32 = undefined;
            const count_result = vulkan.vki.dispatch.vkEnumeratePhysicalDevices.?(
                vulkan.instance,
                &count,
                null,
            );
            if (count_result != .success) break :blk .{ .err = .{
                .vkEnumeratePhysicalDevices = count_result,
            } };
            const buffer = arena.alloc(vk.PhysicalDevice, count) catch
                break :blk .{ .err = .{ .alloc = .device_list } };
            switch (vulkan.vki.dispatch.vkEnumeratePhysicalDevices.?(
                vulkan.instance,
                &count,
                buffer.ptr,
            )) {
                .success => break buffer[0..count],
                // a device came between the two calls
                .incomplete => {},
                else => |result| break :blk .{ .err = .{
                    .vkEnumeratePhysicalDevices = result,
                } },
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
            if (result != .success) break :blk .{ .err = .{
                .vkEnumerateDeviceExtensionProperties = result,
            } };
            extension_count_max = @max(extension_count_max, extension_count);
        }
        const families = arena.alloc(vk.QueueFamilyProperties, family_count_max) catch
            break :blk .{ .err = .{ .alloc = .device_list } };
        const extensions = arena.alloc(vk.ExtensionProperties, extension_count_max) catch
            break :blk .{ .err = .{ .alloc = .device_list } };
        const checks = arena.alloc(State.DeviceList.Check, physical_devices.len) catch
            break :blk .{ .err = .{ .alloc = .device_list } };
        for (physical_devices, checks) |physical_device, *device_check| {
            device_check.* = check: {
                const properties = instance.getPhysicalDeviceProperties(physical_device);
                if (properties.api_version < @as(u32, @bitCast(vk.API_VERSION_1_3))) {
                    break :check .{ .missing = .vulkan_1_3 };
                }
                if (graphicsQueueFamily(instance, physical_device, families) == null) {
                    break :check .{ .missing = .graphics_queue };
                }
                var vulkan_12_features: vk.PhysicalDeviceVulkan12Features = .{};
                var features: vk.PhysicalDeviceFeatures2 = .{
                    .p_next = &vulkan_12_features,
                    .features = .{},
                };
                instance.getPhysicalDeviceFeatures2(physical_device, &features);
                if (vulkan_12_features.runtime_descriptor_array != .true) {
                    break :check .{ .missing = .runtime_descriptor_array };
                }
                if (features.features.shader_sampled_image_array_dynamic_indexing != .true) {
                    break :check .{ .missing = .shader_sampled_image_array_dynamic_indexing };
                }
                const device_name = std.mem.sliceTo(&properties.device_name, 0);
                const limits = &properties.limits;
                for (state.config.textures, 0..) |*texture, index| {
                    if (@max(texture.width, texture.height) <= limits.max_image_dimension_2d) continue;
                    log.info("{s}: texture {s} is {d}x{d}, over its maxImageDimension2D of {d}", .{
                        device_name,
                        state.config.name(.texture, index),
                        texture.width,
                        texture.height,
                        limits.max_image_dimension_2d,
                    });
                    break :check .{ .missing = .texture_size };
                }
                const texture_count: u32 = @intCast(state.config.textures.len);
                const sampler_count: u32 = @intCast(state.config.samplers.len);
                // each texture has its own memory
                const counts = [_]struct {
                    limit: []const u8,
                    max: u32,
                    count: u32,
                    missing: proto.Device.Missing,
                }{
                    .{
                        .limit = "maxPerStageDescriptorSampledImages",
                        .max = limits.max_per_stage_descriptor_sampled_images,
                        .count = texture_count,
                        .missing = .texture_count,
                    },
                    .{
                        .limit = "maxDescriptorSetSampledImages",
                        .max = limits.max_descriptor_set_sampled_images,
                        .count = texture_count,
                        .missing = .texture_count,
                    },
                    .{
                        .limit = "maxMemoryAllocationCount",
                        .max = limits.max_memory_allocation_count,
                        .count = texture_count,
                        .missing = .texture_count,
                    },
                    .{
                        .limit = "maxPerStageResources",
                        .max = limits.max_per_stage_resources,
                        .count = texture_count + sampler_count,
                        .missing = .texture_count,
                    },
                    .{
                        .limit = "maxPerStageDescriptorSamplers",
                        .max = limits.max_per_stage_descriptor_samplers,
                        .count = sampler_count,
                        .missing = .sampler_count,
                    },
                    .{
                        .limit = "maxDescriptorSetSamplers",
                        .max = limits.max_descriptor_set_samplers,
                        .count = sampler_count,
                        .missing = .sampler_count,
                    },
                    .{
                        .limit = "maxSamplerAllocationCount",
                        .max = limits.max_sampler_allocation_count,
                        .count = sampler_count,
                        .missing = .sampler_count,
                    },
                };
                for (&counts) |*count| if (count.count > count.max) {
                    log.info("{s}: its {s} is {d}, under the configuration's {d}", .{
                        device_name,
                        count.limit,
                        count.max,
                        count.count,
                    });
                    break :check .{ .missing = count.missing };
                };
                var extension_count: u32 = @intCast(extensions.len);
                const result = vulkan.vki.dispatch.vkEnumerateDeviceExtensionProperties.?(
                    physical_device,
                    null,
                    &extension_count,
                    extensions.ptr,
                );
                // the first call sized the array for this device's extensions,
                // so incomplete is an error too
                if (result != .success) break :blk .{ .err = .{
                    .vkEnumerateDeviceExtensionProperties = result,
                } };
                const listed = extensions[0..extension_count];
                const host_import = host_import: {
                    const host = vk.device_extensions.ext_external_memory_host.name;
                    if (!hasExtension(listed, host)) break :host_import false;
                    var host_properties: vk.PhysicalDeviceExternalMemoryHostPropertiesEXT = .{
                        .min_imported_host_pointer_alignment = undefined,
                    };
                    var properties2: vk.PhysicalDeviceProperties2 = .{
                        .p_next = &host_properties,
                        .properties = undefined,
                    };
                    instance.getPhysicalDeviceProperties2(physical_device, &properties2);
                    break :host_import host_properties.min_imported_host_pointer_alignment <=
                        proto.host_import_alignment;
                };
                const memory_exports = for (memory_export_extensions) |name| {
                    if (!hasExtension(listed, name)) break false;
                } else true;
                if (!host_import and !memory_exports) {
                    break :check .{ .missing = .shared_memory };
                }
                const exports = for (dma_buf_extensions) |name| {
                    if (!hasExtension(listed, name)) break false;
                } else true;
                var render_node: ?DrmDevice = null;
                const display = display: {
                    const device = state.display_device orelse break :display false;
                    const drm_name = vk.device_extensions.ext_physical_device_drm.name;
                    if (!hasExtension(listed, drm_name)) break :display false;
                    var drm: vk.PhysicalDeviceDrmPropertiesEXT = .{
                        .has_primary = undefined,
                        .has_render = undefined,
                        .primary_major = undefined,
                        .primary_minor = undefined,
                        .render_major = undefined,
                        .render_minor = undefined,
                    };
                    var properties2: vk.PhysicalDeviceProperties2 = .{
                        .p_next = &drm,
                        .properties = undefined,
                    };
                    instance.getPhysicalDeviceProperties2(physical_device, &properties2);
                    const matches = (drm.has_primary == .true and
                        drm.primary_major == device.major and
                        drm.primary_minor == device.minor) or
                        (drm.has_render == .true and
                            drm.render_major == device.major and
                            drm.render_minor == device.minor);
                    if (matches and drm.has_render == .true) render_node = .{
                        .major = @intCast(drm.render_major),
                        .minor = @intCast(drm.render_minor),
                    };
                    break :display matches;
                };
                const device_fault = device_fault: {
                    const fault = vk.device_extensions.ext_device_fault.name;
                    if (!hasExtension(listed, fault)) break :device_fault false;
                    var fault_features: vk.PhysicalDeviceFaultFeaturesEXT = .{};
                    var fault_features2: vk.PhysicalDeviceFeatures2 = .{
                        .p_next = &fault_features,
                        .features = .{},
                    };
                    instance.getPhysicalDeviceFeatures2(physical_device, &fault_features2);
                    break :device_fault fault_features.device_fault == .true;
                };
                var semaphore_properties: vk.ExternalSemaphoreProperties = .{
                    .export_from_imported_handle_types = .{},
                    .compatible_handle_types = .{},
                };
                instance.getPhysicalDeviceExternalSemaphoreProperties(
                    physical_device,
                    &.{ .handle_type = .{ .sync_fd = true } },
                    &semaphore_properties,
                );
                break :check .{
                    .missing = .nothing,
                    .dma_buf = exports and display,
                    .display = display,
                    .host_import = host_import,
                    .memory_exports = memory_exports,
                    .device_fault = device_fault,
                    .sync_files = semaphore_properties.external_semaphore_features.exportable,
                    .render_node = render_node,
                };
            };
        }
        list.physical_devices = physical_devices;
        list.checks = checks;
        list.families = families;
        break :blk .{ .success = @intCast(physical_devices.len) };
    };
    writeReply(state, writer, proto.AllocDeviceListReply, &reply);
    switch (reply) {
        .success => for (list.physical_devices, list.checks) |physical_device, check| {
            const properties = instance.getPhysicalDeviceProperties(physical_device);
            const device: proto.Device = .{
                .name = properties.device_name,
                .type = @fromBackingInt(@intCast(@backingInt(properties.device_type))),
                .vendor_id = properties.vendor_id,
                .device_id = properties.device_id,
                .api_version = properties.api_version,
                .missing = check.missing,
                .flags = .{
                    .dma_buf = check.dma_buf,
                    .display = check.display,
                    .sync_files = check.sync_files,
                },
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
    create: proto.Request.CreateDevice,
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
    if (create.explicit_sync and state.display != .wayland) exitApiMisuse(
        "createDevice with explicit sync on {t}, which is for Wayland",
        .{state.display},
    );
    const queue_family = graphicsQueueFamily(instance, physical_device, list.families).?;
    const steps = &state.shared.status.driver_step;
    steps.store(.query_formats, .monotonic);
    // the buffers' dma-buf, sent with a successful reply with host_memory dma_buf
    var buffers_fd: ?std.os.linux.fd_t = null;
    const reply: proto.CreateDeviceReply = blk: {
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
        if (compositor_count > proto.max_modifier_count) errExit(
            "the app sent {d} dma-buf modifiers, over {d}",
            .{ compositor_count, proto.max_modifier_count },
        );
        var dmabuf_modifiers = std.heap.page_allocator.alloc(
            u64,
            compositor_count + driver_count *
                @divExact(@sizeOf(vk.DrmFormatModifierPropertiesEXT), @sizeOf(u64)),
        ) catch {
            reader.interface.discardAll(
                compositor_count * @sizeOf(u64),
            ) catch |e| exitMidRequestReadError(reader, e);
            break :blk .{ .err = .{ .alloc = .dmabuf_modifiers } };
        };
        var dmabuf_modifiers_owned = true;
        defer if (dmabuf_modifiers_owned) std.heap.page_allocator.free(dmabuf_modifiers);
        var linear_copies = false;
        const shared_count = shared: {
            const compositor_modifiers = dmabuf_modifiers[0..compositor_count];
            const driver_modifiers: []vk.DrmFormatModifierPropertiesEXT =
                @ptrCast(dmabuf_modifiers[compositor_count..]);
            reader.interface.readSliceAll(
                std.mem.sliceAsBytes(compositor_modifiers),
            ) catch |e| exitMidRequestReadError(reader, e);
            if (!check.dma_buf) {
                if (state.display != .headless) log.info(
                    "{s} {s}: windows show frames through shared memory",
                    .{ name, if (state.display_device == null)
                        "might not be the display server's GPU, which it didn't name"
                    else if (!check.display)
                        "isn't the GPU the display server said it uses"
                    else
                        "can't export dma-bufs" },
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
                .x11 => |*connection| if (connection.dri3Modifiers())
                    keepWindowImageModifiers(dmabuf_modifiers, listed)
                else linear: {
                    linear_copies = linearCopyModifier(name, listed);
                    break :linear 0;
                },
                .headless => 0,
            };
        };
        dmabuf_modifiers = std.heap.page_allocator.realloc(
            dmabuf_modifiers,
            shared_count,
        ) catch break :blk .{ .err = .realloc_dmabuf_modifiers };
        const priority: f32 = 1;
        // every Vulkan 1.3 device has dynamic_rendering
        var vulkan_12_features: vk.PhysicalDeviceVulkan12Features = .{
            // for the shaders' bindless texture and sampler arrays
            .runtime_descriptor_array = .true,
            // for shaders to read the app's buffers, which every Vulkan 1.3
            // device can
            .buffer_device_address = .true,
        };
        var vulkan_13_features: vk.PhysicalDeviceVulkan13Features = .{
            .p_next = &vulkan_12_features,
            .dynamic_rendering = .true,
        };
        var fault_features: vk.PhysicalDeviceFaultFeaturesEXT = .{
            .p_next = &vulkan_13_features,
            .device_fault = .true,
        };
        // for the shaders' indexes into the texture and sampler arrays
        const features: vk.PhysicalDeviceFeatures = .{
            .shader_sampled_image_array_dynamic_indexing = .true,
        };
        // so the main loop can wait for frames. Without them sop blocks in
        // vkWaitForFences for each frame, by design: only CPU renderers, such
        // as llvmpipe, lack them, and a CPU renderer's frames always finish.
        // Polling the fence instead would add latency to every frame, and a
        // thread waiting on it would make sop multithreaded.
        // queried again, rather than taken from the device list, so this step
        // makes a driver call on every device, which test/create hangs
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
        var extensions: [dma_buf_extensions.len + 3][*:0]const u8 = undefined;
        var extension_count: u32 = 0;
        if (check.host_import) {
            extensions[extension_count] = vk.device_extensions.ext_external_memory_host.name;
            extension_count += 1;
        }
        const export_extensions: []const [*:0]const u8 = if (check.dma_buf)
            &dma_buf_extensions
        else if (check.memory_exports)
            &memory_export_extensions
        else
            &.{};
        for (export_extensions) |extension| {
            extensions[extension_count] = extension;
            extension_count += 1;
        }
        if (sync_files) {
            extensions[extension_count] = vk.device_extensions.khr_external_semaphore_fd.name;
            extension_count += 1;
        }
        if (check.device_fault) {
            extensions[extension_count] = vk.device_extensions.ext_device_fault.name;
            extension_count += 1;
        }
        steps.store(.vkCreateDevice, .monotonic);
        const create_start = linux.MonoInstant(.MONOTONIC).now();
        var handle: vk.Device = undefined;
        const result = vulkan.vki.dispatch.vkCreateDevice.?(physical_device, &.{
            .p_next = if (check.device_fault) &fault_features else &vulkan_13_features,
            .queue_create_info_count = 1,
            .p_queue_create_infos = &.{.{
                .queue_family_index = queue_family,
                .queue_count = 1,
                .p_queue_priorities = @ptrCast(&priority),
            }},
            .enabled_extension_count = extension_count,
            .pp_enabled_extension_names = &extensions,
            .p_enabled_features = &features,
        }, null, &handle);
        // no device to ask VK_EXT_device_fault, as logDeviceFault does
        if (result == .error_device_lost) log.err(
            "vkCreateDevice found the device lost after {d} ms; sop's pid is {d}",
            .{
                create_start.elapsedNs(linux.MonoInstant(.MONOTONIC).now()) / std.time.ns_per_ms,
                std.os.linux.getpid(),
            },
        );
        if (result != .success) break :blk .{ .err = .{ .vkCreateDevice = result } };
        const vkd: vk.DeviceWrapper = .load(handle, vulkan.vki.dispatch.vkGetDeviceProcAddr.?);
        // the validation layer takes the query's tiling only once a device
        // enables its extension
        if (linear_copies) {
            steps.store(.linear_exports, .monotonic);
            var message: proto.ErrorMessage = undefined;
            linear_copies = linearExports(instance, physical_device, name, &message) catch {
                destroyNewDevice(steps, handle, &vkd);
                break :blk .{ .err = message };
            };
        }
        {
            var message: proto.ErrorMessage = undefined;
            const count = exportableModifiers(instance, physical_device, dmabuf_modifiers, &message) catch {
                destroyNewDevice(steps, handle, &vkd);
                break :blk .{ .err = message };
            };
            dmabuf_modifiers = std.heap.page_allocator.realloc(dmabuf_modifiers, count) catch {
                destroyNewDevice(steps, handle, &vkd);
                break :blk .{ .err = .realloc_dmabuf_modifiers };
            };
        }
        steps.store(.probe_host_memory, .monotonic);
        const host_memory = host_memory: {
            var message: proto.ErrorMessage = undefined;
            break :host_memory importProbe(.init(handle, &vkd), &check, &message) catch {
                destroyNewDevice(steps, handle, &vkd);
                break :blk .{ .err = message };
            };
        };
        const loaded_vulkan = vulkan.*;
        steps.store(.vkGetDeviceQueue, .monotonic);
        var device: State.Device = .{
            .vkd = vkd,
            .handle = handle,
            .physical_device = physical_device,
            .memory_properties = instance.getPhysicalDeviceMemoryProperties(physical_device),
            .queue_family = queue_family,
            .queue = vk.DeviceProxy.init(handle, &vkd).getDeviceQueue(queue_family, 0),
            .dmabuf_modifiers = dmabuf_modifiers,
            .sync_files = sync_files,
            .host_memory = host_memory,
            .linear_copies = linear_copies,
            .device_fault = check.device_fault,
            .max_image_dimension_2d = properties.limits.max_image_dimension_2d,
            .drm = null,
        };
        const resources = resources: {
            var message: proto.ErrorMessage = undefined;
            break :resources Resources.init(
                &device,
                &state.shared,
                &state.config,
                &state.arrays,
                &message,
            ) catch {
                destroyNewDevice(steps, handle, &vkd);
                break :blk .{ .err = message };
            };
        };
        if (host_memory == .dma_buf and state.config.layout.buffer_memory_size != 0) {
            steps.store(.export_memory, .monotonic);
            var message: proto.ErrorMessage = undefined;
            buffers_fd = exportMemory(
                .init(handle, &vkd),
                resources.buffer_memory,
                &message,
            ) catch {
                steps.store(.destroy_resources, .monotonic);
                resources.deinit(&device, &state.arrays);
                destroyNewDevice(steps, handle, &vkd);
                break :blk .{ .err = message };
            };
        }
        if (create.explicit_sync and dmabuf_modifiers.len != 0) {
            if (check.render_node) |node| {
                var message: proto.ErrorMessage = undefined;
                device.drm = Drm.open(node, name, &message) catch {
                    if (buffers_fd) |fd| linux.close(.flush_unreachable, fd);
                    buffers_fd = null;
                    steps.store(.destroy_resources, .monotonic);
                    resources.deinit(&device, &state.arrays);
                    destroyNewDevice(steps, handle, &vkd);
                    break :blk .{ .err = message };
                };
            } else log.info("{s} has no render node: windows get no explicit sync", .{name});
        }
        dmabuf_modifiers_owned = false;
        state.load_state = .{ .device_loaded = .{
            .vulkan = loaded_vulkan,
            .device = device,
            .resources = resources,
            .lists = state.arrays.lists.empty(),
        } };
        log.info("using {s}", .{name});
        break :blk .{ .success = .{
            .window_images = if (device.drm != null)
                .dmabuf_explicit_sync
            else if (dmabuf_modifiers.len != 0)
                .dmabuf
            else
                .shm,
            .host_memory = host_memory,
            .buffer_address = resources.buffer_address,
        } };
    };
    if (buffers_fd) |fd| {
        writeReplyWithFds(state, writer, proto.CreateDeviceReply, &reply, &.{fd});
        linux.close(.flush_unreachable, fd);
    } else {
        writeReply(state, writer, proto.CreateDeviceReply, &reply);
        flush(writer);
    }
}

fn destroyDevice(state: *State, writer: *linux.FdWriter) void {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => exitApiMisuse("destroyDevice when there's no device", .{}),
        .device_loaded => |*loaded| loaded,
    };
    if (loaded.lists.windows.items.len != 0) exitApiMisuse(
        "destroyDevice while window {s}, which renders with it, is attached",
        .{state.config.name(.window, loaded.lists.windows.items[0].index)},
    );
    if (loaded.lists.images.items.len != 0) exitApiMisuse(
        "destroyDevice while image {s}, which renders with it, is created",
        .{state.config.name(.image, loaded.lists.images.items[0].index)},
    );
    const steps = &state.shared.status.driver_step;
    steps.store(.await_gpu, .monotonic);
    // A failed sync file ends sop, where vkDeviceWaitIdle in freeDevice can
    // hang on NVIDIA. A device without sync files is a CPU renderer.
    if (loaded.device.sync_files) switch (Marker.submit(&loaded.device)) {
        .marker => |*marker| {
            awaitSyncFile(marker.sync_file, "a destroyed device's");
            marker.deinit(&loaded.device);
        },
        .done => {},
        .lost => |*lost| lost.free(&loaded.device),
    };
    freeDevice(steps, loaded, &state.arrays);
    const vulkan = loaded.vulkan;
    state.load_state = .{ .vulkan_loaded = vulkan };
    writeEmptyReply(state, writer);
    flush(writer);
}

/// For the app hanging up: waits for the GPU to finish the device's work, and
/// frees the device the way destroyDevice does, then the instance. Some
/// drivers handle a process that exits with its work still on the GPU badly,
/// and can leave the GPU misbehaving: NVIDIA's has faulted the GPU then. So
/// sop always takes the path drivers are tested on, and Gpu.deinit kills sop
/// only if it takes longer than the app allows.
fn freeVulkanAtHangUp(state: *State) void {
    const vulkan = switch (state.load_state) {
        .init => return,
        .vulkan_loaded => |vulkan| vulkan,
        .device_loaded => |*loaded| vulkan: {
            switch (freeDeviceAtHangUp(state, loaded)) {
                .freed => {},
                .lost => return,
            }
            break :vulkan loaded.vulkan;
        },
    };
    state.shared.status.driver_step.store(.vkDestroyInstance, .monotonic);
    vulkan.vki.destroyInstance(vulkan.instance, null);
}

fn freeDeviceAtHangUp(state: *State, loaded: *State.Loaded) enum { freed, lost } {
    const device = &loaded.device;
    const steps = &state.shared.status.driver_step;
    steps.store(.await_gpu, .monotonic);
    // A lost device has nothing on the GPU, so exiting frees it safely.
    // Freeing it waits on the driver, which has hung in waits on NVIDIA
    // 580.196.07.
    if (device.sync_files) switch (Marker.submit(device)) {
        .marker => |*marker| {
            awaitSyncFile(marker.sync_file, "a hung-up app's device's");
            marker.deinit(device);
        },
        .done => {},
        .lost => {
            log.info("the device is lost, so sop exits without destroying it", .{});
            return .lost;
        },
    };
    steps.store(.destroy_renderers, .monotonic);
    for (loaded.lists.windows.items) |*window| {
        const sync_file = switch (window.frame) {
            .on_gpu => |on_gpu| on_gpu.sync_file,
            .idle, .pending, .failed => null,
        };
        if (window.renderer) |*renderer| {
            renderer.waitSubmitted(device, sync_file);
            renderer.deinit(device);
        }
        if (sync_file) |fd| linux.close(.flush_unreachable, fd);
    }
    for (loaded.lists.images.items) |*image| {
        const sync_file = switch (image.draw) {
            .on_gpu => |fd| fd,
            .none, .drawn, .failed => null,
        };
        image.renderer.waitSubmitted(device, sync_file);
        image.renderer.deinit(device);
        if (sync_file) |fd| linux.close(.flush_unreachable, fd);
    }
    freeDevice(steps, loaded, &state.arrays);
    return .freed;
}

fn awaitSyncFile(sync_file: std.os.linux.fd_t, what: []const u8) void {
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = sync_file, .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    switch (linux.poll(&fds, -1)) {
        .ready => {},
        .errno => |e| errExit("poll of {s} sync file failed, errno {d}", .{ what, e }),
    }
    checkSyncFileRevents(fds[0], what);
}

/// Once nothing of it can be on the GPU.
fn freeDevice(
    steps: *std.atomic.Value(proto.DriverStep),
    /// Its retired renderers are freed with the device.
    loaded: *State.Loaded,
    arrays: *const Arrays,
) void {
    const device = &loaded.device;
    steps.store(.vkDeviceWaitIdle, .monotonic);
    switch (device.vkd.dispatch.vkDeviceWaitIdle.?(device.handle)) {
        .success => {},
        // its work went with it
        .error_device_lost => logDeviceFault(device, "vkDeviceWaitIdle before destroying it"),
        else => |result| errExit(
            "vkDeviceWaitIdle of a destroyed device failed with {f}",
            .{proto.fmtVkResult(result)},
        ),
    }
    steps.store(.destroy_renderers, .monotonic);
    for (loaded.lists.retired_windows.items) |*retired| retired.deinit(device);
    loaded.lists.retired_windows.clear();
    for (loaded.lists.retired_images.items) |*retired| retired.deinit(device);
    loaded.lists.retired_images.clear();
    steps.store(.destroy_resources, .monotonic);
    loaded.resources.deinit(device, arrays);
    steps.store(.vkDestroyDevice, .monotonic);
    vk.DeviceProxy.init(device.handle, &device.vkd).destroyDevice(null);
    std.heap.page_allocator.free(device.dmabuf_modifiers);
    if (device.drm) |*drm| drm.close();
}

/// For createDevice's failures.
fn destroyNewDevice(
    steps: *std.atomic.Value(proto.DriverStep),
    handle: vk.Device,
    vkd: *const vk.DeviceWrapper,
) void {
    steps.store(.vkDestroyDevice, .monotonic);
    vk.DeviceProxy.init(handle, vkd).destroyDevice(null);
}

/// After a submit that lost the device, whose fence, semaphores and command
/// buffers the spec counts in use until a wait returns. The spec has waits on
/// a lost device return.
fn awaitLostDevice(device: *const State.Device) void {
    logDeviceFault(device, "a submit");
    switch (device.vkd.dispatch.vkDeviceWaitIdle.?(device.handle)) {
        .success, .error_device_lost => {},
        else => |result| errExit(
            "vkDeviceWaitIdle of a lost device failed with {f}",
            .{proto.fmtVkResult(result)},
        ),
    }
}

/// An empty submit, whose sync file is readable once everything submitted
/// before it is done.
const Marker = struct {
    semaphore: vk.Semaphore,
    /// For deinit, since the validation layer can't see a sync file fire.
    fence: vk.Fence,
    sync_file: std.os.linux.fd_t,

    const Submitted = union(enum) {
        marker: Marker,
        /// The work submitted before it is done already.
        done,
        /// The device is lost. The submit's fence and semaphore count as in
        /// use until a wait returns, so a caller that goes on freeing the
        /// device's objects frees them with Lost.free.
        lost: Lost,
    };

    const Lost = struct {
        semaphore: vk.Semaphore,
        fence: vk.Fence,

        fn free(lost: *const Lost, device: *const State.Device) void {
            awaitLostDevice(device);
            destroyObjects(device, lost.semaphore, lost.fence);
        }
    };

    fn submit(device: *const State.Device) Submitted {
        const dev: vk.DeviceProxy = .init(device.handle, &device.vkd);
        const export_semaphore: vk.ExportSemaphoreCreateInfo = .{
            .handle_types = .{ .sync_fd = true },
        };
        var marker: Marker = undefined;
        switch (dev.wrapper.dispatch.vkCreateSemaphore.?(
            dev.handle,
            &.{ .p_next = &export_semaphore },
            null,
            &marker.semaphore,
        )) {
            .success => {},
            else => |result| errExit(
                "vkCreateSemaphore for a marker failed with {f}",
                .{proto.fmtVkResult(result)},
            ),
        }
        switch (dev.wrapper.dispatch.vkCreateFence.?(dev.handle, &.{}, null, &marker.fence)) {
            .success => {},
            else => |result| errExit(
                "vkCreateFence for a marker failed with {f}",
                .{proto.fmtVkResult(result)},
            ),
        }
        // its signal comes after everything submitted before it
        switch (dev.wrapper.dispatch.vkQueueSubmit.?(device.queue, 1, &.{.{
            .signal_semaphore_count = 1,
            .p_signal_semaphores = @ptrCast(&marker.semaphore),
        }}, marker.fence)) {
            .success => {},
            .error_device_lost => {
                logDeviceFault(device, "a marker's submit");
                return .{ .lost = .{
                    .semaphore = marker.semaphore,
                    .fence = marker.fence,
                } };
            },
            else => |result| errExit(
                "vkQueueSubmit of a marker failed with {f}",
                .{proto.fmtVkResult(result)},
            ),
        }
        var sync_file: std.os.linux.fd_t = undefined;
        switch (dev.wrapper.dispatch.vkGetSemaphoreFdKHR.?(dev.handle, &.{
            .semaphore = marker.semaphore,
            .handle_type = .{ .sync_fd = true },
        }, &sync_file)) {
            .success => {},
            else => |result| errExit(
                "vkGetSemaphoreFdKHR for a marker failed with {f}",
                .{proto.fmtVkResult(result)},
            ),
        }
        // -1 is a sync file that already fired
        if (sync_file == -1) {
            waitFence(device, marker.fence, null, "a marker's");
            destroyObjects(device, marker.semaphore, marker.fence);
            return .done;
        }
        marker.sync_file = sync_file;
        // Vulkan doesn't say whether the driver sets it
        linux.setCloexec(marker.sync_file);
        return .{ .marker = marker };
    }

    /// Once its sync file is readable, or the device is idle.
    fn deinit(marker: *const Marker, device: *const State.Device) void {
        waitFence(device, marker.fence, marker.sync_file, "a marker's");
        linux.close(.flush_unreachable, marker.sync_file);
        destroyObjects(device, marker.semaphore, marker.fence);
    }

    fn destroyObjects(device: *const State.Device, semaphore: vk.Semaphore, fence: vk.Fence) void {
        const dev: vk.DeviceProxy = .init(device.handle, &device.vkd);
        dev.destroyFence(fence, null);
        dev.destroySemaphore(semaphore, null);
    }
};

/// For a fence whose work is done, or went with a lost device: its sync
/// file, if it has one, fired.
fn waitFence(
    device: *const State.Device,
    fence: vk.Fence,
    sync_file: ?std.os.linux.fd_t,
    work: []const u8,
) void {
    switch (waitFenceAfter(device, fence, sync_file, work, null)) {
        .success => {},
        // its work went with it
        .error_device_lost => {},
        else => |result| errExit(
            "vkWaitForFences for {s} failed with {f}",
            .{ work, proto.fmtVkResult(result) },
        ),
    }
}

/// Frees the renderer now if the GPU can't be using it.  Otherwise adds it to
/// retired, under index, until its frame's or a marker's sync file is
/// readable.
fn retireRenderer(
    loaded: *const State.Loaded,
    retired: *Packed(State.RetiredRenderer),
    index: u32,
    renderer: *const Renderer,
    frame_sync_file: ?std.os.linux.fd_t,
) void {
    const device = &loaded.device;
    if (frame_sync_file == null and renderer.in_flight_since == null) return renderer.deinit(device);
    const done: State.RetiredRenderer.Done = if (frame_sync_file) |fd|
        .{ .frame = fd }
    else if (!device.sync_files) {
        // a CPU renderer, which finishes it
        renderer.waitSubmitted(device, null);
        return renderer.deinit(device);
    } else switch (Marker.submit(device)) {
        .marker => |marker| .{ .marker = marker },
        .done => {
            renderer.waitSubmitted(device, null);
            return renderer.deinit(device);
        },
        .lost => |*lost| {
            lost.free(device);
            return renderer.deinit(device);
        },
    };
    // a window draws nothing while it has one, but an image created again
    // can fail after its submit too
    if (retired.contains(index)) errExit(
        "the GPU still hasn't finished with a renderer from before this one's",
        .{},
    );
    retired.add(.{ .index = index, .renderer = renderer.*, .done = done });
}

fn freeRetiredRenderer(
    loaded: *const State.Loaded,
    list: *Packed(State.RetiredRenderer),
    retired: *State.RetiredRenderer,
) void {
    retired.deinit(&loaded.device);
    list.remove(retired);
}

fn attachWindow(state: *State, writer: *linux.FdWriter, window: proto.Request.Window) void {
    if (window.index >= state.config.windows.len) errExit(
        "the app sent window {d}, but its configuration has {d}",
        .{ window.index, state.config.windows.len },
    );
    checkWindowSize("attachWindow", &state.config, window.index, window.width, window.height);
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => exitApiMisuse(
            "attachWindow of window {s} before createDevice",
            .{state.config.name(.window, window.index)},
        ),
        .device_loaded => |*loaded| loaded,
    };
    if (loaded.lists.windows.contains(window.index)) exitApiMisuse(
        "attachWindow of window {s} when it's attached",
        .{state.config.name(.window, window.index)},
    );
    // takeFrames skips windows that aren't attached, so this catches a frame
    // submitted before attach
    const submitted = state.shared.window_syncs[window.index].submitted.load(.acquire);
    if (isSet(submitted, "submitted")) exitApiMisuse(
        "a frame for window {s} before it's attached",
        .{state.config.name(.window, window.index)},
    );
    if (state.display == .headless) exitApiMisuse("attachWindow of window {s} with no display", .{
        state.config.name(.window, window.index),
    });
    const modifiers = windowModifiers(state, loaded, window.handle, .{
        .attach_window = window,
    }) orelse return;
    finishAttachWindow(state, writer, window, modifiers, .{});
}

const AttachOptions = struct {
    /// X11: the X server said the window is gone.
    destroyed: bool = false,
};

fn finishAttachWindow(
    state: *State,
    writer: *linux.FdWriter,
    window: proto.Request.Window,
    modifiers: []const u64,
    options: AttachOptions,
) void {
    const loaded = &state.load_state.device_loaded;
    const reply: proto.AttachWindowReply = blk: {
        if (overMaxImageDimension(loaded, window.width, window.height)) |message| {
            break :blk .{ .err = message };
        }
        const target = target: {
            var message: proto.ErrorMessage = undefined;
            break :target windowTarget(state, loaded, window, modifiers, &message) catch
                break :blk .{ .err = message };
        };
        const renderer = renderer: {
            var message: proto.ErrorMessage = undefined;
            break :renderer Renderer.init(
                loaded,
                window.width,
                window.height,
                target,
                &message,
            ) catch break :blk .{ .err = message };
        };
        const presenter: State.Window.Presenter = switch (state.display) {
            .x11 => |*connection| x11: {
                var message: proto.ErrorMessage = undefined;
                const count = state.config.window_buffering.count(u8);
                var presenter = connection.attachWindow(
                    window,
                    &renderer,
                    loaded,
                    state.arrays.x11_memfd_sizes[window.index],
                    state.shared.windowImages(window.index),
                    state.arrays.x11_pixmaps[count * window.index ..][0..count],
                    &message,
                ) catch {
                    renderer.deinit(&loaded.device);
                    break :blk .{ .err = message };
                };
                presenter.destroyed = options.destroyed;
                break :x11 .{ .x11 = presenter };
            },
            // exited above
            .headless => unreachable,
            .wayland => .{ .wayland = .{} },
        };
        loaded.lists.windows.add(.{
            .index = window.index,
            .handle = window.handle,
            .presenter = presenter,
            .renderer = renderer,
        });
        log.info("attached window {s} at {d}x{d}, presenting through {s}", .{
            state.config.name(.window, window.index),
            window.width,
            window.height,
            switch (renderer.target) {
                .dmabuf => if (loaded.device.drm != null)
                    "dma-bufs with explicit sync"
                else
                    "dma-bufs",
                .linear => "linear dma-bufs",
                .readback => switch (presenter) {
                    .x11 => "MIT-SHM",
                    .wayland => "wl_shm",
                },
            },
        });
        break :blk .{ .success = switch (renderer.target) {
            .dmabuf => .dmabuf,
            .linear => .linear_dmabuf,
            .readback => .shm,
        } };
    };
    writeReply(state, writer, proto.AttachWindowReply, &reply);
    flush(writer);
}

const DetachOptions = struct {
    /// The app says display reported the X11 window destroyed.
    destroyed: bool = false,
};

fn detachWindow(
    state: *State,
    writer: *linux.FdWriter,
    index: u32,
    options: DetachOptions,
) void {
    if (index >= state.config.windows.len) errExit(
        "the app sent window {d}, but its configuration has {d}",
        .{ index, state.config.windows.len },
    );
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => null,
        .device_loaded => |*loaded| if (loaded.lists.windows.contains(index)) loaded else null,
    } orelse exitApiMisuse("detachWindow of window {s} when it isn't attached", .{
        state.config.name(.window, index),
    });
    const window = loaded.lists.windows.get(index);
    if (options.destroyed) {
        switch (window.presenter) {
            .x11 => {},
            .wayland => exitApiMisuse(
                "detachWindow of window {s} as destroyed, on Wayland",
                .{state.config.name(.window, index)},
            ),
        }
        // the GPU finishes a frame it has with the renderer retired, and one
        // pending or not taken yet is never drawn
        switch (window.frame) {
            .on_gpu => |on_gpu| {
                retireRenderer(
                    loaded,
                    &loaded.lists.retired_windows,
                    index,
                    &window.renderer.?,
                    on_gpu.sync_file,
                );
                window.renderer = null;
            },
            .idle, .pending, .failed => {},
        }
        window.frame = .idle;
        _ = isSet(state.shared.window_syncs[index].submitted.swap(.clear, .acquire), "submitted");
    } else switch (window.frame) {
        // takeFrames won't visit the window once it's detached, so this
        // catches a frame submitted before the detach
        .idle, .failed => {
            const submitted = state.shared.window_syncs[index].submitted.load(.acquire);
            if (isSet(submitted, "submitted")) exitApiMisuse(
                "detachWindow of window {s} while its frame is in flight",
                .{state.config.name(.window, index)},
            );
        },
        .pending, .on_gpu => exitApiMisuse(
            "detachWindow of window {s} while its frame is in flight",
            .{state.config.name(.window, index)},
        ),
    }
    freeRenderer(loaded, window);
    switch (window.presenter) {
        .x11 => |*presenter| {
            const connection = &state.display.x11;
            connection.detachWindow(presenter, window.index, window.handle);
            // the window stays until the reply, for an IdleNotify or a
            // StructureNotify event the server sent before it took the detach
            connection.sendSync(state.shared.status, .{ .detach_window = .{
                .index = index,
                .destroyed = options.destroyed,
            } });
            return;
        },
        .wayland => |*presenter| if (presenter.timelines) |timelines| {
            for (timelines) |*timeline| loaded.device.drm.?.destroyTimeline(timeline.handle);
        },
    }
    finishDetachWindow(state, writer, index, options);
}

fn finishDetachWindow(
    state: *State,
    writer: *linux.FdWriter,
    index: u32,
    options: DetachOptions,
) void {
    // its DestroyNotify, or an error naming it, came before the reply
    const windows = &state.load_state.device_loaded.lists.windows;
    const window = windows.get(index);
    if (options.destroyed and !window.presenter.x11.destroyed) exitApiMisuse(
        "detachWindow of window {s} as destroyed, which the X server didn't destroy",
        .{state.config.name(.window, index)},
    );
    windows.remove(window);
    log.info("detached window {s}", .{state.config.name(.window, index)});
    writeEmptyReply(state, writer);
    flush(writer);
}

/// Frees the window's renderer, if it has one, or keeps it while the GPU
/// can still be using it.
fn freeRenderer(loaded: *State.Loaded, window: *State.Window) void {
    const renderer = if (window.renderer) |*renderer| renderer else return;
    retireRenderer(
        loaded,
        &loaded.lists.retired_windows,
        window.index,
        renderer,
        null,
    );
    window.renderer = null;
}

/// The window or image whose frames a renderer draws, by its index.
const FrameOwner = union(enum) {
    window: usize,
    image: usize,

    /// Its frame's index in Arrays.frames, where the windows' come first.
    fn frameIndex(owner: FrameOwner, window_count: usize) usize {
        return switch (owner) {
            .window => |index| index,
            .image => |index| window_count + index,
        };
    }

    fn named(
        owner: FrameOwner,
        config: *const proto.ConfigView,
    ) std.fmt.Alt(Named, formatNamed) {
        return .{ .data = .{ .owner = owner, .config = config } };
    }

    const Named = struct { owner: FrameOwner, config: *const proto.ConfigView };

    fn formatNamed(named_owner: Named, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (named_owner.owner) {
            inline else => |index, tag| try writer.print("{t} {s}", .{
                tag,
                named_owner.config.name(@field(proto.Record.Kind, @tagName(tag)), index),
            }),
        }
    }
};

/// The modifiers the window's images can have, none without dma-bufs: on
/// Wayland the device's, which the compositor takes. Null on X11 with
/// dma-bufs, when it asked the X server which it takes for the window, whose
/// reply finishes the request.
fn windowModifiers(
    state: *State,
    loaded: *const State.Loaded,
    handle: u32,
    request: X11.RoundTrip.Request,
) ?[]const u64 {
    const modifiers = loaded.device.dmabuf_modifiers;
    switch (state.display) {
        .wayland, .headless => return modifiers,
        .x11 => |*connection| {
            if (!connection.dri3Modifiers() or modifiers.len == 0) return &.{};
            connection.sendGetSupportedModifiers(state.shared.status, handle, request);
            return null;
        },
    }
}

/// A DRM device node, by its device number.
const DrmDevice = struct {
    major: u32,
    minor: u32,

    /// 0 is no device.
    fn fromDevT(dev: u64) ?DrmDevice {
        if (dev == 0) return null;
        return .{
            .major = @intCast(((dev >> 8) & 0xfff) | ((dev >> 32) & 0xfffff000)),
            .minor = @intCast((dev & 0xff) | ((dev >> 12) & 0xffffff00)),
        };
    }
};

/// The device's render node, whose DRM syncobj timelines give the Wayland
/// compositor each window buffer's acquire and release points.
const Drm = struct {
    fd: std.os.linux.fd_t,
    /// Signaled when a release point that watch was given is.
    release_eventfd: std.os.linux.fd_t,

    /// Null if the node has no syncobj timelines.
    fn open(
        node: DrmDevice,
        name: []const u8,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!?Drm {
        var path_buffer: ["/dev/char/4294967295:4294967295".len + 1]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(
            &path_buffer,
            "/dev/char/{d}:{d}",
            .{ node.major, node.minor },
            0,
        ) catch unreachable;
        const fd = switch (linux.open(.cwd, path, .{ .ACCMODE = .RDWR }, 0)) {
            .fd => |fd| fd,
            .errno => |e| return message.set(.{ .drm = .{
                .call = .open_render_node,
                .errno = @backingInt(e),
            } }),
        };
        errdefer linux.close(.flush_unreachable, fd);
        var cap: extern struct { capability: u64, value: u64 } = .{
            .capability = drm_cap_syncobj_timeline,
            .value = 0,
        };
        switch (ioctl(fd, 0x0c, @TypeOf(cap), &cap)) {
            .SUCCESS => {},
            // a kernel before Linux 5.2, which doesn't know the capability
            .INVAL => cap.value = 0,
            else => |e| return message.set(.{ .drm = .{
                .call = .get_cap,
                .errno = @backingInt(e),
            } }),
        }
        if (cap.value == 0) {
            log.info(
                "{s}'s render node has no syncobj timelines: windows get no explicit sync",
                .{name},
            );
            linux.close(.flush_unreachable, fd);
            return null;
        }
        const release_eventfd = switch (linux.eventfd.create(0, .{}, .{})) {
            .fd => |eventfd| eventfd,
            .errno => |e| return message.set(.{ .drm = .{
                .call = .eventfd,
                .errno = @backingInt(e),
            } }),
        };
        // watch's DRM_IOCTL_SYNCOBJ_EVENTFD came in Linux 6.6. Given no syncobj,
        // it fails with ENOENT, and a kernel without it fails with EINVAL.
        var probe: EventfdArgs = .{
            .handle = 0,
            .flags = 0,
            .point = 0,
            .fd = release_eventfd,
            .pad = 0,
        };
        switch (ioctl(fd, 0xcf, EventfdArgs, &probe)) {
            .NOENT => {},
            .INVAL => {
                log.info(
                    "the kernel has no DRM_IOCTL_SYNCOBJ_EVENTFD, which came in Linux 6.6: " ++
                        "windows get no explicit sync",
                    .{},
                );
                linux.close(.flush_unreachable, release_eventfd);
                linux.close(.flush_unreachable, fd);
                return null;
            },
            else => |e| errExit(
                "DRM_IOCTL_SYNCOBJ_EVENTFD with no syncobj failed with errno {d}, " ++
                    "neither ENOENT nor EINVAL",
                .{@backingInt(e)},
            ),
        }
        return .{ .fd = fd, .release_eventfd = release_eventfd };
    }

    fn close(drm: *const Drm) void {
        linux.close(.flush_unreachable, drm.release_eventfd);
        linux.close(.flush_unreachable, drm.fd);
    }

    fn createTimeline(drm: *const Drm, message: *proto.ErrorMessage) error{ErrorMessage}!u32 {
        var create: extern struct { handle: u32, flags: u32 } = .{ .handle = 0, .flags = 0 };
        return switch (ioctl(drm.fd, 0xbf, @TypeOf(create), &create)) {
            .SUCCESS => create.handle,
            else => |e| message.set(.{ .drm = .{
                .call = .syncobj_create,
                .errno = @backingInt(e),
            } }),
        };
    }

    fn destroyTimeline(drm: *const Drm, handle: u32) void {
        var destroy: extern struct { handle: u32, pad: u32 } = .{ .handle = handle, .pad = 0 };
        switch (ioctl(drm.fd, 0xc0, @TypeOf(destroy), &destroy)) {
            .SUCCESS => {},
            else => |e| std.debug.panic(
                "DRM_IOCTL_SYNCOBJ_DESTROY failed, errno {d}",
                .{@backingInt(e)},
            ),
        }
    }

    /// A new fd of the timeline, which the caller closes.
    fn exportTimeline(
        drm: *const Drm,
        handle: u32,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!std.os.linux.fd_t {
        var args: SyncobjHandle = .{ .handle = handle, .flags = 0, .fd = -1, .pad = 0, .point = 0 };
        return switch (ioctl(drm.fd, 0xc1, SyncobjHandle, &args)) {
            .SUCCESS => args.fd,
            else => |e| message.set(.{ .drm = .{
                .call = .syncobj_handle_to_fd,
                .errno = @backingInt(e),
            } }),
        };
    }

    fn signal(drm: *const Drm, handle: u32, point: u64) void {
        var array = timelineArray(&handle, &point);
        switch (ioctl(drm.fd, 0xcd, TimelineArray, &array)) {
            .SUCCESS => {},
            else => |e| errExit(
                "DRM_IOCTL_SYNCOBJ_TIMELINE_SIGNAL failed, errno {d}",
                .{@backingInt(e)},
            ),
        }
    }

    /// The timeline's last signaled point.
    fn signaledPoint(drm: *const Drm, handle: u32) u64 {
        var point: u64 = 0;
        var array = timelineArray(&handle, &point);
        switch (ioctl(drm.fd, 0xcb, TimelineArray, &array)) {
            .SUCCESS => return point,
            else => |e| errExit("DRM_IOCTL_SYNCOBJ_QUERY failed, errno {d}", .{@backingInt(e)}),
        }
    }

    /// Signals release_eventfd once the point is.
    fn watch(drm: *const Drm, handle: u32, point: u64) void {
        var args: EventfdArgs = .{
            .handle = handle,
            .flags = 0,
            .point = point,
            .fd = drm.release_eventfd,
            .pad = 0,
        };
        switch (ioctl(drm.fd, 0xcf, EventfdArgs, &args)) {
            .SUCCESS => {},
            else => |e| errExit("DRM_IOCTL_SYNCOBJ_EVENTFD failed, errno {d}", .{@backingInt(e)}),
        }
    }

    const drm_cap_syncobj_timeline = 0x14;
    const EventfdArgs = extern struct { handle: u32, flags: u32, point: u64, fd: i32, pad: u32 };
    const SyncobjHandle = extern struct { handle: u32, flags: u32, fd: i32, pad: u32, point: u64 };
    const TimelineArray = extern struct {
        handles: u64,
        points: u64,
        count_handles: u32,
        flags: u32,
    };

    fn timelineArray(handle: *const u32, point: *const u64) TimelineArray {
        return .{
            .handles = @intFromPtr(handle),
            .points = @intFromPtr(point),
            .count_handles = 1,
            .flags = 0,
        };
    }

    /// DRM_IOWR(nr, T).
    fn ioctl(fd: std.os.linux.fd_t, comptime nr: u8, comptime T: type, arg: *T) std.os.linux.E {
        const request = std.os.linux.IOCTL.IOWR('d', nr, T);
        while (true) {
            const errno = std.os.linux.errno(std.os.linux.ioctl(fd, request, @intFromPtr(arg)));
            if (errno != .INTR) return errno;
        }
    }
};

/// A Wayland window buffer's DRM syncobj timeline.
const Timeline = struct {
    handle: u32,
    /// The point the compositor signals once it's done with the buffer's last
    /// commit, 0 before one. That commit's acquire point is the one before.
    release_point: u64 = 0,
};

/// The X server's GPU, from the fd that came with DRI3 Open's reply.
fn takeDri3Device(connection: *X11) DrmDevice {
    const fd = connection.received_fd orelse
        errExit("the X server sent DRI3 Open's reply without its fd", .{});
    connection.received_fd = null;
    defer linux.close(.flush_unreachable, fd);
    var statx: std.os.linux.Statx = undefined;
    switch (std.os.linux.errno(std.os.linux.statx(
        fd,
        "",
        std.os.linux.AT.EMPTY_PATH,
        .{ .TYPE = true },
        &statx,
    ))) {
        .SUCCESS => {},
        else => |e| errExit("statx of DRI3 Open's fd failed, errno {d}", .{@backingInt(e)}),
    }
    if (statx.mode & std.os.linux.S.IFMT != std.os.linux.S.IFCHR) errExit(
        "DRI3 Open gave an fd of mode 0o{o}, not a device",
        .{statx.mode},
    );
    log.info("the X server renders with DRM device {d}:{d}", .{
        statx.rdev_major,
        statx.rdev_minor,
    });
    return .{ .major = statx.rdev_major, .minor = statx.rdev_minor };
}

/// From GetSupportedModifiers' reply, those of the device's modifiers the X
/// server takes for the window, which this moves to the front of the device's.
fn keepX11WindowModifiers(
    state: *State,
    reply: x11.servermsg.Reply,
    window_index: u32,
) []const u64 {
    const connection = &state.display.x11;
    const modifiers = state.load_state.device_loaded.device.dmabuf_modifiers;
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
    log.info("window {s}: the X server takes {d} of the device's {d} dma-buf modifiers", .{
        state.config.name(.window, window_index),
        count,
        modifiers.len,
    });
    return modifiers[0..count];
}

/// Grows the window's memfd to size, before sop maps it for a renderer.
/// The GPU's copies into a mapping past the memfd's end would be a SIGBUS in
/// a driver thread. The memfd was grown before the request, so a short one is
/// a broken vow.
fn checkMemfdSize(
    memfd: std.os.linux.fd_t,
    size: u32,
    comptime what: []const u8,
    name: []const u8,
) void {
    const actual = switch (linux.fileSize(memfd)) {
        .size => |actual| actual,
        .errno => |e| errExit("statx of {s} {s}'s memfd failed, errno {d}", .{
            what,
            name,
            @backingInt(e),
        }),
    };
    if (actual < size) errExit("the app's memfd for {s} {s} is {d} bytes, not {d}", .{
        what,
        name,
        actual,
        size,
    });
}

fn growX11Memfd(
    memfd_sizes: []u32,
    index: u32,
    size: u32,
    message: *proto.ErrorMessage,
) error{ErrorMessage}!void {
    if (size <= memfd_sizes[index]) return;
    const memfd = proto.fds.window_base + @as(std.os.linux.fd_t, @intCast(index));
    const truncate_errno = linux.ftruncate(memfd, size);
    if (truncate_errno != .SUCCESS) {
        return message.set(.{ .ftruncate_window_memfd = .{
            .process = .sop,
            .size = size,
            .errno = @backingInt(truncate_errno),
        } });
    }
    memfd_sizes[index] = size;
}

/// The renderer's target, one of these:
/// - The window's dma-bufs.
/// - Linear dma-bufs the GPU copies its frames into, on an X server without
///   DRI3 1.2.
/// - Memory the GPU copies its frames into: its memfd, which sop grows first
///   on X11, and vow grew on Wayland, or with host_memory dma_buf, memory the
///   renderer exports.
fn windowTarget(
    state: *State,
    loaded: *const State.Loaded,
    window: proto.Request.Window,
    modifiers: []const u64,
    message: *proto.ErrorMessage,
) error{ErrorMessage}!Renderer.Target {
    const count = state.config.window_buffering.count(u8);
    if (modifiers.len != 0) return .{ .dmabuf = .{
        .modifiers = modifiers,
        .images = loaded.lists.rendererImages(
            Renderer.DmabufImage,
            state.arrays.dmabuf_images,
            count,
            window.index,
        ),
    } };
    if (loaded.device.linear_copies) return .{
        .linear = loaded.lists.rendererImages(
            Renderer.LinearImage,
            state.arrays.linear_images,
            count,
            window.index,
        ),
    };
    const frame_count: u32 = switch (state.display) {
        .x11 => 1,
        .wayland => state.config.window_buffering.count(u8),
        .headless => unreachable,
    };
    switch (loaded.device.host_memory) {
        .memfd => {},
        .dma_buf => return .{ .readback = .{ .frame_count = frame_count, .memory = .dma_buf } },
    }
    const size = proto.framesMemfdSize(window.width, window.height, frame_count);
    switch (state.display) {
        .x11 => try growX11Memfd(state.arrays.x11_memfd_sizes, window.index, size, message),
        .wayland, .headless => {},
    }
    const memfd = proto.fds.window_base + @as(std.os.linux.fd_t, @intCast(window.index));
    checkMemfdSize(memfd, size, "window", state.config.name(.window, window.index));
    return .{ .readback = .{
        .frame_count = frame_count,
        .memory = .{ .memfd = switch (linux.mmap(.shared_rw, memfd, size)) {
            .mapped => |mapped| mapped,
            .errno => |e| return message.set(.{ .mmap_window_memfd = @backingInt(e) }),
        } },
    } };
}

fn overMaxImageDimension(loaded: *const State.Loaded, width: u16, height: u16) ?proto.ErrorMessage {
    const limit = loaded.device.max_image_dimension_2d;
    if (@max(width, height) <= limit) return null;
    return .{ .over_max_image_dimension = .{ .width = width, .height = height, .limit = limit } };
}

/// vow checks the same, so a size over the limit is a broken vow.
fn checkWindowSize(
    comptime call: []const u8,
    config: *const proto.ConfigView,
    index: u32,
    width: u16,
    height: u16,
) void {
    const name = config.name(.window, index);
    if (width == 0 or height == 0) exitApiMisuse(
        call ++ " of window {s} at {d}x{d}, with no pixels",
        .{ name, width, height },
    );
    if (!proto.framesFit(width, height, config.window_buffering.count(u8))) errExit(
        "the app sent window {s} at {d}x{d}, over the shared memory vow allows",
        .{ name, width, height },
    );
}

fn resizeWindow(state: *State, writer: *linux.FdWriter, resize: proto.Request.Resize) void {
    if (resize.index >= state.config.windows.len) errExit(
        "the app sent window {d}, but its configuration has {d}",
        .{ resize.index, state.config.windows.len },
    );
    checkWindowSize("resizeWindow", &state.config, resize.index, resize.width, resize.height);
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => null,
        .device_loaded => |*loaded| if (loaded.lists.windows.contains(resize.index))
            loaded
        else
            null,
    } orelse exitApiMisuse("resizeWindow of window {s} when it isn't attached", .{
        state.config.name(.window, resize.index),
    });
    const window = loaded.lists.windows.get(resize.index);
    // until the X server's reply, the window draws at its old size
    const modifiers = windowModifiers(state, loaded, window.handle, .{
        .resize_window = resize,
    }) orelse return;
    finishResizeWindow(state, writer, resize, modifiers);
}

fn finishResizeWindow(
    state: *State,
    writer: *linux.FdWriter,
    resize: proto.Request.Resize,
    modifiers: []const u64,
) void {
    const loaded = &state.load_state.device_loaded;
    const window = loaded.lists.windows.get(resize.index);
    // a frame still on the GPU stays pending, drawn again at the new size
    // once the GPU is done with the old renderer, since waiting for it would
    // hang on a GPU that never finishes it
    switch (window.frame) {
        .on_gpu => |on_gpu| {
            retireRenderer(
                loaded,
                &loaded.lists.retired_windows,
                resize.index,
                &window.renderer.?,
                on_gpu.sync_file,
            );
            window.renderer = null;
            window.frame = .pending;
        },
        .idle, .pending, .failed => freeRenderer(loaded, window),
    }
    switch (window.presenter) {
        .x11 => {},
        // the app sends buffers for the new size right after the reply, and
        // a frame left pending is drawn into them
        .wayland => |*presenter| presenter.buffers = null,
    }
    const reply: proto.ResizeWindowReply = blk: {
        if (overMaxImageDimension(loaded, resize.width, resize.height)) |message| {
            break :blk .{ .err = message };
        }
        const target = target: {
            var message: proto.ErrorMessage = undefined;
            break :target windowTarget(
                state,
                loaded,
                window.request(resize.width, resize.height),
                modifiers,
                &message,
            ) catch
                break :blk .{ .err = message };
        };
        const renderer = renderer: {
            var message: proto.ErrorMessage = undefined;
            break :renderer Renderer.init(
                loaded,
                resize.width,
                resize.height,
                target,
                &message,
            ) catch break :blk .{ .err = message };
        };
        switch (window.presenter) {
            .x11 => |*presenter| {
                var message: proto.ErrorMessage = undefined;
                state.display.x11.resizeWindow(
                    presenter,
                    window.request(resize.width, resize.height),
                    &renderer,
                    loaded,
                    state.arrays.x11_memfd_sizes[window.index],
                    state.shared.windowImages(window.index),
                    &message,
                ) catch {
                    renderer.deinit(&loaded.device);
                    break :blk .{ .err = message };
                };
            },
            .wayland => {},
        }
        window.renderer = renderer;
        if (window.frame == .failed) window.frame = .idle;
        log.info("resized window {s} to {d}x{d}", .{
            state.config.name(.window, resize.index),
            resize.width,
            resize.height,
        });
        break :blk .success;
    };
    switch (reply) {
        .success => {},
        // a frame left pending has no renderer to draw it, nor does one the
        // app submitted before the resize that sop hasn't taken, since the
        // socket goes before the frame eventfd: the app waits for this reply,
        // so it submitted none since
        .err => {
            if (window.frame == .pending) window.frame = .idle;
            _ = isSet(state.shared.window_syncs[resize.index].submitted.swap(.clear, .acquire), "submitted");
        },
    }
    writeReply(state, writer, proto.ResizeWindowReply, &reply);
    flush(writer);
}

fn windowBuffers(
    state: *State,
    writer: *linux.FdWriter,
    set: proto.Request.WindowBuffers,
) void {
    const loaded = waylandWindow(state, "windowBuffers", set.index);
    const window = loaded.lists.windows.get(set.index);
    const presenter = &window.presenter.wayland;
    if (presenter.buffers != null) exitApiMisuse(
        "windowBuffers of window {s} when it has buffers for its size",
        .{state.config.name(.window, set.index)},
    );
    if (window.renderer == null) exitApiMisuse(
        "windowBuffers of window {s} after its resize failed",
        .{state.config.name(.window, set.index)},
    );
    const explicit = set.syncobj_surface != 0;
    if (explicit != (presenter.timelines != null)) exitApiMisuse(
        "windowBuffers of window {s} {s} a syncobj surface, but its images came {s} timelines",
        .{
            state.config.name(.window, set.index),
            if (explicit) "with" else "without",
            if (presenter.timelines != null) "with" else "without",
        },
    );
    const slots = state.shared.windowImages(set.index);
    if (explicit and std.mem.indexOfScalar(u32, slots.timelines, 0) != null) exitApiMisuse(
        "windowBuffers of window {s} with a syncobj surface, but timeline objects {any}",
        .{ state.config.name(.window, set.index), slots.timelines },
    );
    for (slots.released) |*released| released.store(.set, .seq_cst);
    state.shared.window_syncs[set.index].release_wanted.store(.clear, .seq_cst);
    presenter.buffers = .{ .syncobj_surface = set.syncobj_surface };
    drawPendingFrame(state, writer, loaded, window);
}

/// Wayland: the first of the window's buffers the compositor is done with.
fn releasedBuffer(
    state: *const State,
    loaded: *const State.Loaded,
    window: *const State.Window,
) ?usize {
    if (window.presenter.wayland.timelines) |timelines| {
        const drm = &loaded.device.drm.?;
        for (timelines, 0..) |*timeline, buffer| {
            if (timeline.release_point == 0 or
                drm.signaledPoint(timeline.handle) >= timeline.release_point) return buffer;
        }
        return null;
    }
    for (state.shared.windowImages(window.index).released, 0..) |*released, buffer| {
        if (isSet(released.load(.seq_cst), "released")) return buffer;
    }
    return null;
}

/// Wayland: draws each frame left pending for a buffer, once the app
/// released one.
fn drawReleasedFrames(state: *State, writer: *linux.FdWriter) void {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => return,
        .device_loaded => |*loaded| loaded,
    };
    for (loaded.lists.windows.items) |*window| {
        const presenter = switch (window.presenter) {
            .x11 => continue,
            .wayland => |*presenter| presenter,
        };
        if (window.frame != .pending or presenter.buffers == null or
            loaded.lists.retired_windows.contains(window.index)) continue;
        const buffer = releasedBuffer(state, loaded, window) orelse continue;
        window.frame = .idle;
        storeOperation(state, .draw_pending_frame, window.index);
        drawFrame(state, writer, loaded, window, buffer);
    }
}

/// Under submit's timeout, as taking the frame would have been.
fn drawPendingFrame(
    state: *State,
    writer: *linux.FdWriter,
    loaded: *State.Loaded,
    window: *State.Window,
) void {
    if (window.frame != .pending) return;
    window.frame = .idle;
    storeOperation(state, .draw_pending_frame, window.index);
    drawWhenReady(state, writer, loaded, window);
}

/// The device that the Wayland window at index is attached with.
fn waylandWindow(state: *State, request: []const u8, index: u32) *State.Loaded {
    if (index >= state.config.windows.len) errExit(
        "the app sent window {d}, but its configuration has {d}",
        .{ index, state.config.windows.len },
    );
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => null,
        .device_loaded => |*loaded| if (loaded.lists.windows.contains(index)) loaded else null,
    } orelse exitApiMisuse("{s} of window {s} when it isn't attached", .{
        request,
        state.config.name(.window, index),
    });
    return switch (loaded.lists.windows.get(index).presenter) {
        .x11 => exitApiMisuse("{s} of window {s} on X11", .{
            request,
            state.config.name(.window, index),
        }),
        .wayland => loaded,
    };
}

fn windowImages(state: *State, writer: *linux.FdWriter, index: u32) void {
    const loaded = waylandWindow(state, "windowImages", index);
    const window = loaded.lists.windows.get(index);
    const renderer = if (window.renderer) |*renderer| renderer else exitApiMisuse(
        "windowImages of window {s} after its resize failed",
        .{state.config.name(.window, index)},
    );
    if (renderer.target != .dmabuf) exitApiMisuse(
        "windowImages of window {s}, which doesn't get dma-bufs",
        .{state.config.name(.window, index)},
    );
    const count = state.config.window_buffering.count(u8);
    // the images' then their timelines', which every WindowBuffering's fit
    var fds: [linux.max_fds_per_message]std.os.linux.fd_t = undefined;
    {
        var message: proto.ErrorMessage = undefined;
        renderer.exportImages(loaded, state.shared.windowImages(index), fds[0..count], &message) catch {
            writeReply(state, writer, proto.WindowImagesReply, &.{ .err = message });
            flush(writer);
            return;
        };
    }
    var fd_count: usize = count;
    defer for (fds[0..fd_count]) |fd| linux.close(.flush_unreachable, fd);
    if (loaded.device.drm) |*drm| {
        const presenter = &window.presenter.wayland;
        if (presenter.timelines) |old| for (old) |*timeline| drm.destroyTimeline(timeline.handle);
        presenter.timelines = null;
        const timelines = state.arrays.timelines[count * index ..][0..count];
        var timeline_count: usize = 0;
        var message: proto.ErrorMessage = undefined;
        for (timelines) |*timeline| {
            const handle = drm.createTimeline(&message) catch break;
            timeline.* = .{ .handle = handle };
            timeline_count += 1;
            fds[fd_count] = drm.exportTimeline(handle, &message) catch break;
            fd_count += 1;
        } else {
            presenter.timelines = timelines;
            writeReplyWithFds(state, writer, proto.WindowImagesReply, &.success, fds[0..fd_count]);
            return;
        }
        for (timelines[0..timeline_count]) |*timeline| drm.destroyTimeline(timeline.handle);
        writeReply(state, writer, proto.WindowImagesReply, &.{ .err = message });
        flush(writer);
        return;
    }
    writeReplyWithFds(state, writer, proto.WindowImagesReply, &.success, fds[0..fd_count]);
}

fn windowFrames(state: *State, writer: *linux.FdWriter, index: u32) void {
    const loaded = waylandWindow(state, "windowFrames", index);
    const window = loaded.lists.windows.get(index);
    const renderer = if (window.renderer) |*renderer| renderer else exitApiMisuse(
        "windowFrames of window {s} after its resize failed",
        .{state.config.name(.window, index)},
    );
    const exported = switch (renderer.target) {
        .readback => |*readback| readback.memfd_mapping == null,
        .dmabuf, .linear => false,
    };
    if (!exported) exitApiMisuse(
        "windowFrames of window {s}, whose frames don't go in exported memory",
        .{state.config.name(.window, index)},
    );
    const fd = blk: {
        var message: proto.ErrorMessage = undefined;
        break :blk renderer.exportFrames(loaded, &message) catch {
            writeReply(state, writer, proto.WindowFramesReply, &.{ .err = message });
            flush(writer);
            return;
        };
    };
    defer linux.close(.flush_unreachable, fd);
    writeReplyWithFds(state, writer, proto.WindowFramesReply, &.success, &.{fd});
}

/// Sends the reply with fds attached, in a send of its own after what the
/// writer has buffered.
fn writeReplyWithFds(
    state: *const State,
    writer: *linux.FdWriter,
    comptime Reply: type,
    reply: *const Reply,
    fds: []const std.os.linux.fd_t,
) void {
    var bytes: [1 + proto.maxPayloadSize(Reply)]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&bytes);
    writeReplyTo(state, &fixed, Reply, reply) catch unreachable;
    const message = fixed.buffered();
    flush(writer);
    switch (linux.sendWithFds(
        proto.fds.socket,
        message,
        fds,
        std.os.linux.MSG.NOSIGNAL,
    )) {
        .size => |size| if (size != message.len) errExit(
            "sent {d} of the {d} bytes of a {s}",
            .{ size, message.len, @typeName(Reply) },
        ),
        .errno => |e| switch (e) {
            // the main loop sees the hang-up next
            .PIPE, .CONNRESET => {},
            else => errExit("send of a {s} to the app failed, errno {d}", .{ @typeName(Reply), e }),
        },
    }
}

/// A new fd of the memory's dma-buf, which the caller closes.
fn exportMemory(
    device: vk.DeviceProxy,
    memory: vk.DeviceMemory,
    message: *proto.ErrorMessage,
) error{ErrorMessage}!std.os.linux.fd_t {
    var fd: std.os.linux.fd_t = undefined;
    switch (device.wrapper.dispatch.vkGetMemoryFdKHR.?(device.handle, &.{
        .memory = memory,
        .handle_type = .{ .dma_buf_ext = true },
    }, &fd)) {
        .success => {},
        else => |result| return message.set(.{ .vkGetMemoryFdKHR = result }),
    }
    // Vulkan doesn't say whether the driver sets it
    linux.setCloexec(fd);
    return fd;
}

fn createImage(state: *State, writer: *linux.FdWriter, image: proto.Request.Image) void {
    if (image.index >= state.config.images.len) errExit(
        "the app sent image {d}, but its configuration has {d}",
        .{ image.index, state.config.images.len },
    );
    if (image.width == 0 or image.height == 0) exitApiMisuse(
        "createImage of image {s} at {d}x{d}, with no pixels",
        .{ state.config.name(.image, image.index), image.width, image.height },
    );
    if (!proto.framesFit(image.width, image.height, 1)) errExit(
        "the app sent image {s} at {d}x{d}, over the shared memory vow allows",
        .{ state.config.name(.image, image.index), image.width, image.height },
    );
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => exitApiMisuse(
            "createImage of image {s} before createDevice",
            .{state.config.name(.image, image.index)},
        ),
        .device_loaded => |*loaded| loaded,
    };
    if (loaded.lists.images.contains(image.index)) exitApiMisuse(
        "createImage of image {s} when it's created",
        .{state.config.name(.image, image.index)},
    );
    // the pixels' dma-buf, sent with a successful reply with host_memory
    // dma_buf
    var pixels_fd: ?std.os.linux.fd_t = null;
    const reply: proto.CreateImageReply = blk: {
        if (overMaxImageDimension(loaded, image.width, image.height)) |message| {
            break :blk .{ .err = message };
        }
        const memory: @FieldType(@FieldType(Renderer.Target, "readback"), "memory") =
            switch (loaded.device.host_memory) {
                .memfd => memory: {
                    const memfd = proto.fds.image(state.config.windows.len, image.index);
                    const size = proto.framesMemfdSize(image.width, image.height, 1);
                    checkMemfdSize(memfd, size, "image", state.config.name(.image, image.index));
                    break :memory .{ .memfd = switch (linux.mmap(.shared_rw, memfd, size)) {
                        .mapped => |mapped| mapped,
                        .errno => |e| break :blk .{ .err = .{ .mmap_image_memfd = .{
                            .process = .sop,
                            .errno = @backingInt(e),
                        } } },
                    } };
                },
                .dma_buf => .dma_buf,
            };
        const renderer = renderer: {
            var message: proto.ErrorMessage = undefined;
            break :renderer Renderer.init(
                loaded,
                image.width,
                image.height,
                .{ .readback = .{ .frame_count = 1, .memory = memory } },
                &message,
            ) catch break :blk .{ .err = message };
        };
        if (memory == .dma_buf) {
            var message: proto.ErrorMessage = undefined;
            pixels_fd = renderer.exportFrames(loaded, &message) catch {
                renderer.deinit(&loaded.device);
                break :blk .{ .err = message };
            };
        }
        loaded.lists.images.add(.{ .index = image.index, .renderer = renderer });
        log.info("created image {s} at {d}x{d}", .{
            state.config.name(.image, image.index),
            image.width,
            image.height,
        });
        break :blk .success;
    };
    if (pixels_fd) |fd| {
        writeReplyWithFds(state, writer, proto.CreateImageReply, &reply, &.{fd});
        linux.close(.flush_unreachable, fd);
    } else {
        writeReply(state, writer, proto.CreateImageReply, &reply);
        flush(writer);
    }
}

fn destroyImage(state: *State, writer: *linux.FdWriter, index: u32) void {
    const loaded = createdImage(state, "destroyImage", index);
    const image = loaded.lists.images.get(index);
    if (image.draw == .on_gpu) exitApiMisuse(
        "destroyImage of image {s} while it's drawn",
        .{state.config.name(.image, index)},
    );
    retireRenderer(
        loaded,
        &loaded.lists.retired_images,
        index,
        &image.renderer,
        null,
    );
    loaded.lists.images.remove(image);
    log.info("destroyed image {s}", .{state.config.name(.image, index)});
    writeEmptyReply(state, writer);
    flush(writer);
}

/// Submits the image's frame, which finishImageDraw finishes.
fn drawImage(state: *State, writer: *linux.FdWriter, index: u32) void {
    const loaded = createdImage(state, "drawImage", index);
    const image = loaded.lists.images.get(index);
    switch (image.draw) {
        .none, .drawn => {},
        .on_gpu => exitApiMisuse("drawImage of image {s} while it's drawn", .{
            state.config.name(.image, index),
        }),
        .failed => exitApiMisuse(
            "drawImage of image {s} after its last draw failed, before it's created again",
            .{state.config.name(.image, index)},
        ),
    }
    const sync_file = blk: {
        var message: proto.ErrorMessage = undefined;
        break :blk image.renderer.render(
            loaded,
            state,
            .{ .image = index },
            null,
            &message,
        ) catch return imageDrawn(writer, image, &message);
    };
    if (sync_file) |fd| {
        image.draw = .{ .on_gpu = fd };
    } else {
        // a device without sync files, or done already
        finishImageDraw(writer, loaded, image);
    }
}

/// Sends the image's ImageDrawn, once the GPU is done with its frame.
fn finishImageDraw(writer: *linux.FdWriter, loaded: *State.Loaded, image: *State.Image) void {
    const sync_file = switch (image.draw) {
        .on_gpu => |sync_file| sync_file,
        .none, .drawn, .failed => null,
    };
    defer if (sync_file) |fd| linux.close(.flush_unreachable, fd);
    {
        var message: proto.ErrorMessage = undefined;
        image.renderer.waitFrame(loaded, sync_file, &message) catch
            return imageDrawn(writer, image, &message);
    }
    imageDrawn(writer, image, null);
}

fn imageDrawn(
    writer: *linux.FdWriter,
    image: *State.Image,
    failure: ?*const proto.ErrorMessage,
) void {
    image.draw = if (failure == null) .drawn else .failed;
    const drawn: proto.ImageDrawn = .{
        .image = image.index,
        .result = if (failure) |message| .{ .err = message.* } else .success,
    };
    drawn.write(&writer.interface) catch writeFailed(writer);
    flush(writer);
}

/// The device that the image at index is created with.
fn createdImage(state: *State, request: []const u8, index: u32) *State.Loaded {
    if (index >= state.config.images.len) errExit(
        "the app sent image {d}, but its configuration has {d}",
        .{ index, state.config.images.len },
    );
    switch (state.load_state) {
        .init, .vulkan_loaded => {},
        .device_loaded => |*loaded| if (loaded.lists.images.contains(index)) return loaded,
    }
    exitApiMisuse("{s} of image {s} when it isn't created", .{
        request,
        state.config.name(.image, index),
    });
}

/// Takes the frame of each window the app submitted one for since the
/// eventfd last woke sop.
fn takeFrames(state: *State, writer: *linux.FdWriter) void {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => return,
        .device_loaded => |*loaded| loaded,
    };
    for (loaded.lists.windows.items) |*window| {
        const index = window.index;
        if (!isSet(state.shared.window_syncs[index].submitted.swap(.clear, .acquire), "submitted")) continue;
        storeOperation(state, .take_frame, index);
        takeFrame(state, writer, loaded, window);
    }
}

fn takeFrame(
    state: *State,
    writer: *linux.FdWriter,
    loaded: *State.Loaded,
    window: *State.Window,
) void {
    const index = window.index;
    switch (window.frame) {
        .idle => {},
        .failed => exitApiMisuse(
            "a frame for window {s} after its last one failed, before a resize",
            .{state.config.name(.window, index)},
        ),
        .pending, .on_gpu => exitApiMisuse(
            "a frame for window {s} while its last one is in flight",
            .{state.config.name(.window, index)},
        ),
    }
    if (window.renderer == null) exitApiMisuse(
        "a frame for window {s} after its resize failed",
        .{state.config.name(.window, index)},
    );
    if (takeRefusal(window)) |*failure| return frameFailed(writer, window, failure);
    drawWhenReady(state, writer, loaded, window);
}

/// What a pending frame waits for, as drawWhenReady decides it.
fn pendingReason(loaded: *const State.Loaded, window: *const State.Window) []const u8 {
    if (loaded.lists.retired_windows.contains(window.index)) {
        return "the GPU never finished with the renderer from before its resize";
    }
    return switch (window.presenter) {
        .x11 => "the X server never sent IdleNotify for a pixmap",
        .wayland => |*presenter| if (presenter.buffers == null)
            "the app never sent the buffers for its size"
        else
            "the compositor never released a buffer",
    };
}

/// Draws the window's frame, or leaves it pending until there's a buffer to
/// draw it into and the GPU is done with the renderer from before.
fn drawWhenReady(
    state: *State,
    writer: *linux.FdWriter,
    loaded: *State.Loaded,
    window: *State.Window,
) void {
    const index = window.index;
    if (loaded.lists.retired_windows.contains(index)) {
        // drawn once the main loop frees it
        window.frame = .pending;
        return;
    }
    const buffer = switch (window.presenter) {
        .x11 => |*presenter| presenter.idlePixmap() orelse {
            // drawn once IdleNotify frees one
            window.frame = .pending;
            return;
        },
        .wayland => |*presenter| buffer: {
            if (presenter.buffers == null) {
                // drawn once the app sends new ones
                window.frame = .pending;
                return;
            }
            if (releasedBuffer(state, loaded, window)) |buffer| break :buffer buffer;
            if (presenter.timelines) |timelines| {
                // The release eventfd wakes sop for drawReleasedFrames. A
                // point that signaled since releasedBuffer signals it at once.
                const drm = &loaded.device.drm.?;
                for (timelines) |*timeline| drm.watch(timeline.handle, timeline.release_point);
                window.frame = .pending;
                return;
            }
            // seq_cst, with the app's store to released then swap of
            // release_wanted: either this load sees its release, or the app
            // sees release_wanted and wakes sop for drawReleasedFrames
            const shared = &state.shared.window_syncs[index];
            shared.release_wanted.store(.set, .seq_cst);
            const buffer = releasedBuffer(state, loaded, window) orelse {
                window.frame = .pending;
                return;
            };
            shared.release_wanted.store(.clear, .seq_cst);
            break :buffer buffer;
        },
    };
    drawFrame(state, writer, loaded, window, buffer);
}

/// Draws and presents the window's frame, or sends the app a FrameFailed.
fn drawFrame(
    state: *State,
    writer: *linux.FdWriter,
    loaded: *State.Loaded,
    window: *State.Window,
    /// The idle pixmap, or released Wayland buffer, to draw into.
    buffer: usize,
) void {
    // a failed resize drops the frame left pending, and takeFrame refuses one
    const renderer = &window.renderer.?;
    const sync_file = blk: {
        var message: proto.ErrorMessage = undefined;
        break :blk renderer.render(
            loaded,
            state,
            .{ .window = window.index },
            buffer,
            &message,
        ) catch return frameFailed(writer, window, &message);
    };
    if (sync_file) |fd| {
        window.frame = .{ .on_gpu = .{ .sync_file = fd, .buffer = buffer } };
    } else {
        finishFrame(state, writer, loaded, window, buffer, null);
    }
}

/// Finishes the window's frame the GPU is done with: its sync file is
/// readable.
fn finishGpuFrame(
    state: *State,
    writer: *linux.FdWriter,
    loaded: *State.Loaded,
    window: *State.Window,
) void {
    const on_gpu = window.frame.on_gpu;
    window.frame = .idle;
    finishFrame(state, writer, loaded, window, on_gpu.buffer, on_gpu.sync_file);
    linux.close(.flush_unreachable, on_gpu.sync_file);
}

/// Waits on the frame's fence, done with when its sync file is readable,
/// then presents it.
fn finishFrame(
    state: *State,
    writer: *linux.FdWriter,
    loaded: *State.Loaded,
    window: *State.Window,
    buffer: usize,
    /// Fired, when the frame gave one.
    sync_file: ?std.os.linux.fd_t,
) void {
    {
        var message: proto.ErrorMessage = undefined;
        window.renderer.?.waitFrame(loaded, sync_file, &message) catch
            return frameFailed(writer, window, &message);
    }
    if (takeRefusal(window)) |*failure| return frameFailed(writer, window, failure);
    state.shared.window_syncs[window.index].rendered.store(.set, .monotonic);
    presentFrame(state, loaded, window, buffer);
}

fn frameFailed(
    writer: *linux.FdWriter,
    window: *State.Window,
    message: *const proto.ErrorMessage,
) void {
    window.frame = .failed;
    const failed: proto.FrameFailed = .{
        .window = window.index,
        .err = message.*,
    };
    failed.write(&writer.interface) catch writeFailed(writer);
    flush(writer);
}

/// Shows the frame the renderer is done with, drawn into buffer.
fn presentFrame(
    state: *State,
    loaded: *const State.Loaded,
    window: *State.Window,
    buffer: usize,
) void {
    const renderer = &window.renderer.?;
    switch (window.presenter) {
        .x11 => |*presenter| state.display.x11.present(presenter, window.request(renderer.width, renderer.height), buffer),
        .wayland => |*presenter| {
            const buffers = &presenter.buffers.?;
            const slots = state.shared.windowImages(window.index);
            const sync: ?Wayland.Sync = if (presenter.timelines) |timelines| sync: {
                // the GPU is done with the frame, so its acquire point is
                // signaled now
                const drm = &loaded.device.drm.?;
                const timeline = &timelines[buffer];
                const acquire_point = timeline.release_point + 1;
                drm.signal(timeline.handle, acquire_point);
                timeline.release_point = acquire_point + 1;
                break :sync .{
                    .surface = buffers.syncobj_surface,
                    .timeline = slots.timelines[buffer],
                    .acquire_point = acquire_point,
                };
            } else sync: {
                slots.released[buffer].store(.clear, .seq_cst);
                break :sync null;
            };
            state.display.wayland.present(window.request(renderer.width, renderer.height), slots.buffers[buffer], sync);
        },
    }
}

/// For a request whose reply is only that it's done.
fn writeEmptyReply(state: *const State, writer: *linux.FdWriter) void {
    writeHeader(writer, .ofRequest(.reply, servedRequest(state)));
}

fn writeReply(
    state: *const State,
    writer: *linux.FdWriter,
    comptime Reply: type,
    reply: *const Reply,
) void {
    writeReplyTo(state, &writer.interface, Reply, reply) catch writeFailed(writer);
}

fn writeReplyTo(
    state: *const State,
    writer: *std.Io.Writer,
    comptime Reply: type,
    reply: *const Reply,
) error{WriteFailed}!void {
    try writer.writeByte(@bitCast(proto.Header.ofRequest(.reply, servedRequest(state))));
    try reply.write(writer);
}

/// Handles the X server's messages the reader has whole. One cut short stays
/// buffered, with its rest still in the socket, so poll sees it.
fn takeX11Messages(state: *State, writer: *linux.FdWriter) void {
    const connection = &state.display.x11;
    const reader = &connection.reader.interface;
    while (x11.serverMsgSize(reader.buffered())) |size| {
        if (size > reader.buffer.len) errExit(
            "the X server sent a message of {d} bytes, more than sop's buffer of {d}",
            .{ size, reader.buffer.len },
        );
        if (reader.bufferedLen() < size) return;
        // every message sop selects has one, KeymapNotify's aside
        const sequence = std.mem.readInt(u16, reader.buffered()[2..4], .little);
        const message_kind = connection.source.readKind() catch |e| connection.readFailed(e);
        // an error's own request is passed once the error is taken
        if (message_kind != .Error) passX11Sequence(state, sequence);
        switch (message_kind) {
            .Reply => {
                const reply = connection.source.read2(.Reply) catch |e| connection.readFailed(e);
                const round_trip = connection.round_trip orelse errExit(
                    "the X server sent a reply to request {d}, which wants none",
                    .{reply.sequence},
                );
                if (reply.sequence != round_trip.sequence) errExit(
                    "the X server sent a reply to request {d}, not to {t} {d}",
                    .{ reply.sequence, round_trip.request, round_trip.sequence },
                );
                connection.endRoundTrip(state.shared.status);
                switch (round_trip.request) {
                    .dri3_open => {
                        connection.source.discardRemaining() catch |e| connection.readFailed(e);
                        state.display_device = takeDri3Device(connection);
                    },
                    .attach_window => |window| finishAttachWindow(
                        state,
                        writer,
                        window,
                        keepX11WindowModifiers(state, reply, window.index),
                        .{},
                    ),
                    .resize_window => |resize| finishResizeWindow(
                        state,
                        writer,
                        resize,
                        keepX11WindowModifiers(state, reply, resize.index),
                    ),
                    .detach_window => |detach| {
                        connection.source.discardRemaining() catch |e| connection.readFailed(e);
                        finishDetachWindow(state, writer, detach.index, .{
                            .destroyed = detach.destroyed,
                        });
                    },
                }
            },
            .Error => {
                const err = connection.source.read2(.Error) catch |e| connection.readFailed(e);
                if (connection.round_trip) |round_trip| if (err.sequence == round_trip.sequence) {
                    connection.endRoundTrip(state.shared.status);
                    roundTripFailed(state, writer, round_trip.request, err);
                    continue;
                };
                const expected = x11RefusalError(state, writer, err) or x11RaceError(state, err);
                passX11Sequence(state, err.sequence);
                if (!expected) errExit("the X server sent error {f}", .{err});
            },
            .DestroyNotify => {
                const send_event = connection.source.sendEvent();
                const event = connection.source.read2(.DestroyNotify) catch |e|
                    connection.readFailed(e);
                // only the server's says the window is gone
                if (send_event) continue;
                const window = x11AttachedWindow(state, event.event) orelse errExit(
                    "the X server sent DestroyNotify for window {d}, which isn't attached",
                    .{@backingInt(event.event)},
                );
                // sop selects no SubstructureNotify
                if (event.window != event.event) errExit(
                    "the X server sent DestroyNotify for window {d} to window {d}",
                    .{ @backingInt(event.window), @backingInt(event.event) },
                );
                if (window.presenter.x11.destroyed) errExit(
                    "the X server sent DestroyNotify for window {d} after it was gone",
                    .{@backingInt(event.window)},
                );
                log.info("window {s}: another X11 client destroyed it", .{
                    state.config.name(.window, window.index),
                });
                x11WindowDestroyed(window);
            },
            // the rest StructureNotify selects
            inline .UnmapNotify,
            .MapNotify,
            .ReparentNotify,
            .ConfigureNotify,
            .GravityNotify,
            .CirculateNotify,
            => |_, kind| {
                const event = connection.source.read2(kind) catch |e| connection.readFailed(e);
                if (x11AttachedWindow(state, event.event) == null) errExit(
                    "the X server sent {t} for window {d}, which isn't attached",
                    .{ kind, @backingInt(event.event) },
                );
            },
            .GenericEvent => {
                const event = connection.source.read2(.GenericEvent) catch |e|
                    connection.readFailed(e);
                if (!event.isPresentIdleNotify(connection.present_opcode)) errExit(
                    "the X server sent unexpected generic event {}",
                    .{event},
                );
                const idle = connection.source.read3Full(.present_IdleNotify) catch |e|
                    connection.readFailed(e);
                pixmapIdle(state, writer, &idle);
            },
            // sent to every client
            .MappingNotify => connection.source.discardRemaining() catch |e|
                connection.readFailed(e),
            else => |kind| errExit("the X server sent unexpected message {}", .{kind}),
        }
    }
}

/// An error answering the request whose reply sop waits for.
fn roundTripFailed(
    state: *State,
    writer: *linux.FdWriter,
    request: X11.RoundTrip.Request,
    err: x11.servermsg.Error,
) void {
    switch (request) {
        .dri3_open => log.info("the X server's DRI3 Open failed with error {f}", .{err}),
        // GetSupportedModifiers'
        .attach_window => |window| {
            if (!x11WindowGone(err, window.handle)) errExit("the X server sent error {f}", .{err});
            log.info("window {s}: the X server has no window {d}, which another client " ++
                "destroyed", .{
                state.config.name(.window, window.index),
                window.handle,
            });
            finishAttachWindow(state, writer, window, &.{}, .{ .destroyed = true });
        },
        .resize_window => |resize| {
            const window = state.load_state.device_loaded.lists.windows.get(resize.index);
            // which its DestroyNotify, or an error naming it, said first
            if (!window.presenter.x11.destroyed or !x11WindowGone(err, window.handle)) errExit(
                "the X server sent error {f}",
                .{err},
            );
            finishResizeWindow(state, writer, resize, &.{});
        },
        .detach_window => errExit("the X server sent error {f}", .{err}),
    }
}

fn x11WindowGone(err: x11.servermsg.Error, handle: u32) bool {
    return switch (err.code) {
        .window, .drawable => err.generic == handle,
        else => false,
    };
}

/// An error among the requests that made or freed a window's pixmaps.
fn x11RefusalError(state: *State, writer: *linux.FdWriter, err: x11.servermsg.Error) bool {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => return false,
        .device_loaded => |*loaded| loaded,
    };
    for (loaded.lists.windows.items) |*window| {
        const presenter = &window.presenter.x11;
        if (presenter.freed) |freed| if (freed.contains(err.sequence)) {
            log.debug("window {s}: ignoring X11 error for what was never made: {f}", .{
                state.config.name(.window, window.index),
                err,
            });
            return true;
        };
        const made = presenter.made orelse continue;
        if (!made.contains(err.sequence)) continue;
        // x11RaceError marks it destroyed
        if (x11WindowGone(err, window.handle)) return false;
        if (presenter.destroyed or presenter.bare) {
            log.debug("window {s}: ignoring X11 error of its refused or destroyed window: {f}", .{
                state.config.name(.window, window.index),
                err,
            });
            return true;
        }
        log.info("window {s}: the X server refused its pixmaps: {f}", .{
            state.config.name(.window, window.index),
            err,
        });
        state.display.x11.freeRefused(presenter, window.index);
        const message: proto.ErrorMessage = .{ .x11_refused = .{
            .code = @backingInt(err.code),
            .major_opcode = @backingInt(err.major_opcode),
            .minor_opcode = err.minor_opcode,
        } };
        switch (window.frame) {
            .pending => frameFailed(writer, window, &message),
            // finishFrame or takeFrame fails it
            .on_gpu, .idle => presenter.failure = message,
            // it waits for a resize already
            .failed => {},
        }
        return true;
    }
    return false;
}

/// Ends the runs of requests that a message with sequence comes after.
fn passX11Sequence(state: *State, sequence: u16) void {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => return,
        .device_loaded => |*loaded| loaded,
    };
    for (loaded.lists.windows.items) |*window| {
        const presenter = &window.presenter.x11;
        if (presenter.made) |made| if (made.passedBy(sequence)) {
            presenter.made = null;
        };
        if (presenter.freed) |freed| if (freed.passedBy(sequence)) {
            presenter.freed = null;
        };
    }
}

/// The refusal a window's frame fails with, which it then forgets.
fn takeRefusal(window: *State.Window) ?proto.ErrorMessage {
    switch (window.presenter) {
        .x11 => |*presenter| {
            const failure = presenter.failure orelse return null;
            presenter.failure = null;
            return failure;
        },
        .wayland => return null,
    }
}

/// An error naming an attached window's ids: expected once the window is
/// gone, and how sop learns a window was gone before it selected its
/// DestroyNotify.
fn x11RaceError(state: *State, err: x11.servermsg.Error) bool {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => return false,
        .device_loaded => |*loaded| loaded,
    };
    for (loaded.lists.windows.items) |*window| {
        const ids = state.display.x11.windowIds(window.index, window.presenter.x11.pixmaps.len);
        const handle = window.handle;
        const pixmap = for (0..ids.pixmap_count) |index| {
            if (err.generic == @backingInt(ids.pixmap(index))) break true;
        } else false;
        const names = switch (err.code) {
            .window => err.generic == handle,
            .drawable => err.generic == handle or pixmap,
            .pixmap => pixmap,
            .gcontext => err.generic == @backingInt(ids.gc),
            else => false,
        };
        if (!names) continue;
        if (window.presenter.x11.destroyed) {
            log.debug("ignoring X11 error for window {s}, which is gone: {f}", .{
                state.config.name(.window, window.index),
                err,
            });
            return true;
        }
        if (!x11WindowGone(err, handle)) {
            if (!window.presenter.x11.bare) return false;
            log.debug("ignoring X11 error for window {s}, whose pixmaps were refused: {f}", .{
                state.config.name(.window, window.index),
                err,
            });
            return true;
        }
        log.info("window {s}: the X server has no window {d}, which another client " ++
            "destroyed", .{
            state.config.name(.window, window.index),
            handle,
        });
        x11WindowDestroyed(window);
        return true;
    }
    return false;
}

/// No IdleNotify comes for the window's pixmaps, which sop doesn't present
/// again, so they're idle, and a frame pending is dropped.
fn x11WindowDestroyed(window: *State.Window) void {
    const presenter = &window.presenter.x11;
    presenter.destroyed = true;
    presenter.setIdle();
    if (window.frame == .pending) window.frame = .idle;
}

fn x11AttachedWindow(state: *State, x11_window: x11.Window) ?*State.Window {
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => return null,
        .device_loaded => |*loaded| loaded,
    };
    for (loaded.lists.windows.items) |*window| {
        if (window.handle == @backingInt(x11_window)) return window;
    }
    return null;
}

/// The X server sends IdleNotify for every present into a window that sop
/// selected it on, another client's too.
fn pixmapIdle(
    state: *State,
    writer: *linux.FdWriter,
    idle: *const x11.stage3.present_IdleNotify,
) void {
    // another client's present, such as the app's or an earlier sop's
    if (idle.serial & ~serial_count_mask != state.display.x11.serial & ~serial_count_mask) return;
    const loaded = switch (state.load_state) {
        .init, .vulkan_loaded => return,
        .device_loaded => |*loaded| loaded,
    };
    // from before the window's detach
    const window = x11AttachedWindow(state, idle.window) orelse return;
    const offset = state.display.x11.ids.offset(@fromBackingInt(@backingInt(idle.pixmap))) orelse
        errExit("the X server sent IdleNotify of sop's present for pixmap {d}, which isn't sop's", .{
            @backingInt(idle.pixmap),
        });
    const window_ids = X11.WindowIds.count(state.config.window_buffering.count(u8));
    const slot = offset % window_ids;
    if (slot < X11.WindowIds.pixmaps_offset) errExit(
        "the X server sent IdleNotify of sop's present for pixmap {d}, which isn't a window's",
        .{@backingInt(idle.pixmap)},
    );
    // from before the window's attach at another index
    if (offset / window_ids != window.index) return;
    const pixmap = &window.presenter.x11.pixmaps[slot - X11.WindowIds.pixmaps_offset];
    // from a present before a resize, into the pixmap that had this id
    if (idle.serial != pixmap.serial) return;
    pixmap.idle = true;
    if (window.frame == .pending) {
        drawPendingFrame(state, writer, loaded, window);
        storeOperation(state, .display_messages, 0);
    }
}

/// The configuration's factors and ops are Vulkan's values, which ConfigView
/// checked, and which Vulkan ignores with blending off.
fn colorBlendAttachment(blend: *const proto.Config.Blend) vk.PipelineColorBlendAttachmentState {
    return .{
        .blend_enable = switch (blend.enabled) {
            .no => .false,
            .yes => .true,
        },
        .src_color_blend_factor = @fromBackingInt(@intCast(@backingInt(blend.color_src))),
        .dst_color_blend_factor = @fromBackingInt(@intCast(@backingInt(blend.color_dst))),
        .color_blend_op = @fromBackingInt(@intCast(@backingInt(blend.color_op))),
        .src_alpha_blend_factor = @fromBackingInt(@intCast(@backingInt(blend.alpha_src))),
        .dst_alpha_blend_factor = @fromBackingInt(@intCast(@backingInt(blend.alpha_dst))),
        .alpha_blend_op = @fromBackingInt(@intCast(@backingInt(blend.alpha_op))),
        .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
    };
}

const push_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

/// The configuration's pipelines, textures and samplers, made with the device.
/// Its pipelines, textures and samplers are in Arrays, which every device
/// reuses.
const Resources = struct {
    /// The shaders' bindless arrays: textures at binding 0, samplers at 1.
    /// Null with neither.
    descriptor_set_layout: vk.DescriptorSetLayout = .null,
    descriptor_pool: vk.DescriptorPool = .null,
    descriptor_set: vk.DescriptorSet = .null,
    /// Every pipeline's, so the descriptor set stays bound across them, with
    /// the largest push constants range.
    pipeline_layout: vk.PipelineLayout = .null,
    /// The app's buffers, imported from the shared memory, or exported to
    /// vow with host_memory dma_buf, which uploads copy from and shaders
    /// read by device address.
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
    };

    /// On failure err says what failed, and nothing it made is left.
    fn init(
        device: *const State.Device,
        shared: *const proto.Shared,
        config: *const proto.ConfigView,
        arrays: *const Arrays,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!Resources {
        const steps = &shared.status.driver_step;
        const dev: vk.DeviceProxy = .init(device.handle, &device.vkd);
        const memory_properties = &device.memory_properties;
        @memset(arrays.pipelines, .null);
        @memset(arrays.textures, .{
            .image = .null,
            .memory = .null,
            .view = .null,
        });
        @memset(arrays.samplers, .null);
        var resources: Resources = .{};
        errdefer {
            steps.store(.destroy_resources, .monotonic);
            resources.deinit(device, arrays);
        }

        steps.store(.create_descriptor_set_layout, .monotonic);
        if (config.textures.len + config.samplers.len != 0) {
            const bindings = [_]vk.DescriptorSetLayoutBinding{ .{
                .binding = 0,
                .descriptor_type = .sampled_image,
                .descriptor_count = @intCast(config.textures.len),
                .stage_flags = push_stages,
            }, .{
                .binding = 1,
                .descriptor_type = .sampler,
                .descriptor_count = @intCast(config.samplers.len),
                .stage_flags = push_stages,
            } };
            var layout: vk.DescriptorSetLayout = .null;
            switch (dev.wrapper.dispatch.vkCreateDescriptorSetLayout.?(dev.handle, &.{
                .binding_count = bindings.len,
                .p_bindings = &bindings,
            }, null, &layout)) {
                .success => resources.descriptor_set_layout = layout,
                else => |result| return message.set(.{
                    .vkCreateDescriptorSetLayout = result,
                }),
            }
        }

        steps.store(.create_pipelines, .monotonic);
        const set_layout_count: u32 = if (resources.descriptor_set_layout == .null) 0 else 1;
        var pipeline_layout: vk.PipelineLayout = .null;
        switch (dev.wrapper.dispatch.vkCreatePipelineLayout.?(dev.handle, &.{
            .set_layout_count = set_layout_count,
            .p_set_layouts = @ptrCast(&resources.descriptor_set_layout),
            .push_constant_range_count = if (config.layout.largest_push_size == 0) 0 else 1,
            .p_push_constant_ranges = &.{.{
                .stage_flags = push_stages,
                .offset = 0,
                .size = config.layout.largest_push_size,
            }},
        }, null, &pipeline_layout)) {
            .success => resources.pipeline_layout = pipeline_layout,
            else => |result| return message.set(.{ .vkCreatePipelineLayout = result }),
        }
        for (config.pipelines, arrays.pipelines, 0..) |*pipeline, *made, index| {
            const vertex_code = config.shader(pipeline.vertex);
            var vertex: vk.ShaderModule = undefined;
            switch (dev.wrapper.dispatch.vkCreateShaderModule.?(dev.handle, &.{
                .code_size = vertex_code.len * 4,
                .p_code = vertex_code.ptr,
            }, null, &vertex)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateShaderModule = .{
                    .pipeline = @intCast(index),
                    .stage = .vertex,
                    .result = result,
                } }),
            }
            defer dev.destroyShaderModule(vertex, null);
            const fragment_code = config.shader(pipeline.fragment);
            var fragment: vk.ShaderModule = undefined;
            switch (dev.wrapper.dispatch.vkCreateShaderModule.?(dev.handle, &.{
                .code_size = fragment_code.len * 4,
                .p_code = fragment_code.ptr,
            }, null, &fragment)) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateShaderModule = .{
                    .pipeline = @intCast(index),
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
                    .topology = switch (pipeline.topology) {
                        .point_list => .point_list,
                        .line_list => .line_list,
                        .line_strip => .line_strip,
                        .triangle_list => .triangle_list,
                        .triangle_strip => .triangle_strip,
                    },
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
                    .p_attachments = &.{colorBlendAttachment(&pipeline.blend)},
                    .blend_constants = .{ 0, 0, 0, 0 },
                },
                .p_dynamic_state = &.{
                    .dynamic_state_count = dynamic_states.len,
                    .p_dynamic_states = &dynamic_states,
                },
                .layout = resources.pipeline_layout,
                .subpass = 0,
                .base_pipeline_index = -1,
            }}, null, @ptrCast(made))) {
                .success => {},
                else => |result| return message.set(.{ .vkCreateGraphicsPipelines = .{
                    .pipeline = @intCast(index),
                    .result = result,
                } }),
            }
        }

        steps.store(.create_textures, .monotonic);
        for (config.textures, arrays.textures, 0..) |texture, *made, i| {
            const index: u16 = @intCast(i);
            const format: vk.Format = switch (texture.format) {
                .bgra8_unorm => .b8g8r8a8_unorm,
                .r8_unorm => .r8_unorm,
                .rgba8_unorm => .r8g8b8a8_unorm,
                .rg8_unorm => .r8g8_unorm,
                .bgra8_srgb => .b8g8r8a8_srgb,
                .rgba8_srgb => .r8g8b8a8_srgb,
            };
            var image: vk.Image = .null;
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
            }, null, &image)) {
                .success => made.image = image,
                else => |result| return message.set(.{ .vkCreateImage = .{
                    .image = .{ .texture = index },
                    .result = result,
                } }),
            }
            const requirements = dev.getImageMemoryRequirements(made.image);
            var memory: vk.DeviceMemory = .null;
            switch (dev.wrapper.dispatch.vkAllocateMemory.?(dev.handle, &.{
                .allocation_size = requirements.size,
                .memory_type_index = memoryType(
                    memory_properties,
                    requirements.memory_type_bits,
                    .{ .device_local = true },
                ) orelse return message.set(.{ .no_memory_type = .{ .texture = index } }),
            }, null, &memory)) {
                .success => made.memory = memory,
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
            var view: vk.ImageView = .null;
            switch (dev.wrapper.dispatch.vkCreateImageView.?(dev.handle, &.{
                .image = made.image,
                .view_type = .@"2d",
                .format = format,
                .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
                .subresource_range = color_range,
            }, null, &view)) {
                .success => made.view = view,
                else => |result| return message.set(.{ .vkCreateImageView = .{
                    .image = .{ .texture = index },
                    .result = result,
                } }),
            }
        }

        steps.store(.create_samplers, .monotonic);
        for (config.samplers, arrays.samplers, 0..) |sampler, *made, i| {
            const index: u16 = @intCast(i);
            const filter: vk.Filter = switch (sampler.filter) {
                .nearest => .nearest,
                .linear => .linear,
            };
            const address_mode: vk.SamplerAddressMode = switch (sampler.address_mode) {
                .clamp_to_edge => .clamp_to_edge,
                .repeat => .repeat,
                .mirrored_repeat => .mirrored_repeat,
            };
            var created_sampler: vk.Sampler = .null;
            switch (dev.wrapper.dispatch.vkCreateSampler.?(dev.handle, &.{
                .mag_filter = filter,
                .min_filter = filter,
                .mipmap_mode = .nearest,
                .address_mode_u = address_mode,
                .address_mode_v = address_mode,
                .address_mode_w = address_mode,
                .mip_lod_bias = 0,
                .anisotropy_enable = .false,
                .max_anisotropy = 1,
                .compare_enable = .false,
                .compare_op = .always,
                .min_lod = 0,
                .max_lod = 0,
                .border_color = .float_transparent_black,
                .unnormalized_coordinates = .false,
            }, null, &created_sampler)) {
                .success => made.* = created_sampler,
                else => |result| return message.set(.{ .vkCreateSampler = .{
                    .sampler = index,
                    .result = result,
                } }),
            }
        }

        steps.store(.write_descriptor_set, .monotonic);
        if (resources.descriptor_set_layout != .null) {
            var pool_sizes: [2]vk.DescriptorPoolSize = undefined;
            var pool_size_count: u32 = 0;
            for ([_]struct { vk.DescriptorType, u32 }{
                .{ .sampled_image, @intCast(config.textures.len) },
                .{ .sampler, @intCast(config.samplers.len) },
            }) |pool_size| if (pool_size[1] != 0) {
                pool_sizes[pool_size_count] = .{ .type = pool_size[0], .descriptor_count = pool_size[1] };
                pool_size_count += 1;
            };
            var pool: vk.DescriptorPool = .null;
            switch (dev.wrapper.dispatch.vkCreateDescriptorPool.?(dev.handle, &.{
                .max_sets = 1,
                .pool_size_count = pool_size_count,
                .p_pool_sizes = &pool_sizes,
            }, null, &pool)) {
                .success => resources.descriptor_pool = pool,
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
            const image_infos = arrays.image_infos;
            for (image_infos, arrays.textures) |*info, texture| info.* = .{
                .sampler = .null,
                .image_view = texture.view,
                .image_layout = .shader_read_only_optimal,
            };
            const sampler_infos = arrays.sampler_infos;
            for (sampler_infos, arrays.samplers) |*info, sampler| info.* = .{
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
                    .descriptor_count = @intCast(image_infos.len),
                    .descriptor_type = .sampled_image,
                    .p_image_info = image_infos.ptr,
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
                    .descriptor_count = @intCast(sampler_infos.len),
                    .descriptor_type = .sampler,
                    .p_image_info = sampler_infos.ptr,
                    .p_buffer_info = undefined,
                    .p_texel_buffer_view = undefined,
                };
                write_count += 1;
            }
            dev.updateDescriptorSets(writes[0..write_count], null);
        }

        steps.store(.create_buffer, .monotonic);
        const buffer_memory = shared.buffer_memory;
        if (buffer_memory.len != 0) {
            const handle_type: vk.ExternalMemoryHandleTypeFlags = switch (device.host_memory) {
                .memfd => .{ .host_allocation_ext = true },
                .dma_buf => .{ .dma_buf_ext = true },
            };
            const host_memory_type_bits = switch (device.host_memory) {
                .memfd => bits: {
                    var host_properties: vk.MemoryHostPointerPropertiesEXT = .{
                        .memory_type_bits = undefined,
                    };
                    switch (dev.wrapper.dispatch.vkGetMemoryHostPointerPropertiesEXT.?(
                        dev.handle,
                        handle_type,
                        buffer_memory.ptr,
                        &host_properties,
                    )) {
                        .success => {},
                        else => |result| return message.set(.{
                            .vkGetMemoryHostPointerPropertiesEXT = result,
                        }),
                    }
                    break :bits host_properties.memory_type_bits;
                },
                .dma_buf => ~@as(u32, 0),
            };
            const external: vk.ExternalMemoryBufferCreateInfo = .{ .handle_types = handle_type };
            var buffer: vk.Buffer = .null;
            switch (dev.wrapper.dispatch.vkCreateBuffer.?(dev.handle, &.{
                .p_next = &external,
                .size = buffer_memory.len,
                .usage = .{
                    .transfer_src = true,
                    .storage_buffer = true,
                    .shader_device_address = true,
                },
                .sharing_mode = .exclusive,
            }, null, &buffer)) {
                .success => resources.buffer = buffer,
                else => |result| return message.set(.{
                    .vkCreateBuffer = .{
                        .buffer = .buffers,
                        .result = result,
                    },
                }),
            }
            const requirements = dev.getBufferMemoryRequirements(resources.buffer);
            const import: vk.ImportMemoryHostPointerInfoEXT = .{
                .handle_type = handle_type,
                .p_host_pointer = buffer_memory.ptr,
            };
            const exported: vk.ExportMemoryAllocateInfo = .{ .handle_types = handle_type };
            const flags: vk.MemoryAllocateFlagsInfo = .{
                .p_next = switch (device.host_memory) {
                    .memfd => &import,
                    .dma_buf => &exported,
                },
                .flags = .{ .device_address = true },
                .device_mask = 0,
            };
            const allocation_size = switch (device.host_memory) {
                .memfd => size: {
                    if (requirements.size > buffer_memory.len) {
                        return message.set(.{ .host_import_requirement = .{
                            .buffer = .buffers,
                            .required = requirements.size,
                            .size = buffer_memory.len,
                        } });
                    }
                    break :size buffer_memory.len;
                },
                .dma_buf => requirements.size,
            };
            var created_memory: vk.DeviceMemory = .null;
            switch (dev.wrapper.dispatch.vkAllocateMemory.?(dev.handle, &.{
                .p_next = &flags,
                .allocation_size = allocation_size,
                // the app writes it through its own mapping, with no vkFlush
                .memory_type_index = memoryType(
                    memory_properties,
                    requirements.memory_type_bits & host_memory_type_bits,
                    .{ .host_visible = true, .host_coherent = true },
                ) orelse return message.set(.{ .no_memory_type = .buffers }),
            }, null, &created_memory)) {
                .success => resources.buffer_memory = created_memory,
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

        steps.store(.transition_textures, .monotonic);
        // so a texture the app samples before uploading to it is in the
        // layout the descriptor set says
        if (config.textures.len != 0) {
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
            for (arrays.texture_barriers, arrays.textures) |*barrier, texture| barrier.* = .{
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
                .{ .vertex_shader = true, .fragment_shader = true },
                .{},
                null,
                null,
                arrays.texture_barriers,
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
                else => |result| {
                    if (result == .error_device_lost) awaitLostDevice(device);
                    return message.set(.{ .vkQueueSubmit = .{
                        .work = .texture_layout,
                        .result = result,
                    } });
                },
            }
            resources.layout_pool = pool;
            resources.layout_fence = fence;
        }
        return resources;
    }

    fn deinit(resources: *const Resources, device: *const State.Device, arrays: *const Arrays) void {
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
            .error_device_lost => logDeviceFault(device, "the wait for the textures' layout change"),
            else => |result| errExit(
                "vkWaitForFences for the textures' layout change failed with {f}",
                .{proto.fmtVkResult(result)},
            ),
        };
        dev.destroyFence(resources.layout_fence, null);
        dev.destroyCommandPool(resources.layout_pool, null);
        dev.destroyBuffer(resources.buffer, null);
        dev.freeMemory(resources.buffer_memory, null);
        dev.destroyDescriptorPool(resources.descriptor_pool, null);
        for (arrays.samplers) |sampler| dev.destroySampler(sampler, null);
        for (arrays.textures) |texture| {
            dev.destroyImageView(texture.view, null);
            dev.destroyImage(texture.image, null);
            dev.freeMemory(texture.memory, null);
        }
        for (arrays.pipelines) |pipeline| dev.destroyPipeline(pipeline, null);
        dev.destroyPipelineLayout(resources.pipeline_layout, null);
        dev.destroyDescriptorSetLayout(resources.descriptor_set_layout, null);
    }
};

const color_range: vk.ImageSubresourceRange = .{
    .aspect_mask = .{ .color = true },
    .base_mip_level = 0,
    .level_count = 1,
    .base_array_layer = 0,
    .layer_count = 1,
};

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
        /// Rendered into an image of its own, which the GPU copies into the
        /// window's or image's memfd.
        readback: Readback,
        /// Rendered straight into the dma-buf of the window buffer about to
        /// be committed: a span of Arrays.dmabuf_images.
        dmabuf: []DmabufImage,
        /// Rendered into an image of its own, which the GPU copies into the
        /// linear dma-buf of the window buffer about to be presented.
        linear: Linear,
    },
    command_pool: vk.CommandPool,
    command_buffer: vk.CommandBuffer,
    fence: vk.Fence,
    /// Signaled with fence, for its sync file. Null without sync files.
    semaphore: vk.Semaphore,
    /// The frames it submitted, for the log if the GPU doesn't finish one.
    submit_count: u64 = 0,
    /// When it submitted the frame that can still be on the GPU, from the
    /// submit until waitFrame.
    in_flight_since: ?linux.MonoInstant(.MONOTONIC) = null,

    /// What a renderer draws into.
    const Target = union(enum) {
        /// A window's images, with these dma-buf modifiers, from
        /// windowModifiers, made in images, which the renderer owns from init
        /// on.
        dmabuf: struct { modifiers: []const u64, images: []DmabufImage },
        /// A window's linear dma-bufs, on an X server without DRI3 1.2, made
        /// in these, which the renderer owns from init on.
        linear: []LinearImage,
        readback: struct {
            /// 1, or the window buffering's count for a Wayland window's
            /// buffers.
            frame_count: u32,
            memory: union(enum) {
                /// A window's or image's memfd, mapped, which the renderer
                /// owns from init on, even when init fails.
                memfd: []align(std.heap.page_size_min) u8,
                /// Memory the renderer allocates and exports, with
                /// host_memory dma_buf.
                dma_buf,
            },
        },
    };

    const Readback = struct {
        image: vk.Image,
        image_memory: vk.DeviceMemory,
        view: vk.ImageView,
        /// The window's or image's memfd, which buffer_memory imports, or
        /// null when buffer_memory is exported. The GPU copies each frame
        /// into buffer_memory once it renders it: on X11, the server did the
        /// last frame's PutImage before the app was told that frame was
        /// shown and woke sop for this one; on Wayland the frame goes in a
        /// buffer the compositor released.
        memfd_mapping: ?[]align(std.heap.page_size_min) u8,
        /// Frame i is at i * frameSize in buffer_memory, for window buffer i.
        frame_count: u32,
        buffer: vk.Buffer,
        buffer_memory: vk.DeviceMemory,
        /// Whether image has a frame in it, in transfer_src_optimal, for a
        /// pass that doesn't clear to keep.
        drawn: bool = false,
    };

    const Linear = struct {
        frame: FrameImage,
        /// A span of Arrays.linear_images.
        copies: []LinearImage,
        /// Whether the frame image has a frame in it, in transfer_src_optimal,
        /// for a pass that doesn't clear to keep.
        drawn: bool = false,
    };

    const LinearImage = struct {
        image: vk.Image,
        memory: vk.DeviceMemory,
        /// What DRI3 1.0's PixmapFromBuffer takes.
        size: u32,
        stride: u16,

        fn deinit(image: *const LinearImage, device: vk.DeviceProxy) void {
            device.destroyImage(image.image, null);
            device.freeMemory(image.memory, null);
        }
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

    /// sync_file: whether render gives a sync file for each frame. On failure,
    /// message says what failed, and nothing it made is left.
    fn init(
        loaded: *const State.Loaded,
        width: u16,
        height: u16,
        target: Target,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!Renderer {
        errdefer switch (target) {
            .dmabuf, .linear => {},
            .readback => |readback| switch (readback.memory) {
                .memfd => |mapping| linux.munmap(mapping),
                .dma_buf => {},
            },
        };
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        const memory_properties = &loaded.device.memory_properties;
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
        if (loaded.device.sync_files) switch (device.wrapper.dispatch.vkCreateSemaphore.?(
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
            .target = switch (target) {
                .dmabuf => |dmabuf| .{ .dmabuf = blk: {
                    for (dmabuf.images, 0..) |*image, made| {
                        image.* = initDmabufImage(
                            device,
                            memory_properties,
                            dmabuf.modifiers,
                            width,
                            height,
                            message,
                        ) catch |e| {
                            for (dmabuf.images[0..made]) |*made_image| made_image.deinit(device);
                            return e;
                        };
                    }
                    break :blk dmabuf.images;
                } },
                .linear => |copies| .{ .linear = try initLinear(
                    device,
                    memory_properties,
                    width,
                    height,
                    copies,
                    message,
                ) },
                .readback => |readback| .{ .readback = try initReadback(
                    device,
                    memory_properties,
                    width,
                    height,
                    readback.frame_count,
                    readback.memory,
                    message,
                ) },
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
        message: *proto.ErrorMessage,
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

    /// The image a window's or image's frames are rendered into, before the
    /// GPU copies them.
    const FrameImage = struct {
        image: vk.Image,
        memory: vk.DeviceMemory,
        view: vk.ImageView,

        fn deinit(image: *const FrameImage, device: vk.DeviceProxy) void {
            device.destroyImageView(image.view, null);
            device.destroyImage(image.image, null);
            device.freeMemory(image.memory, null);
        }
    };

    fn initFrameImage(
        device: vk.DeviceProxy,
        memory_properties: *const vk.PhysicalDeviceMemoryProperties,
        width: u16,
        height: u16,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!FrameImage {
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
        return .{ .image = image, .memory = image_memory, .view = view };
    }

    fn initLinear(
        device: vk.DeviceProxy,
        memory_properties: *const vk.PhysicalDeviceMemoryProperties,
        width: u16,
        height: u16,
        copies: []LinearImage,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!Linear {
        const frame_image = try initFrameImage(device, memory_properties, width, height, message);
        errdefer frame_image.deinit(device);
        for (copies, 0..) |*copy, made| {
            copy.* = initLinearImage(
                device,
                memory_properties,
                width,
                height,
                message,
            ) catch |e| {
                for (copies[0..made]) |*made_copy| made_copy.deinit(device);
                return e;
            };
        }
        return .{ .frame = frame_image, .copies = copies };
    }

    fn initLinearImage(
        device: vk.DeviceProxy,
        memory_properties: *const vk.PhysicalDeviceMemoryProperties,
        width: u16,
        height: u16,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!LinearImage {
        const modifier_list: vk.ImageDrmFormatModifierListCreateInfoEXT = .{
            .drm_format_modifier_count = 1,
            .p_drm_format_modifiers = &.{drm_format_mod_linear},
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
            .tiling = .drm_format_modifier_ext,
            .usage = .{ .transfer_dst = true },
            .sharing_mode = .exclusive,
            .initial_layout = .undefined,
        }, null, &image)) {
            .success => {},
            else => |result| return message.set(.{
                .vkCreateImage = .{
                    .image = .linear,
                    .result = result,
                },
            }),
        }
        errdefer device.destroyImage(image, null);
        const requirements = device.getImageMemoryRequirements(image);
        const layout = device.getImageSubresourceLayout(image, &.{
            .aspect_mask = .{ .memory_plane_0_ext = true },
            .mip_level = 0,
            .array_layer = 0,
        });
        if (requirements.size > std.math.maxInt(u32) or
            layout.row_pitch > std.math.maxInt(u16) or
            layout.offset != 0) return message.set(.{ .linear_layout = .{
            .size = requirements.size,
            .stride = layout.row_pitch,
            .offset = layout.offset,
        } });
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
            ) orelse return message.set(.{ .no_memory_type = .linear }),
        }, null, &memory)) {
            .success => {},
            else => |result| return message.set(.{
                .vkAllocateMemory = .{
                    .memory = .linear,
                    .result = result,
                },
            }),
        }
        errdefer device.freeMemory(memory, null);
        switch (device.wrapper.dispatch.vkBindImageMemory.?(device.handle, image, memory, 0)) {
            .success => {},
            else => |result| return message.set(.{
                .vkBindImageMemory = .{
                    .image = .linear,
                    .result = result,
                },
            }),
        }
        return .{
            .image = image,
            .memory = memory,
            .size = @intCast(requirements.size),
            .stride = @intCast(layout.row_pitch),
        };
    }

    fn initReadback(
        device: vk.DeviceProxy,
        memory_properties: *const vk.PhysicalDeviceMemoryProperties,
        width: u16,
        height: u16,
        frame_count: u32,
        memory: @FieldType(@FieldType(Target, "readback"), "memory"),
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!Readback {
        const frame_image = try initFrameImage(device, memory_properties, width, height, message);
        errdefer frame_image.deinit(device);

        const size = proto.framesMemfdSize(width, height, frame_count);
        const handle_type: vk.ExternalMemoryHandleTypeFlags = switch (memory) {
            .memfd => .{ .host_allocation_ext = true },
            .dma_buf => .{ .dma_buf_ext = true },
        };
        const host_memory_type_bits = switch (memory) {
            .memfd => |mapping| bits: {
                var host_properties: vk.MemoryHostPointerPropertiesEXT = .{
                    .memory_type_bits = undefined,
                };
                switch (device.wrapper.dispatch.vkGetMemoryHostPointerPropertiesEXT.?(
                    device.handle,
                    handle_type,
                    mapping.ptr,
                    &host_properties,
                )) {
                    .success => {},
                    else => |result| return message.set(.{
                        .vkGetMemoryHostPointerPropertiesEXT = result,
                    }),
                }
                break :bits host_properties.memory_type_bits;
            },
            .dma_buf => ~@as(u32, 0),
        };
        const external: vk.ExternalMemoryBufferCreateInfo = .{ .handle_types = handle_type };
        var buffer: vk.Buffer = undefined;
        switch (device.wrapper.dispatch.vkCreateBuffer.?(device.handle, &.{
            .p_next = &external,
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
        const types = buffer_requirements.memory_type_bits & host_memory_type_bits;
        var import: vk.ImportMemoryHostPointerInfoEXT = undefined;
        const exported: vk.ExportMemoryAllocateInfo = .{ .handle_types = handle_type };
        const allocate_info: vk.MemoryAllocateInfo = switch (memory) {
            .memfd => |mapping| info: {
                if (buffer_requirements.size > mapping.len) {
                    return message.set(.{ .host_import_requirement = .{
                        .buffer = .frame,
                        .required = buffer_requirements.size,
                        .size = mapping.len,
                    } });
                }
                import = .{ .handle_type = handle_type, .p_host_pointer = mapping.ptr };
                break :info .{
                    .p_next = &import,
                    .allocation_size = mapping.len,
                    // the display server or the app reads it with no
                    // vkInvalidate
                    .memory_type_index = memoryType(
                        memory_properties,
                        types,
                        .{ .host_visible = true, .host_coherent = true },
                    ) orelse return message.set(.{ .no_memory_type = .frame_buffer }),
                };
            },
            .dma_buf => .{
                .p_next = &exported,
                .allocation_size = buffer_requirements.size,
                // the display server or the app reads every frame with the
                // CPU, which is slow from uncached memory
                .memory_type_index = memoryType(
                    memory_properties,
                    types,
                    .{ .host_visible = true, .host_coherent = true, .host_cached = true },
                ) orelse memoryType(
                    memory_properties,
                    types,
                    .{ .host_visible = true, .host_coherent = true },
                ) orelse return message.set(.{ .no_memory_type = .frame_buffer }),
            },
        };
        var buffer_memory: vk.DeviceMemory = undefined;
        switch (device.wrapper.dispatch.vkAllocateMemory.?(
            device.handle,
            &allocate_info,
            null,
            &buffer_memory,
        )) {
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
        return .{
            .image = frame_image.image,
            .image_memory = frame_image.memory,
            .view = frame_image.view,
            .memfd_mapping = switch (memory) {
                .memfd => |mapping| mapping,
                .dma_buf => null,
            },
            .frame_count = frame_count,
            .buffer = buffer,
            .buffer_memory = buffer_memory,
        };
    }

    fn deinit(renderer: *const Renderer, owner: *const State.Device) void {
        // every frame's fence is waited on, so the GPU is done with all of
        // these, and the compositor keeps a dma-buf's memory alive through
        // its own fd
        const device: vk.DeviceProxy = .init(owner.handle, &owner.vkd);
        device.destroySemaphore(renderer.semaphore, null);
        device.destroyFence(renderer.fence, null);
        device.destroyCommandPool(renderer.command_pool, null);
        switch (renderer.target) {
            .readback => |*readback| {
                device.destroyBuffer(readback.buffer, null);
                device.freeMemory(readback.buffer_memory, null);
                // imported host memory needs its mapping for as long as it lives
                if (readback.memfd_mapping) |mapping| linux.munmap(mapping);
                device.destroyImageView(readback.view, null);
                device.destroyImage(readback.image, null);
                device.freeMemory(readback.image_memory, null);
            },
            .dmabuf => |images| for (images) |*image| image.deinit(device),
            .linear => |*linear| {
                for (linear.copies) |*copy| copy.deinit(device);
                linear.frame.deinit(device);
            },
        }
    }

    /// A new fd of the dma-buf its frames are copied into, with host_memory
    /// dma_buf, which the caller closes.
    fn exportFrames(
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!std.os.linux.fd_t {
        return exportMemory(
            .init(loaded.device.handle, &loaded.device.vkd),
            renderer.target.readback.buffer_memory,
            message,
        );
    }

    /// Where its images are in Arrays, to tell which of its window's two spans
    /// it has, or null without.
    fn imagesAddress(renderer: *const Renderer) ?usize {
        return switch (renderer.target) {
            .dmabuf => |images| @intFromPtr(images.ptr),
            .linear => |*linear| @intFromPtr(linear.copies.ptr),
            .readback => null,
        };
    }

    /// Puts the dma-bufs' fds in fds, new ones the caller closes, and how to
    /// read them in slots. On failure none are open.
    fn exportImages(
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        slots: proto.WindowImageSlots,
        fds: []std.os.linux.fd_t,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!void {
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        var fds_open: usize = 0;
        errdefer for (fds[0..fds_open]) |fd| linux.close(.flush_unreachable, fd);
        for (renderer.target.dmabuf, 0..) |*image, index| {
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
            // Vulkan doesn't say whether the driver sets it
            linux.setCloexec(fds[index]);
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
            slots.modifiers[index] = properties.drm_format_modifier;
            slots.offsets[index] = @intCast(layout.offset);
            slots.strides[index] = @intCast(layout.row_pitch);
        }
    }

    /// Puts new fds of the linear dma-bufs in fds, which the caller closes.
    /// On failure none are open.
    fn exportLinear(
        linear: *const Linear,
        loaded: *const State.Loaded,
        fds: []std.os.linux.fd_t,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!void {
        var fds_open: usize = 0;
        errdefer for (fds[0..fds_open]) |fd| linux.close(.flush_unreachable, fd);
        for (linear.copies, fds) |*copy, *fd| {
            switch (loaded.device.vkd.dispatch.vkGetMemoryFdKHR.?(loaded.device.handle, &.{
                .memory = copy.memory,
                .handle_type = .{ .dma_buf_ext = true },
            }, fd)) {
                .success => {},
                else => |result| return message.set(.{ .vkGetMemoryFdKHR = result }),
            }
            fds_open += 1;
            // Vulkan doesn't say whether the driver sets it
            linux.setCloexec(fd.*);
        }
    }

    /// Records and submits the owner's frame in shared, whose fence waitFrame
    /// waits on. With a semaphore, returns a sync file that's readable once
    /// the work is done, or null when it's done already.
    fn render(
        renderer: *Renderer,
        loaded: *const State.Loaded,
        state: *const State,
        owner: FrameOwner,
        /// Which window buffer the frame goes in: its dma-buf's image, or its
        /// frame in a Wayland window's memfd.
        window_buffer: ?usize,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!?std.os.linux.fd_t {
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        const resources = &loaded.resources;
        const frame = &state.arrays.frames[owner.frameIndex(state.config.windows.len)];
        // the app can write this memory, so each value is read once, then
        // checked and used
        const counts = frame.counts.*;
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

        {
            if (counts.upload_count > frame.uploads.len) exitApiMisuse(
                "a frame for {f} with {d} uploads, but its configuration allows {d}",
                .{ owner.named(&state.config), counts.upload_count, frame.uploads.len },
            );
            const textures = state.arrays.textures;
            const buffer_offsets = state.arrays.buffer_offsets;
            for (frame.uploads[0..counts.upload_count]) |*shared_upload| {
                const upload = shared_upload.*;
                if (upload.texture >= textures.len or
                    upload.buffer >= state.config.buffers.len) exitApiMisuse(
                    "an upload in {f}'s frame from buffer {d} to texture {d}, but its " ++
                        "configuration has {d} buffers and {d} textures",
                    .{
                        owner.named(&state.config),
                        upload.buffer,
                        upload.texture,
                        state.config.buffers.len,
                        textures.len,
                    },
                );
                const texture = &textures[upload.texture];
                const texture_config = &state.config.textures[upload.texture];
                const texture_size = texture_config.size();
                const texel_size = texture_config.format.texelSize();
                const buffer_size = state.config.buffers[upload.buffer].size;
                if (upload.offset % texel_size != 0 or upload.offset > buffer_size or
                    buffer_size - upload.offset < texture_size)
                {
                    exitApiMisuse(
                        "upload of {d} bytes of {d} byte texels at {d} in a {d} byte buffer",
                        .{ texture_size, texel_size, upload.offset, buffer_size },
                    );
                }
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .vertex_shader = true, .fragment_shader = true },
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
                        .buffer_offset = buffer_offsets[upload.buffer] + upload.offset,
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
                            .width = texture_config.width,
                            .height = texture_config.height,
                            .depth = 1,
                        },
                    }},
                );
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .transfer = true },
                    .{ .vertex_shader = true, .fragment_shader = true },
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
                .dmabuf => |images| .{
                    .image = images[window_buffer.?].image,
                    .view = images[window_buffer.?].view,
                    .drawn = &images[window_buffer.?].drawn,
                },
                .linear => |*linear| .{
                    .image = linear.frame.image,
                    .view = linear.frame.view,
                    .drawn = &linear.drawn,
                },
            };
        // a dma-buf is taken back from the compositor, which released the
        // buffer
        const from_compositor = renderer.target == .dmabuf and color.drawn.*;
        device.cmdPipelineBarrier(
            command_buffer,
            switch (renderer.target) {
                .readback, .linear => .{ .transfer = true },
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
                    .readback, .linear => .transfer_src_optimal,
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
        if (counts.pass_count > frame.passes.len) exitApiMisuse(
            "a frame for {f} with {d} passes, but its configuration allows {d}",
            .{ owner.named(&state.config), counts.pass_count, frame.passes.len },
        );
        if (counts.draw_count > frame.draws.len) exitApiMisuse(
            "a frame for {f} with {d} draws, but its configuration allows {d}",
            .{ owner.named(&state.config), counts.draw_count, frame.draws.len },
        );
        if (counts.clip_count > frame.clips.len) exitApiMisuse(
            "a frame for {f} with {d} clips, but its configuration allows {d}",
            .{ owner.named(&state.config), counts.clip_count, frame.clips.len },
        );
        const area: vk.Rect2D = .{
            .offset = .{ .x = 0, .y = 0 },
            .extent = .{ .width = renderer.width, .height = renderer.height },
        };
        // bound once, since command buffer state lasts across render passes
        if (resources.descriptor_set != .null) device.cmdBindDescriptorSets(
            command_buffer,
            .graphics,
            resources.pipeline_layout,
            0,
            &.{resources.descriptor_set},
            null,
        );
        device.cmdSetViewport(command_buffer, 0, &.{.{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(renderer.width),
            .height = @floatFromInt(renderer.height),
            .min_depth = 0,
            .max_depth = 1,
        }});
        var bound: Bound = .{};
        const draws = frame.draws[0..counts.draw_count];
        const passes = frame.passes[0..counts.pass_count];
        // each pass is read once: the loop carries it over from the previous
        // iteration's next pass
        var next_pass: ?proto.Pass = if (passes.len == 0) null else passes[0];
        if (next_pass) |first| {
            if (first.first_draw != 0) exitApiMisuse(
                "{f}'s frame's first pass starts at draw {d}, leaving the draws before it out",
                .{ owner.named(&state.config), first.first_draw },
            );
        } else if (draws.len != 0) exitApiMisuse(
            "{f}'s frame has {d} draws but no pass",
            .{ owner.named(&state.config), draws.len },
        );
        var pass_index: usize = 0;
        while (next_pass) |pass| {
            pass_index += 1;
            next_pass = if (pass_index < passes.len) passes[pass_index] else null;
            const end_draw = if (next_pass) |next| next.first_draw else draws.len;
            if (end_draw < pass.first_draw or end_draw > draws.len) exitApiMisuse(
                "pass {d} of {f}'s frame starts at draw {d} and ends at draw {d}, but the " ++
                    "frame has {d}",
                .{
                    pass_index - 1,
                    owner.named(&state.config),
                    pass.first_draw,
                    end_draw,
                    draws.len,
                },
            );
            const load_op: vk.AttachmentLoadOp = switch (pass.load_op) {
                .clear => .clear,
                .load => .load,
                .dont_care => .dont_care,
                _ => exitApiMisuse(
                    "a pass in {f}'s frame with the unknown load op {d}",
                    .{ owner.named(&state.config), @backingInt(pass.load_op) },
                ),
            };
            // render pass instances have no implicit dependencies, so without
            // it the last pass's stores can land after this pass's clear
            if (pass_index > 1) device.cmdPipelineBarrier(
                command_buffer,
                .{ .color_attachment_output = true },
                .{ .color_attachment_output = true },
                .{},
                &.{.{
                    .src_access_mask = .{ .color_attachment_write = true },
                    .dst_access_mask = .{ .color_attachment_read = true, .color_attachment_write = true },
                }},
                null,
                null,
            );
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
                    .load_op = load_op,
                    .store_op = .store,
                    .clear_value = .{ .color = .{ .float_32 = pass.clear } },
                }},
            });
            for (draws[pass.first_draw..end_draw], pass.first_draw..) |*draw, draw_index| recordDraw(
                device,
                command_buffer,
                resources,
                state.arrays.pipelines,
                &state.config,
                frame,
                counts.clip_count,
                owner,
                area,
                &bound,
                draw_index,
                draw.*,
            );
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
                        .buffer_offset = if (readback.frame_count == 1)
                            0
                        else
                            window_buffer.? * proto.frameSize(renderer.width, renderer.height),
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
            .linear => |*linear| {
                const copy = linear.copies[window_buffer.?].image;
                // the X server is done with the copy, whose pixmap was idle,
                // and the frame replaces all of it
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .color_attachment_output = true },
                    .{ .transfer = true },
                    .{},
                    null,
                    null,
                    &.{
                        .{
                            .src_access_mask = .{ .color_attachment_write = true },
                            .dst_access_mask = .{ .transfer_read = true },
                            .old_layout = .color_attachment_optimal,
                            .new_layout = .transfer_src_optimal,
                            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                            .image = color.image,
                            .subresource_range = color_range,
                        },
                        .{
                            .src_access_mask = .{},
                            .dst_access_mask = .{ .transfer_write = true },
                            .old_layout = .undefined,
                            .new_layout = .transfer_dst_optimal,
                            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                            .image = copy,
                            .subresource_range = color_range,
                        },
                    },
                );
                const layers: vk.ImageSubresourceLayers = .{
                    .aspect_mask = .{ .color = true },
                    .mip_level = 0,
                    .base_array_layer = 0,
                    .layer_count = 1,
                };
                device.cmdCopyImage(
                    command_buffer,
                    color.image,
                    .transfer_src_optimal,
                    copy,
                    .transfer_dst_optimal,
                    &.{.{
                        .src_subresource = layers,
                        .src_offset = .{ .x = 0, .y = 0, .z = 0 },
                        .dst_subresource = layers,
                        .dst_offset = .{ .x = 0, .y = 0, .z = 0 },
                        .extent = .{
                            .width = renderer.width,
                            .height = renderer.height,
                            .depth = 1,
                        },
                    }},
                );
                // given to the X server, which reads it once it's presented
                device.cmdPipelineBarrier(
                    command_buffer,
                    .{ .transfer = true },
                    .{ .bottom_of_pipe = true },
                    .{},
                    null,
                    null,
                    &.{.{
                        .src_access_mask = .{ .transfer_write = true },
                        .dst_access_mask = .{},
                        .old_layout = .transfer_dst_optimal,
                        .new_layout = .general,
                        .src_queue_family_index = loaded.device.queue_family,
                        .dst_queue_family_index = vk.QUEUE_FAMILY_FOREIGN_EXT,
                        .image = copy,
                        .subresource_range = color_range,
                    }},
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
        const sync_file = renderer.semaphore != .null;
        switch (device.wrapper.dispatch.vkQueueSubmit.?(loaded.device.queue, 1, &.{.{
            .command_buffer_count = 1,
            .p_command_buffers = @ptrCast(&command_buffer),
            .signal_semaphore_count = if (sync_file) 1 else 0,
            .p_signal_semaphores = @ptrCast(&renderer.semaphore),
        }}, renderer.fence)) {
            .success => {},
            else => |result| {
                if (result == .error_device_lost) awaitLostDevice(&loaded.device);
                return message.set(.{ .vkQueueSubmit = .{
                    .work = .frames,
                    .result = result,
                } });
            },
        }
        renderer.submit_count += 1;
        renderer.in_flight_since = linux.MonoInstant(.MONOTONIC).now();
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
        // Vulkan doesn't say whether the driver sets it
        linux.setCloexec(fd);
        return fd;
    }

    /// Waits for the frame render submitted, after its sync file fired if it
    /// gave one, and resets its fence.
    fn waitFrame(
        renderer: *Renderer,
        loaded: *const State.Loaded,
        sync_file: ?std.os.linux.fd_t,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!void {
        const device: vk.DeviceProxy = .init(loaded.device.handle, &loaded.device.vkd);
        switch (waitFenceAfter(
            &loaded.device,
            renderer.fence,
            sync_file,
            "a frame's",
            .{ .number = renderer.submit_count, .at = renderer.in_flight_since.? },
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
        renderer.in_flight_since = null;
    }

    /// For a frame whose work is done, or went with a lost device, so deinit
    /// is valid.
    fn waitSubmitted(
        renderer: *const Renderer,
        device: *const State.Device,
        sync_file: ?std.os.linux.fd_t,
    ) void {
        if (renderer.in_flight_since != null) waitFence(device, renderer.fence, sync_file, "a retired frame's");
    }

    /// What the last draw bound, so the next draw rebinds only what differs.
    const Bound = struct {
        pipeline: ?u16 = null,
        clip: ?proto.Clip.Index = null,
    };

    fn recordDraw(
        device: vk.DeviceProxy,
        command_buffer: vk.CommandBuffer,
        resources: *const Resources,
        pipelines: []const vk.Pipeline,
        config: *const proto.ConfigView,
        frame: *const proto.Frame,
        clip_count: u16,
        owner: FrameOwner,
        /// The window's or image's.
        area: vk.Rect2D,
        bound: *Bound,
        draw_index: usize,
        draw: proto.Draw,
    ) void {
        if (draw.pipeline >= pipelines.len) exitApiMisuse(
            "a draw in {f}'s frame with pipeline {d}, but its configuration has {d}",
            .{ owner.named(config), draw.pipeline, pipelines.len },
        );
        if (bound.pipeline != draw.pipeline) {
            device.cmdBindPipeline(command_buffer, .graphics, pipelines[draw.pipeline]);
            bound.pipeline = draw.pipeline;
        }
        if (bound.clip != draw.clip) {
            const scissor: vk.Rect2D = if (draw.clip == .none) area else scissor: {
                const index = @backingInt(draw.clip);
                if (index >= clip_count) exitApiMisuse(
                    "a draw in {f}'s frame with clip {d}, but the frame has {d}",
                    .{ owner.named(config), index, clip_count },
                );
                const clip = frame.clips[index];
                break :scissor .{
                    .offset = .{ .x = clip.x, .y = clip.y },
                    .extent = .{ .width = clip.width, .height = clip.height },
                };
            };
            device.cmdSetScissor(command_buffer, 0, &.{scissor});
            bound.clip = draw.clip;
        }
        const push_size = config.pipelines[draw.pipeline].push_size;
        if (push_size != 0) {
            const push_offset = draw_index * config.layout.largest_push_size;
            const push = frame.push[push_offset..][0..push_size];
            device.cmdPushConstants(
                command_buffer,
                resources.pipeline_layout,
                push_stages,
                0,
                push_size,
                push.ptr,
            );
        }
        device.cmdDraw(command_buffer, draw.vertex_count, draw.instance_count, 0, 0);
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

    /// A commit's explicit sync, whose release point is acquire_point + 1 on
    /// the same timeline.
    const Sync = struct { surface: u32, timeline: u32, acquire_point: u64 };

    fn present(
        wayland: *Wayland,
        window: proto.Request.Window,
        buffer: u32,
        sync: ?Sync,
    ) void {
        if (wayland.closed) return;
        const writer = &wayland.writer.interface;
        const surface: wl.object = @fromBackingInt(window.handle);
        if (sync) |*explicit| {
            const syncobj_surface: wl.object = @fromBackingInt(explicit.surface);
            const timeline: wl.object = @fromBackingInt(explicit.timeline);
            const release_point = explicit.acquire_point + 1;
            wl.linux_drm_syncobj_surface.set_acquire_point(
                writer,
                syncobj_surface,
                timeline,
                @truncate(explicit.acquire_point >> 32),
                @truncate(explicit.acquire_point),
            ) catch return wayland.writeFailed();
            wl.linux_drm_syncobj_surface.set_release_point(
                writer,
                syncobj_surface,
                timeline,
                @truncate(release_point >> 32),
                @truncate(release_point),
            ) catch return wayland.writeFailed();
        }
        wl.surface.attach(writer, surface, @fromBackingInt(buffer), 0, 0) catch
            return wayland.writeFailed();
        // the whole surface, which wp_viewporter can make larger than the
        // buffer, since damage is in surface coordinates
        const whole = std.math.maxInt(i32);
        wl.surface.damage(writer, surface, 0, 0, whole, whole) catch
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
const serial_count_mask: u32 = 0xffffff;

const X11 = struct {
    reader: linux.FdReader,
    writer: linux.FdWriter,
    sink: x11.RequestSink,
    source: x11.Source,
    ids: x11.IdRange,
    /// The windows'.
    depth: x11.Depth,
    shm_opcode: u8,
    present_opcode: u8,
    /// Null without DRI3, when windows show frames through MIT-SHM.
    dri3: ?struct {
        opcode: u8,
        /// Whether the server has DRI3 1.2, which takes dma-bufs with
        /// modifiers.
        modifiers: bool,
    },
    /// For DRI3 Open.
    root: x11.Window,
    /// Its last present's: the app's base, which tells its presents from
    /// another sop's, and a count in serial_count_mask.
    serial: u32,
    /// The request whose reply sop waits for, which finishes it.
    round_trip: ?RoundTrip = null,
    /// DRI3 Open's, taken with the read its reply started in.
    received_fd: ?std.os.linux.fd_t = null,

    const RoundTrip = struct {
        sequence: u16,
        request: Request,

        const Request = union(enum) {
            dri3_open,
            attach_window: proto.Request.Window,
            resize_window: proto.Request.Resize,
            detach_window: struct { index: u32, destroyed: bool },
        };
    };

    const Window = struct {
        /// Without dma-bufs, the size of the window's memfd when it was
        /// attached as its seg, 0 when the seg is the renderer's exported
        /// memory. Null when its pixmaps are the renderer's dma-bufs.
        shm_size: ?u32,
        /// Which of ids.segs the memfd is attached as.
        seg: u1 = 0,
        /// The window's span of Arrays.x11_pixmaps.
        pixmaps: []Pixmap,
        /// Another client destroyed the window, or it was gone before sop's
        /// first request naming it: sop presents nothing more into it, and
        /// errors naming its ids are expected.
        destroyed: bool = false,
        /// The requests of its last attach or resize, until the server's
        /// messages pass them. An error among them is a refusal.
        made: ?Sequences = null,
        /// The requests that freed what a refusal left, until the server's
        /// messages pass them. Errors among them are expected, since some of
        /// what they free was never made.
        freed: ?Sequences = null,
        /// The server refused its pixmaps, and sop freed what it made: it has
        /// no pixmaps, graphics context, or seg until a resize makes them.
        /// Errors naming its ids are expected.
        bare: bool = false,
        /// The refusal that the app's frame in flight, or its next one, fails
        /// with.
        failure: ?proto.ErrorMessage = null,

        fn idlePixmap(window: *const Window) ?usize {
            for (window.pixmaps, 0..) |pixmap, index| if (pixmap.idle) return index;
            return null;
        }

        fn setIdle(window: *Window) void {
            for (window.pixmaps) |*pixmap| pixmap.idle = true;
        }
    };

    /// One of a window's pixmaps.
    const Pixmap = struct {
        /// Whether the server is done with it.
        idle: bool,
        /// The serial of its last present.
        serial: u32,
    };

    /// A run of sop's requests, by sequence number.
    const Sequences = struct {
        first: u16,
        last: u16,

        fn contains(sequences: Sequences, sequence: u16) bool {
            return sequence -% sequences.first <= sequences.last -% sequences.first;
        }

        /// Whether a message with sequence comes after the server processed
        /// them all. In-flight requests are within half the sequence space.
        fn passedBy(sequences: Sequences, sequence: u16) bool {
            return sequence -% sequences.last < 0x8000;
        }
    };

    /// The requests from first to the last one sent, and those of old, which
    /// came before.
    fn since(connection: *const X11, old: ?Sequences, first: u16) Sequences {
        return .{
            .first = if (old) |sequences| sequences.first else first,
            .last = connection.sink.sequence,
        };
    }

    /// Frees what the window's pixmaps, graphics context and segs can be, after
    /// the server refused some of what made them.
    fn freeRefused(connection: *X11, window: *Window, index: u32) void {
        const first = connection.sink.sequence +% 1;
        const ids = connection.windowIds(index, window.pixmaps.len);
        for (0..ids.pixmap_count) |pixmap| connection.sink.FreePixmap(ids.pixmap(pixmap)) catch
            connection.writeFailed();
        connection.sink.FreeGc(ids.gc) catch connection.writeFailed();
        for (ids.segs) |seg| x11.shm.request.Detach(&connection.sink, connection.shm_opcode, seg) catch
            connection.writeFailed();
        connection.writer.interface.flush() catch connection.writeFailed();
        window.freed = connection.since(window.freed, first);
        window.shm_size = null;
        window.seg = 0;
        window.setIdle();
        window.bare = true;
    }

    /// A window's ids, the same on every attach, from its index: what each
    /// names is freed by the detach, so the next attach can take it again.
    /// Its pixmaps' come last.
    const WindowIds = struct {
        /// Two, since a resize that grows the memory attaches the new memory
        /// as one before it detaches the old.
        segs: [2]x11.shm.Seg,
        gc: x11.GraphicsContext,
        /// Its Present event context, for IdleNotify.
        present_event: u32,
        /// sop's ids, and its first pixmap's offset in them.
        all: x11.IdRange,
        first_pixmap: usize,
        pixmap_count: usize,

        /// Before its pixmaps'.
        const pixmaps_offset = 4;

        /// The ids a window with image_count pixmaps takes.
        fn count(image_count: usize) usize {
            return pixmaps_offset + image_count;
        }

        fn pixmap(ids: WindowIds, index: usize) x11.Pixmap {
            std.debug.assert(index < ids.pixmap_count);
            return ids.all.add(@intCast(ids.first_pixmap + index)).?.pixmap();
        }
    };

    fn windowIds(connection: *const X11, index: u32, image_count: usize) WindowIds {
        const base = index * WindowIds.count(image_count);
        // main checks the last window's last id fits
        const resource = struct {
            fn at(ids: x11.IdRange, offset: usize) x11.Resource {
                return ids.add(@intCast(offset)).?;
            }
        }.at;
        return .{
            .segs = .{
                @fromBackingInt(@backingInt(resource(connection.ids, base))),
                @fromBackingInt(@backingInt(resource(connection.ids, base + 1))),
            },
            .gc = resource(connection.ids, base + 2).graphicsContext(),
            .present_event = @backingInt(resource(connection.ids, base + 3)),
            .all = connection.ids,
            .first_pixmap = base + WindowIds.pixmaps_offset,
            .pixmap_count = image_count,
        };
    }

    /// Makes the window's pixmaps: of the renderer's dma-bufs, or of its
    /// memfd.
    fn attachWindow(
        connection: *X11,
        window: proto.Request.Window,
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        memfd_size: u32,
        slots: proto.WindowImageSlots,
        pixmaps: []Pixmap,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!Window {
        const first = connection.sink.sequence +% 1;
        const ids = connection.windowIds(window.index, pixmaps.len);
        const shm_size = switch (renderer.target) {
            .dmabuf => shm_size: {
                var fds: [linux.max_fds_per_message]std.os.linux.fd_t = undefined;
                try renderer.exportImages(loaded, slots, fds[0..pixmaps.len], message);
                defer for (fds[0..pixmaps.len]) |fd| linux.close(.flush_unreachable, fd);
                connection.pixmapsFromImages(ids, window, slots, fds[0..pixmaps.len]);
                break :shm_size null;
            },
            .linear => |*linear| shm_size: {
                var fds: [linux.max_fds_per_message]std.os.linux.fd_t = undefined;
                try Renderer.exportLinear(linear, loaded, fds[0..pixmaps.len], message);
                defer for (fds[0..pixmaps.len]) |fd| linux.close(.flush_unreachable, fd);
                connection.pixmapsFromLinear(ids, window, linear, fds[0..pixmaps.len]);
                break :shm_size null;
            },
            .readback => shm_size: {
                try connection.attachShm(window.index, ids.segs[0], renderer, loaded, message);
                connection.createPixmaps(ids, window);
                connection.sink.CreateGc(ids.gc, ids.pixmap(0).drawable(), .{}) catch
                    connection.writeFailed();
                break :shm_size memfd_size;
            },
        };
        for (pixmaps) |*pixmap| pixmap.* = .{ .idle = true, .serial = 0 };
        // for its DestroyNotify, after which no IdleNotify comes
        connection.sink.ChangeWindowAttributes(@fromBackingInt(window.handle), .{
            .event_mask = .{ .StructureNotify = 1 },
        }) catch connection.writeFailed();
        x11.present.selectInput(
            &connection.sink,
            connection.present_opcode,
            ids.present_event,
            @fromBackingInt(window.handle),
            .{ .idle_notify = true },
        ) catch connection.writeFailed();
        return .{ .shm_size = shm_size, .pixmaps = pixmaps, .made = connection.since(null, first) };
    }

    fn detachWindow(connection: *X11, window: *const Window, index: u32, handle: u32) void {
        const ids = connection.windowIds(index, window.pixmaps.len);
        connection.sink.ChangeWindowAttributes(@fromBackingInt(handle), .{
            .event_mask = .{},
        }) catch connection.writeFailed();
        // an empty mask destroys the event context
        x11.present.selectInput(
            &connection.sink,
            connection.present_opcode,
            ids.present_event,
            @fromBackingInt(handle),
            .{},
        ) catch connection.writeFailed();
        if (!window.bare) connection.freePixmaps(ids);
        if (window.shm_size != null) connection.freeShm(window, index);
    }

    /// Makes the window's pixmaps the new size, under the same ids, of the
    /// renderer made for it. On failure the window is as it was.
    fn resizeWindow(
        connection: *X11,
        window: *Window,
        resized: proto.Request.Window,
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        memfd_size: u32,
        slots: proto.WindowImageSlots,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!void {
        const first = connection.sink.sequence +% 1;
        const count = window.pixmaps.len;
        const ids = connection.windowIds(resized.index, count);
        var fds: [linux.max_fds_per_message]std.os.linux.fd_t = undefined;
        switch (renderer.target) {
            .dmabuf => {
                try renderer.exportImages(loaded, slots, fds[0..count], message);
                defer for (fds[0..count]) |fd| linux.close(.flush_unreachable, fd);
                if (window.shm_size != null) {
                    connection.freeShm(window, resized.index);
                    window.shm_size = null;
                }
                if (!window.bare) connection.freePixmaps(ids);
                connection.pixmapsFromImages(ids, resized, slots, fds[0..count]);
            },
            .linear => |*linear| {
                try Renderer.exportLinear(linear, loaded, fds[0..count], message);
                defer for (fds[0..count]) |fd| linux.close(.flush_unreachable, fd);
                if (!window.bare) connection.freePixmaps(ids);
                connection.pixmapsFromLinear(ids, resized, linear, fds[0..count]);
            },
            .readback => |*readback| {
                if (window.shm_size) |shm_size| {
                    // the server mapped the memfd at the seg's size, so a
                    // bigger frame needs it attached again
                    const attach = readback.memfd_mapping == null or
                        proto.framesMemfdSize(resized.width, resized.height, 1) > shm_size;
                    if (attach) {
                        const seg = 1 - window.seg;
                        try connection.attachShm(
                            resized.index,
                            ids.segs[seg],
                            renderer,
                            loaded,
                            message,
                        );
                        x11.shm.request.Detach(
                            &connection.sink,
                            connection.shm_opcode,
                            ids.segs[window.seg],
                        ) catch connection.writeFailed();
                        window.shm_size = memfd_size;
                        window.seg = seg;
                    }
                } else {
                    try connection.attachShm(
                        resized.index,
                        ids.segs[0],
                        renderer,
                        loaded,
                        message,
                    );
                    window.shm_size = memfd_size;
                    window.seg = 0;
                    connection.sink.CreateGc(
                        ids.gc,
                        ids.pixmap(0).drawable(),
                        .{},
                    ) catch connection.writeFailed();
                }
                if (!window.bare) connection.freePixmaps(ids);
                connection.createPixmaps(ids, resized);
            },
        }
        window.setIdle();
        window.made = connection.since(window.made, first);
        window.bare = false;
        window.failure = null;
    }

    /// Without dma-bufs, frees the graphics context and the memfd's seg,
    /// which PutImage uses.
    fn freePixmaps(connection: *X11, ids: WindowIds) void {
        for (0..ids.pixmap_count) |index| connection.sink.FreePixmap(ids.pixmap(index)) catch
            connection.writeFailed();
    }

    fn freeShm(connection: *X11, window: *const Window, index: u32) void {
        const ids = connection.windowIds(index, window.pixmaps.len);
        connection.sink.FreeGc(ids.gc) catch connection.writeFailed();
        x11.shm.request.Detach(
            &connection.sink,
            connection.shm_opcode,
            ids.segs[window.seg],
        ) catch connection.writeFailed();
    }

    fn pixmapsFromImages(
        connection: *X11,
        ids: WindowIds,
        window: proto.Request.Window,
        slots: proto.WindowImageSlots,
        fds: []const std.os.linux.fd_t,
    ) void {
        for (fds, 0..) |fd, index| x11.dri3.pixmapFromBuffers(
            &connection.sink,
            proto.fds.display,
            connection.dri3.?.opcode,
            .{
                .pixmap = ids.pixmap(index),
                .window = @fromBackingInt(window.handle),
                .width = window.width,
                .height = window.height,
                .planes = &.{.{
                    .fd = fd,
                    .stride = slots.strides[index],
                    .offset = slots.offsets[index],
                }},
                .depth = connection.depth.byte(),
                .bpp = 32,
                .modifier = slots.modifiers[index],
            },
        ) catch |e| switch (e) {
            error.WriteFailed => connection.writeFailed(),
            else => errExit("DRI3 PixmapFromBuffers failed: {t}", .{e}),
        };
    }

    fn pixmapsFromLinear(
        connection: *X11,
        ids: WindowIds,
        window: proto.Request.Window,
        linear: *const Renderer.Linear,
        fds: []const std.os.linux.fd_t,
    ) void {
        const x11_window: x11.Window = @fromBackingInt(window.handle);
        for (linear.copies, fds, 0..) |*copy, fd, index| x11.dri3.pixmapFromBuffer(
            &connection.sink,
            proto.fds.display,
            connection.dri3.?.opcode,
            .{
                .fd = fd,
                .pixmap = ids.pixmap(index),
                .drawable = x11_window.resource().drawable(),
                .size = copy.size,
                .width = window.width,
                .height = window.height,
                .stride = copy.stride,
                .depth = connection.depth.byte(),
                .bpp = 32,
            },
        ) catch |e| switch (e) {
            error.WriteFailed => connection.writeFailed(),
            else => errExit("DRI3 PixmapFromBuffer failed: {t}", .{e}),
        };
    }

    /// Attaches the memory the renderer copies the window's frames into as
    /// seg: the window's memfd, at its size now, or the renderer's dma-buf.
    fn attachShm(
        connection: *X11,
        index: u32,
        seg: x11.shm.Seg,
        renderer: *const Renderer,
        loaded: *const State.Loaded,
        message: *proto.ErrorMessage,
    ) error{ErrorMessage}!void {
        const fd = if (renderer.target.readback.memfd_mapping != null)
            proto.fds.window_base + @as(std.os.linux.fd_t, @intCast(index))
        else
            try renderer.exportFrames(loaded, message);
        defer if (renderer.target.readback.memfd_mapping == null) {
            linux.close(.flush_unreachable, fd);
        };
        x11.shm.request.AttachFd(
            &connection.sink,
            proto.fds.display,
            connection.shm_opcode,
            seg,
            fd,
            true,
        ) catch |e| switch (e) {
            error.WriteFailed => connection.writeFailed(),
            else => errExit("MIT-SHM AttachFd failed: {t}", .{e}),
        };
    }

    fn createPixmaps(connection: *X11, ids: WindowIds, window: proto.Request.Window) void {
        const x11_window: x11.Window = @fromBackingInt(window.handle);
        for (0..ids.pixmap_count) |index| connection.sink.CreatePixmap(
            ids.pixmap(index),
            x11_window.resource().drawable(),
            .{ .depth = connection.depth, .width = window.width, .height = window.height },
        ) catch connection.writeFailed();
    }

    /// Shows the frame in the idle pixmap at index: the renderer drew it into
    /// the pixmap's dma-buf, or the GPU copied it into the window's memfd.
    fn present(
        connection: *X11,
        window: *Window,
        attached: proto.Request.Window,
        index: usize,
    ) void {
        if (window.destroyed) return;
        const ids = connection.windowIds(attached.index, window.pixmaps.len);
        const pixmap = ids.pixmap(index);
        if (window.shm_size != null) x11.shm.request.PutImage(&connection.sink, connection.shm_opcode, .{
            .drawable = pixmap.drawable(),
            .gc_id = ids.gc,
            .total_width = attached.width,
            .total_height = attached.height,
            .src_width = attached.width,
            .src_height = attached.height,
            .dst_x = 0,
            .dst_y = 0,
            .depth = connection.depth,
            .format = .z_pixmap,
            .send_event = false,
            .seg = ids.segs[window.seg],
            .offset = 0,
        }) catch connection.writeFailed();
        connection.serial = (connection.serial & ~serial_count_mask) |
            ((connection.serial +% 1) & serial_count_mask);
        window.pixmaps[index] = .{ .idle = false, .serial = connection.serial };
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

    fn dri3Modifiers(connection: *const X11) bool {
        return if (connection.dri3) |dri3| dri3.modifiers else false;
    }

    fn sendDri3Open(connection: *X11, status: *proto.Status, opcode: u8) void {
        x11.dri3.open(&connection.sink, opcode, connection.root.drawable(), 0) catch
            connection.writeFailed();
        connection.awaitReply(status, .dri3_open, .dri3_open);
    }

    /// A request whose reply comes once the server has processed the ones
    /// before it, which then finishes the request.
    fn sendSync(connection: *X11, status: *proto.Status, request: RoundTrip.Request) void {
        x11.present.queryVersion(&connection.sink, connection.present_opcode, 1, 2) catch
            connection.writeFailed();
        connection.awaitReply(status, request, .present_query_version);
    }

    /// Asks which modifiers the X server takes for the window, whose reply
    /// finishes the request.
    fn sendGetSupportedModifiers(
        connection: *X11,
        status: *proto.Status,
        handle: u32,
        request: RoundTrip.Request,
    ) void {
        x11.dri3.getSupportedModifiers(
            &connection.sink,
            connection.dri3.?.opcode,
            @fromBackingInt(handle),
            connection.depth.byte(),
            32,
        ) catch connection.writeFailed();
        connection.awaitReply(status, request, .dri3_get_supported_modifiers);
    }

    /// Sends the request just written, whose reply finishes request.
    fn awaitReply(
        connection: *X11,
        status: *proto.Status,
        request: RoundTrip.Request,
        wait: proto.X11Wait,
    ) void {
        connection.writer.interface.flush() catch connection.writeFailed();
        connection.round_trip = .{ .sequence = connection.sink.sequence, .request = request };
        status.x11_wait.store(wait, .monotonic);
    }

    fn endRoundTrip(connection: *X11, status: *proto.Status) void {
        connection.round_trip = null;
        status.x11_wait.store(.none, .monotonic);
    }

    /// One read, of what the X server has sent so far, through recvmsg, since
    /// a read would drop the fd that comes with DRI3 Open's reply.
    fn receive(connection: *X11) void {
        const reader = &connection.reader.interface;
        const buffered_size = reader.end - reader.seek;
        @memmove(reader.buffer[0..buffered_size], reader.buffer[reader.seek..reader.end]);
        reader.seek = 0;
        reader.end = buffered_size;
        // takeX11Messages exits on a message over the buffer
        if (reader.end == reader.buffer.len) unreachable;
        var fds: [1]std.os.linux.fd_t = undefined;
        const received = switch (linux.recvWithFds(
            proto.fds.display,
            reader.buffer[reader.end..],
            &fds,
            0,
        )) {
            .received => |received| received,
            .errno => |e| errExit("recvmsg from the X server failed, errno {d}", .{e}),
        };
        if (received.size == 0) errExit("the X server closed sop's connection", .{});
        if (received.fds_truncated) errExit("the X server sent more than 1 fd at once", .{});
        if (received.fds_count == 1) {
            const asked = if (connection.round_trip) |round_trip|
                round_trip.request == .dri3_open
            else
                false;
            if (!asked or connection.received_fd != null) {
                errExit("the X server sent an fd sop didn't ask for", .{});
            }
            connection.received_fd = fds[0];
        }
        reader.end += received.size;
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
    for (proto.vulkan_search_dirs) |dir| dir_size_max = @max(dir_size_max, dir.len);
    break :blk dir_size_max + "/".len + proto.vulkan_name.len + 1;
};

/// dlerror's text, which a failed dlopen or dlsym always sets.
fn dlerrorText() proto.Dlerror {
    const text = std.mem.span(dlerror() orelse
        errExit("dlopen or dlsym failed with no dlerror", .{}));
    var result: proto.Dlerror = .{ .buf = undefined, .size = @min(255, text.len) };
    @memcpy(result.buf[0..result.size], text[0..result.size]);
    return result;
}

fn write(writer: *linux.FdWriter, bytes: []const u8) void {
    writer.interface.writeAll(bytes) catch writeFailed(writer);
}

fn flush(writer: *linux.FdWriter) void {
    writer.interface.flush() catch writeFailed(writer);
}

/// The reply is dropped if the app hung up, which the main loop sees next.
fn writeFailed(writer: *linux.FdWriter) void {
    switch (writer.errno) {
        .PIPE, .CONNRESET => _ = writer.interface.consumeAll(),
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
/// and a color attachment. exportableModifiers checks the export.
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

/// Keeps the modifiers whose window images the driver exports as dma-bufs,
/// in order, and returns how many. Vulkan allows in vkCreateImage's list only
/// the modifiers that pass this query.
fn exportableModifiers(
    instance: vk.InstanceProxy,
    physical_device: vk.PhysicalDevice,
    modifiers: []u64,
    message: *proto.ErrorMessage,
) error{ErrorMessage}!usize {
    var count: usize = 0;
    for (modifiers) |modifier| {
        switch (try imageExport(instance, physical_device, modifier, .{ .color_attachment = true }, message)) {
            .exports => {
                modifiers[count] = modifier;
                count += 1;
            },
            .unsupported => log.info(
                "dma-buf modifier 0x{x} dropped: the driver can't make window images with it",
                .{modifier},
            ),
            .not_exportable => log.info(
                "dma-buf modifier 0x{x} dropped: the driver can't export window images with it",
                .{modifier},
            ),
        }
    }
    return count;
}

/// Whether the driver copies into images of the linear modifier, which the
/// X server's DRI3 1.0 takes.
fn linearCopyModifier(
    name: []const u8,
    driver_modifiers: []const vk.DrmFormatModifierPropertiesEXT,
) bool {
    const copies = for (driver_modifiers) |*driver_modifier| {
        if (driver_modifier.drm_format_modifier == drm_format_mod_linear and
            driver_modifier.drm_format_modifier_plane_count == 1 and
            driver_modifier.drm_format_modifier_tiling_features.transfer_dst) break true;
    } else false;
    if (!copies) {
        log.info(
            "{s} can't copy into linear dma-bufs: windows show frames through shared memory",
            .{name},
        );
        return false;
    }
    return true;
}

/// Whether the driver exports images of the linear modifier as dma-bufs.
fn linearExports(
    instance: vk.InstanceProxy,
    physical_device: vk.PhysicalDevice,
    name: []const u8,
    message: *proto.ErrorMessage,
) error{ErrorMessage}!bool {
    switch (try imageExport(instance, physical_device, drm_format_mod_linear, .{ .transfer_dst = true }, message)) {
        .exports => return true,
        .unsupported => log.info("{s} can't make linear images to export as dma-bufs: windows show " ++
            "frames through shared memory", .{name}),
        .not_exportable => log.info("{s} can't export linear images as dma-bufs: windows show frames " ++
            "through shared memory", .{name}),
    }
    return false;
}

/// Whether the driver makes window images of the modifier with usage, and
/// exports them as dma-bufs.
fn imageExport(
    instance: vk.InstanceProxy,
    physical_device: vk.PhysicalDevice,
    modifier: u64,
    usage: vk.ImageUsageFlags,
    message: *proto.ErrorMessage,
) error{ErrorMessage}!enum { exports, unsupported, not_exportable } {
    const modifier_info: vk.PhysicalDeviceImageDrmFormatModifierInfoEXT = .{
        .drm_format_modifier = modifier,
        .sharing_mode = .exclusive,
    };
    const external_info: vk.PhysicalDeviceExternalImageFormatInfo = .{
        .p_next = &modifier_info,
        .handle_type = .{ .dma_buf_ext = true },
    };
    var external_properties: vk.ExternalImageFormatProperties = .{
        .external_memory_properties = undefined,
    };
    var properties: vk.ImageFormatProperties2 = .{
        .p_next = &external_properties,
        .image_format_properties = undefined,
    };
    switch (instance.wrapper.dispatch.vkGetPhysicalDeviceImageFormatProperties2.?(
        physical_device,
        &.{
            .p_next = &external_info,
            .format = Renderer.format,
            .type = .@"2d",
            .tiling = .drm_format_modifier_ext,
            .usage = usage,
        },
        &properties,
    )) {
        .success => {},
        .error_format_not_supported => return .unsupported,
        else => |result| return message.set(.{
            .vkGetPhysicalDeviceImageFormatProperties2 = result,
        }),
    }
    if (!external_properties.external_memory_properties.external_memory_features.exportable) {
        return .not_exportable;
    }
    return .exports;
}

const drm_format_mod_linear = 0;

/// For exporting images as dma-bufs.
const dma_buf_extensions = memory_export_extensions ++ [_][*:0]const u8{
    vk.device_extensions.ext_image_drm_format_modifier.name,
    vk.device_extensions.ext_queue_family_foreign.name,
};

/// For host_memory dma_buf.
const memory_export_extensions = [_][*:0]const u8{
    vk.device_extensions.khr_external_memory_fd.name,
    vk.device_extensions.ext_external_memory_dma_buf.name,
};

/// Whether the driver imports memory backed by a file, from trying a page
/// of a memfd: RADV refuses, since amdgpu's userptr takes only anonymous
/// memory, and only vkAllocateMemory says so.
fn importProbe(
    device: vk.DeviceProxy,
    check: *const State.DeviceList.Check,
    message: *proto.ErrorMessage,
) error{ErrorMessage}!proto.HostMemory {
    if (!check.host_import) {
        log.info("the driver can't import host memory: sop exports dma-bufs", .{});
        return .dma_buf;
    }
    const memfd = switch (linux.memfdCreate("vow import probe", .{})) {
        .fd => |fd| fd,
        .errno => |e| return message.set(.{ .import_probe = .{
            .call = .memfd_create,
            .errno = @backingInt(e),
        } }),
    };
    defer linux.close(.flush_unreachable, memfd);
    const size = proto.host_import_alignment;
    const truncate_errno = linux.ftruncate(memfd, size);
    if (truncate_errno != .SUCCESS) return message.set(.{ .import_probe = .{
        .call = .ftruncate,
        .errno = @backingInt(truncate_errno),
    } });
    const mapping = switch (linux.mmap(.shared_rw, memfd, size)) {
        .mapped => |mapped| mapped,
        .errno => |e| return message.set(.{ .import_probe = .{
            .call = .mmap,
            .errno = @backingInt(e),
        } }),
    };
    defer linux.munmap(mapping);
    const handle_type: vk.ExternalMemoryHandleTypeFlags = .{ .host_allocation_ext = true };
    var host_properties: vk.MemoryHostPointerPropertiesEXT = .{ .memory_type_bits = undefined };
    switch (device.wrapper.dispatch.vkGetMemoryHostPointerPropertiesEXT.?(
        device.handle,
        handle_type,
        mapping.ptr,
        &host_properties,
    )) {
        .success => {},
        else => |result| return message.set(.{ .vkGetMemoryHostPointerPropertiesEXT = result }),
    }
    const imported = imported: {
        if (host_properties.memory_type_bits == 0) break :imported false;
        const import: vk.ImportMemoryHostPointerInfoEXT = .{
            .handle_type = handle_type,
            .p_host_pointer = mapping.ptr,
        };
        var memory: vk.DeviceMemory = undefined;
        switch (device.wrapper.dispatch.vkAllocateMemory.?(device.handle, &.{
            .p_next = &import,
            .allocation_size = size,
            .memory_type_index = @ctz(host_properties.memory_type_bits),
        }, null, &memory)) {
            .success => {
                device.freeMemory(memory, null);
                break :imported true;
            },
            .error_invalid_external_handle => break :imported false,
            else => |result| return message.set(.{ .vkAllocateMemory = .{
                .memory = .import_probe,
                .result = result,
            } }),
        }
    };
    if (imported) return .memfd;
    if (!check.memory_exports) return message.set(.no_shared_memory);
    log.info("the driver doesn't import memory backed by a file: sop exports dma-bufs", .{});
    return .dma_buf;
}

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
    if (@backingInt(level) > @backingInt(log_level)) return;
    // a pipe's writes up to PIPE_BUF are atomic
    var buffer: [4096]u8 = undefined;
    var line: std.Io.Writer = .fixed(&buffer);
    const stderr = std.debug.lockStderr(&.{}).terminal();
    defer std.debug.unlockStderr();
    std.log.defaultLogFileTerminal(level, scope, format, args, .{
        .writer = &line,
        .mode = stderr.mode,
    }) catch |e| switch (e) {
        // cut short instead of split across writes
        error.WriteFailed => {
            const cut = "...\n";
            @memcpy(buffer[buffer.len - cut.len ..], cut);
            line.end = buffer.len;
        },
    };
    // like std.log.defaultLog, it drops what stderr can't take
    stderr.writer.writeAll(line.buffered()) catch {};
}

/// From the command-line; until then, an error is the only log line sop
/// writes.
var log_level: std.log.Level = .err;

fn panicFn(msg: []const u8, first_trace_addr: ?usize) noreturn {
    switch (claimCrash()) {
        .claimed => {},
        .nested => std.process.abort(),
        .other_thread => awaitOtherCrash(),
    }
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
/// The thread printing a crash's trace, or 0. Crash handlers run on any
/// thread, and the driver's threads can crash at the same time as sop's.
var crashing_tid: std.atomic.Value(std.os.linux.pid_t) = .init(0);

const CrashClaim = enum {
    claimed,
    /// this thread crashed again while printing its trace
    nested,
    other_thread,
};

fn claimCrash() CrashClaim {
    const tid = std.os.linux.gettid();
    const owner = crashing_tid.cmpxchgStrong(0, tid, .acq_rel, .acquire) orelse
        return .claimed;
    return if (owner == tid) .nested else .other_thread;
}

/// Lets the thread printing a trace finish it, since its abort ends sop. The
/// limit is for a trace that never finishes.
fn awaitOtherCrash() void {
    var left: std.os.linux.timespec = .{ .sec = 5, .nsec = 0 };
    while (true) switch (std.os.linux.errno(std.os.linux.nanosleep(&left, &left))) {
        .SUCCESS => return,
        .INTR => {},
        else => std.process.abort(),
    };
}

/// For SEGV, ILL, BUS and FPE, as Zig's crash handler, which installs itself
/// with SA.RESETHAND.
fn printCrash(
    sig: std.os.linux.SIG,
    info: *const std.os.linux.siginfo_t,
    context_ptr: ?*anyopaque,
) callconv(.c) void {
    const name = switch (sig) {
        .SEGV => "Segmentation fault",
        .ILL => "Illegal instruction",
        .BUS => "Bus error",
        .FPE => "Arithmetic exception",
        else => unreachable,
    };
    // x86_64 gives no address for a non-canonical one
    const si_kernel = 0x80;
    const addr: ?usize = if (builtin.cpu.arch == .x86_64 and sig == .SEGV and
        info.code == si_kernel) null else @intFromPtr(info.fields.sigfault.addr);
    const context = std.debug.cpu_context.fromPosixSignalContext(context_ptr);
    debug.handleSegfault(addr, name, if (context) |*c| c else null);
}

/// For proto.stack_signal. Sent to sop as a whole, it can land on one of the
/// driver's threads, which forwards it to the main thread.
fn printStackAndExit(
    sig: std.os.linux.SIG,
    info: *const std.os.linux.siginfo_t,
    context_ptr: ?*anyopaque,
) callconv(.c) void {
    // a crash is already ending sop
    if (crashing_tid.load(.acquire) != 0) return;
    const pid = std.os.linux.getpid();
    // only from the app, or forwarded from a driver's thread below
    const sender = info.fields.common.first.piduid.pid;
    if (sender != std.os.linux.getppid() and sender != pid) return;
    if (std.os.linux.gettid() != pid) {
        switch (std.os.linux.errno(std.os.linux.tgkill(pid, pid, sig))) {
            .SUCCESS => {},
            else => |e| std.debug.panic("tgkill of sop's main thread failed, errno {d}", .{
                @backingInt(e),
            }),
        }
        return;
    }
    if (claimCrash() != .claimed) return;
    const context = std.debug.cpu_context.fromPosixSignalContext(context_ptr);
    const stderr = std.debug.lockStderr(&crash_buffer).terminal();
    // like the crash handler, it prints what it can
    stderr.writer.writeAll("exiting, since vow is killing sop stuck here:\n") catch {};
    if (context) |*c| printContext(stderr, c) else {
        stderr.writer.writeAll("no CPU context to unwind from\n") catch {};
    }
    std.debug.unlockStderr();
    std.os.linux.exit_group(1);
}

/// Then SIGABRT kills sop, so the app reports the signal as before.
fn printAbort(
    sig: std.os.linux.SIG,
    info: *const std.os.linux.siginfo_t,
    context_ptr: ?*anyopaque,
) callconv(.c) void {
    _ = info;
    switch (claimCrash()) {
        // sop's own panics and crashes abort after their trace
        .nested => {},
        .other_thread => awaitOtherCrash(),
        .claimed => {
            const context = std.debug.cpu_context.fromPosixSignalContext(context_ptr);
            const stderr = std.debug.lockStderr(&crash_buffer).terminal();
            stderr.writer.writeAll("sop got SIGABRT here:\n") catch {};
            printThread(stderr.writer) catch {};
            if (context) |*c| printContext(stderr, c) else {
                stderr.writer.writeAll("no CPU context to unwind from\n") catch {};
            }
            std.debug.unlockStderr();
        },
    }
    // fatal once its action is the default, and blocked until this returns
    const default: std.os.linux.Sigaction = .{
        .handler = .{ .handler = std.os.linux.SIG.DFL },
        .mask = std.os.linux.sigemptyset(),
        .flags = 0,
    };
    switch (std.os.linux.errno(std.os.linux.sigaction(.ABRT, &default, null))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("sigaction of SIGABRT failed, errno {d}", .{@backingInt(e)}),
    }
    switch (std.os.linux.errno(std.os.linux.tgkill(
        std.os.linux.getpid(),
        std.os.linux.gettid(),
        sig,
    ))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("tgkill of SIGABRT failed, errno {d}", .{@backingInt(e)}),
    }
}

/// sop makes no threads of its own, so any other thread is one the driver or
/// a layer made. The tests read this line to tell a driver's crash from sop's.
fn printThread(w: *std.Io.Writer) error{WriteFailed}!void {
    const tid = std.os.linux.gettid();
    if (tid == std.os.linux.getpid()) return w.writeAll("on sop's main thread\n");
    try w.print("on driver thread {d}\n", .{tid});
}

/// Prints what it can: an error only cuts it short.
fn printContext(stderr: std.Io.Terminal, context: std.debug.CpuContextPtr) void {
    // The unwind below can crash in a driver's code, and prints nothing in a
    // stripped sop.
    printPc(stderr.writer, context.getPc()) catch {};
    std.debug.writeCurrentStackTrace(
        .{ .context = context, .allow_unsafe_unwind = true },
        stderr,
    ) catch {};
    const sp = switch (builtin.cpu.arch) {
        .x86_64 => context.gprs.get(.rsp),
        .aarch64 => context.sp,
        else => @compileError("printContext needs this architecture's stack pointer"),
    };
    printReturnAddresses(stderr, sp) catch {};
}

/// What the unwind can miss, such as frames in code without unwind
/// information: the words on the stack that point just past a call
/// instruction, and the executable mappings to place them in. Then the source
/// of those in sop's own code, since only the app's binary has sop's debug
/// information.
fn printReturnAddresses(t: std.Io.Terminal, sp: u64) error{WriteFailed}!void {
    const w = t.writer;
    const own_code = @intFromPtr(&printReturnAddresses);
    var sop_code: ?stackscan.Mapping = null;
    const maps = switch (linux.open(.cwd, "/proc/self/maps", .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| return w.print("open of /proc/self/maps failed, errno {d}\n", .{
            @backingInt(e),
        }),
    };
    defer linux.close(.ignore_flush_error, maps);
    var mappings: stackscan.Mappings = .init(maps, &maps_buffer);
    // At a stack overflow, the stack pointer is in the stack's guard. A guard
    // mapping can't be read, and the stack is the mapping after it. Guard
    // pages that madvise installed are in the stack's own mapping, and the
    // scan skips them.
    var stack: union(enum) {
        unknown,
        guard_end: u64,
        found: struct { start: u64, end: u64 },
    } = .unknown;
    try w.writeAll("sop's executable mappings:\n");
    while (mappings.next() catch return w.print("read of /proc/self/maps failed, errno {d}\n", .{
        @backingInt(mappings.reader.errno),
    })) |mapping| {
        if (sp >= mapping.start and sp < mapping.end) {
            stack = if (mapping.readable)
                .{ .found = .{ .start = sp, .end = mapping.end } }
            else
                .{ .guard_end = mapping.end };
        } else if (stack == .guard_end and mapping.start == stack.guard_end) {
            stack = .{ .found = .{ .start = mapping.start, .end = mapping.end } };
        }
        if (own_code >= mapping.start and own_code < mapping.end) sop_code = mapping;
        if (!mapping.executable) continue;
        try w.print("  {s}\n", .{mapping.line});
        if (!executable_mappings.add(mapping)) {
            try w.writeAll("  (the scan below leaves out the mapping above)\n");
        }
    }
    const scan = switch (stack) {
        .unknown => return w.print("the stack pointer 0x{x} is in no mapping\n", .{sp}),
        .guard_end => return w.print(
            "the stack pointer 0x{x} is in an unreadable mapping, with no mapping after it\n",
            .{sp},
        ),
        .found => |*found| found,
    };
    if (scan.start != sp) try w.print(
        "the stack pointer 0x{x} is in an unreadable mapping, a stack's guard, so the " ++
            "scan starts at the mapping after it, 0x{x}\n",
        .{ sp, scan.start },
    );
    const mem = switch (linux.open(.cwd, "/proc/self/mem", .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| return w.print("open of /proc/self/mem failed, errno {d}\n", .{
            @backingInt(e),
        }),
    };
    defer linux.close(.ignore_flush_error, mem);
    try w.writeAll("words on the stack that point just past a call, innermost first:\n");
    var addresses: stackscan.ReturnAddresses = .init(
        mem,
        &executable_mappings,
        scan.start,
        @min(scan.end, scan.start + stackscan.max_scan_size),
    );
    var found: u32 = 0;
    var in_sop: [stackscan.max_return_addresses]usize = undefined;
    var in_sop_count: usize = 0;
    while (addresses.next() catch |e| switch (e) {
        error.ReadFailed => return w.print("read of /proc/self/mem failed, errno {d}\n", .{
            @backingInt(addresses.errno),
        }),
        error.EndOfStream => return w.writeAll("/proc/self/mem ended\n"),
    }) |address| {
        try w.print("  sp+0x{x}: 0x{x}\n", .{ address.sp_offset, address.address });
        if (sop_code) |code| if (address.address >= code.start and address.address < code.end) {
            in_sop[in_sop_count] = address.address;
            in_sop_count += 1;
        };
        found += 1;
        if (found == stackscan.max_return_addresses) {
            try w.print("  (the scan stops at {d})\n", .{stackscan.max_return_addresses});
            break;
        }
    }
    if (addresses.unreadable_size != 0) try w.print(
        "  (the scan skipped 0x{x} bytes it couldn't read, such as a stack's guard pages)\n",
        .{addresses.unreadable_size},
    );
    if (in_sop_count == 0 or !std.options.allow_stack_tracing) return;
    try w.writeAll("the words in sop's code, with their source:\n");
    try std.debug.writeStackTrace(&.{
        .return_addresses = in_sop[0..in_sop_count],
        .skipped = .none,
    }, t);
}

/// Prints the mapping the program counter is in, and the offset in the
/// mapping's file. A stripped sop's report has no other line that places it.
fn printPc(w: *std.Io.Writer, pc: usize) error{WriteFailed}!void {
    const maps = switch (linux.open(.cwd, "/proc/self/maps", .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| return w.print("open of /proc/self/maps failed, errno {d}\n", .{
            @backingInt(e),
        }),
    };
    defer linux.close(.ignore_flush_error, maps);
    var mappings: stackscan.Mappings = .init(maps, &maps_buffer);
    while (mappings.next() catch return w.print("read of /proc/self/maps failed, errno {d}\n", .{
        @backingInt(mappings.reader.errno),
    })) |mapping| {
        if (pc < mapping.start or pc >= mapping.end) continue;
        if (mapping.path.len == 0) return w.print(
            "pc 0x{x} is 0x{x} into an anonymous mapping\n",
            .{ pc, pc - mapping.start },
        );
        return w.print("pc 0x{x} is at {s}+0x{x}\n", .{
            pc,
            mapping.path,
            pc - mapping.start + mapping.offset,
        });
    }
    try w.print("pc 0x{x} is in no mapping\n", .{pc});
}

/// printReturnAddresses's, outside the stack.
var maps_buffer: [stackscan.Mappings.buffer_size]u8 = undefined;
var executable_mappings: stackscan.Executable = .{};

/// For bytes that follow a request, which the app sends with it.
fn exitMidRequestReadError(
    reader: *const linux.FdReader,
    e: error{ ReadFailed, EndOfStream },
) noreturn {
    switch (e) {
        error.EndOfStream => errExit("the app hung up mid request", .{}),
        error.ReadFailed => errExit(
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

fn dri3Arg(args: *std.process.Args.Iterator) @FieldType(X11, "dri3") {
    const opcode = numberArg(u8, args, "DRI3 opcode");
    const modifiers = numberArg(u1, args, "DRI3 modifiers") == 1;
    // extension opcodes start at 128
    if (opcode == 0) {
        if (modifiers) errExit("DRI3 modifiers on the command-line without DRI3", .{});
        return null;
    }
    return .{ .opcode = opcode, .modifiers = modifiers };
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
    // not std.process.exit: in a single threaded build it ends only this
    // thread, and the driver's threads would keep sop alive
    std.os.linux.exit_group(@backingInt(status));
}

// from the system's libdl and libpthread, which Gpu.init puts in place of
// libdl_stub.zig and libpthread_stub.zig
extern fn __libc_start_main(
    main: *const fn (c_int, [*]const [*:0]const u8) callconv(.c) c_int,
    argc: c_int,
    argv: [*]const [*:0]const u8,
    init: ?*const anyopaque,
    fini: ?*const anyopaque,
    rtld_fini: ?*const fn () callconv(.c) void,
    stack_end: *anyopaque,
) c_int;
extern fn dlopen(path: ?[*:0]const u8, flags: c_int) ?*anyopaque;
extern fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn dlerror() ?[*:0]const u8;
extern fn pthread_key_create(key: *c_uint, destructor: *const fn (?*anyopaque) callconv(.c) void) c_int;
extern fn pthread_setspecific(key: c_uint, value: ?*const anyopaque) c_int;
extern fn pthread_once(once: *c_int, init: *const fn () callconv(.c) void) c_int;
const rtld_now = 2;
const rtld_next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));

const ThreadStart = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;
const PthreadCreate = *const fn (
    thread: *anyopaque,
    attr: ?*const anyopaque,
    start: ThreadStart,
    arg: ?*anyopaque,
) callconv(.c) c_int;

/// libc's, which sop's pthread_create wraps
var libc_pthread_create: PthreadCreate = undefined;
/// A preloaded library's constructor can start a thread before libcMain.
/// PTHREAD_ONCE_INIT is 0 in glibc and musl.
var thread_signal_stacks_once: c_int = 0;
/// Each thread's signal stack mapping, which its exit unmaps.
var signal_stack_key: c_uint = undefined;

/// Zig gives sop's main thread a signal stack, but the threads the driver
/// starts have none, and a stack overflow on one would kill sop with no
/// trace.
fn initThreadSignalStacks() callconv(.c) void {
    const sym = dlsym(rtld_next, "pthread_create") orelse
        errExit("dlsym of libc's pthread_create failed: {f}", .{&dlerrorText()});
    libc_pthread_create = @ptrCast(@alignCast(sym));
    switch (pthread_key_create(&signal_stack_key, &freeSignalStack)) {
        0 => {},
        else => |e| errExit("pthread_key_create failed, errno {d}", .{e}),
    }
}

/// The start routine and its argument, at the bottom of the thread's signal
/// stack mapping.
const SignalStackHeader = extern struct {
    start: ThreadStart,
    arg: ?*anyopaque,
};
const signal_stack_mapping_size = std.options.signal_stack_size.?;
const signal_stack_header_size = std.mem.alignForward(usize, @sizeOf(SignalStackHeader), 16);

/// sop is the executable, so the driver's threads start here, ahead of libc.
export fn pthread_create(
    thread: *anyopaque,
    attr: ?*const anyopaque,
    start: ThreadStart,
    arg: ?*anyopaque,
) c_int {
    switch (pthread_once(&thread_signal_stacks_once, &initThreadSignalStacks)) {
        0 => {},
        else => |e| errExit("pthread_once failed, errno {d}", .{e}),
    }
    const rc = std.os.linux.mmap(
        null,
        signal_stack_mapping_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| {
            log.err("mmap of a thread's signal stack failed, errno {d}", .{@backingInt(e)});
            // pthread_create's error for any resource it can't get
            return @backingInt(std.os.linux.E.AGAIN);
        },
    }
    const header: *SignalStackHeader = @ptrFromInt(rc);
    header.* = .{ .start = start, .arg = arg };
    const result = libc_pthread_create(thread, attr, &startWithSignalStack, header);
    if (result != 0) unmapSignalStack(header);
    return result;
}

fn startWithSignalStack(header_ptr: ?*anyopaque) callconv(.c) ?*anyopaque {
    const header: *SignalStackHeader = @ptrCast(@alignCast(header_ptr.?));
    const base: [*]u8 = @ptrCast(header);
    switch (std.os.linux.errno(std.os.linux.sigaltstack(&.{
        .sp = base + signal_stack_header_size,
        .flags = 0,
        .size = signal_stack_mapping_size - signal_stack_header_size,
    }, null))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("sigaltstack failed, errno {d}", .{@backingInt(e)}),
    }
    switch (pthread_setspecific(signal_stack_key, header)) {
        0 => {},
        else => |e| std.debug.panic("pthread_setspecific failed, errno {d}", .{e}),
    }
    return header.start(header.arg);
}

/// At the thread's exit, whether it returned or called pthread_exit.
fn freeSignalStack(header_ptr: ?*anyopaque) callconv(.c) void {
    switch (std.os.linux.errno(std.os.linux.sigaltstack(&.{
        // unread with DISABLE
        .sp = undefined,
        .flags = std.os.linux.SS.DISABLE,
        .size = 0,
    }, null))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("sigaltstack failed, errno {d}", .{@backingInt(e)}),
    }
    unmapSignalStack(@ptrCast(@alignCast(header_ptr.?)));
}

fn unmapSignalStack(header: *SignalStackHeader) void {
    switch (std.os.linux.errno(std.os.linux.munmap(@ptrCast(header), signal_stack_mapping_size))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("munmap of a signal stack failed, errno {d}", .{@backingInt(e)}),
    }
}

/// Marks sop's lines among the app's on a shared stderr.
const log = std.log.scoped(.sop);

const builtin = @import("builtin");
const std = @import("std");
const linux = @import("linux");
const stackscan = @import("stackscan");
const vk = @import("vulkan");
const proto = @import("proto");
const wl = @import("wl");
const x11 = @import("x11");
