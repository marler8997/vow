//! The tests' side of test/layer, the Vulkan layer that stands in for a driver
//! that hangs or fails, or a GPU that doesn't finish, and the messages both
//! sides send. Each sop's layer connects to the test's socket when sop loads
//! Vulkan.

/// The layer's name, in its manifest and in VK_INSTANCE_LAYERS.
pub const layer_name = "VK_LAYER_VOW_test";
/// sop's environment variable with the abstract socket name the layer
/// connects to.
pub const socket_variable = "VOW_TEST_LAYER";
/// An AtLoad's name: what the layer's library does when it loads, as a
/// preloaded library's constructor can, before sop's main.
pub const at_load_variable = "VOW_TEST_AT_LOAD";
pub const AtLoad = enum {
    /// starts a thread and joins it
    thread,
    /// raises SIGINT, which the app blocked, so it stays pending
    interrupt,
    /// connects to the test, answers hung, and blocks until unstall
    hang,
};
/// Holds any Vulkan command's name with its terminator.
pub const function_size = 96;
/// Holds the path of hang_in_read or hang_pointing_into with its terminator.
pub const path_size = 256;

/// From the test to the layer.
pub const Command = extern struct {
    kind: Kind,
    /// hang: blocks every signal first, as a thread stuck in the kernel runs no
    /// signal handler.
    block_signals: bool = false,
    /// The calls of function the command lets through before the one it
    /// takes.
    skip: u8 = 0,
    /// fail: the VkResult the command returns.
    result: i32 = 0,
    /// overflow: what guards the thread's stack.
    guard: Guard = .mapping,
    function: [function_size]u8 = @splat(0),
    /// hang_in_read, hang_pointing_into: the file.
    path: [path_size]u8 = @splat(0),

    pub const Kind = enum(u8) {
        /// The next call of function answers hung, then blocks until unstall.
        hang,
        /// The next call of function opens path, answers hung, then reads it,
        /// which a FUSE server that doesn't answer makes a wait in the kernel
        /// that even SIGKILL doesn't end.
        hang_in_read,
        /// The next call of function maps path as code, keeps a pointer into
        /// it on its stack, and hangs with every signal blocked, so vow scans
        /// sop's stack from outside and reads path's first page through sop.
        hang_pointing_into,
        /// The next call of function returns result instead of calling the
        /// driver.
        fail,
        /// The next vkAllocateMemory that imports host memory returns result,
        /// as RADV's does for memory backed by a file. A driver that can't
        /// import makes none, and sop exports dma-bufs there anyway.
        fail_host_import,
        /// The next vkQueueSubmit answers stalled, its work waiting on the GPU
        /// until unstall.
        stall,
        /// The next call of function answers called.
        report,
        /// The next call of function crashes sop: it reads address 0x38 in
        /// code without unwind information, as a driver's can be, mapped from
        /// a memfd named vow-test-crash.
        crash,
        /// The next call of function crashes sop as crash does on two threads:
        /// the second crashes once the first's crash has reset SIGSEGV's
        /// action to the default, or after 1 s.
        crash_on_two_threads,
        /// The next call of function starts a thread, as a driver does, whose
        /// stack overflows.
        overflow,
        /// The next call of function forks a child, as a driver can, which
        /// keeps sop's fds open until the test's connection to the layer
        /// closes or 60 s pass, then exits sop with code result.
        exit_with_child,
        /// The next call of function closes fd result, sop's end of the
        /// socket, and hangs, so the socket closes with sop still running.
        close_socket,
        /// The next vkAllocateMemory, which has to export a dma-buf,
        /// allocates without the export, and vkGetMemoryFdKHR of that memory
        /// returns the read end of a pipe, which mmap refuses. The case then
        /// runs on drivers that can't export, as lavapipe without
        /// /dev/udmabuf.
        unmappable_export,
        /// Ends the hang, and every stall.
        unstall,
    };
};

pub const Guard = enum(u8) {
    /// a mapping of its own below the stack, as glibc's threads had
    mapping,
    /// pages in the stack's own mapping that madvise installed, as newer
    /// glibc's threads have
    madvise,
};

/// The madvise advice for guard pages, from Linux 6.13 on.
pub const madv_guard_install = 102;

/// From the layer to the test.
pub const Answer = extern struct {
    kind: Kind,
    function: [function_size]u8,

    pub const Kind = enum(u8) { hung, stalled, called };
};

/// The test's listening socket, and the layer of its current sop.
pub const Control = struct {
    listener: std.os.linux.fd_t,
    layer: ?std.os.linux.fd_t = null,
    name: [32]u8,
    name_size: usize,

    /// on_error runs before the test exits on an error, to print what it has.
    pub fn listen(on_error: *const fn () void) Control {
        error_hook = on_error;
        var control: Control = .{ .listener = undefined, .name = undefined, .name_size = 0 };
        const name = std.fmt.bufPrint(&control.name, "vow-test-layer-{d}", .{
            std.os.linux.getpid(),
        }) catch unreachable;
        control.name_size = name.len;
        const flags = std.os.linux.SOCK.SEQPACKET | std.os.linux.SOCK.CLOEXEC |
            std.os.linux.SOCK.NONBLOCK;
        const rc = std.os.linux.socket(std.os.linux.AF.UNIX, flags, 0);
        control.listener = switch (std.os.linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            else => |e| exit("socket failed, errno {d}", .{@backingInt(e)}),
        };
        var address = abstractAddress(name);
        switch (std.os.linux.errno(std.os.linux.bind(
            control.listener,
            @ptrCast(&address),
            addressSize(name),
        ))) {
            .SUCCESS => {},
            else => |e| exit("bind of @{s} failed, errno {d}", .{ name, @backingInt(e) }),
        }
        switch (std.os.linux.errno(std.os.linux.listen(control.listener, 4))) {
            .SUCCESS => {},
            else => |e| exit("listen failed, errno {d}", .{@backingInt(e)}),
        }
        return control;
    }

    /// Closes the connection to the current sop's layer, which ends
    /// exit_with_child's child.
    pub fn disconnect(control: *Control) void {
        close(control.layer.?);
        control.layer = null;
    }

    /// Waits for the layer to connect, then takes its connection, as from a
    /// sop that hasn't reached its main yet.
    pub fn awaitConnect(control: *Control) void {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = control.listener, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        while (true) switch (std.os.linux.errno(std.os.linux.poll(&fds, fds.len, -1))) {
            .SUCCESS => break,
            .INTR => {},
            else => |e| exit("poll of the listening socket failed, errno {d}", .{@backingInt(e)}),
        };
        control.accept();
    }

    /// Takes the connection of the layer in the sop that just loaded Vulkan,
    /// closing the last sop's.
    pub fn accept(control: *Control) void {
        if (control.layer) |layer| close(layer);
        const rc = std.os.linux.accept4(control.listener, null, null, std.os.linux.SOCK.CLOEXEC);
        control.layer = switch (std.os.linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .AGAIN => exit("the test layer didn't connect when sop loaded Vulkan", .{}),
            else => |e| exit("accept4 failed, errno {d}", .{@backingInt(e)}),
        };
    }

    pub fn hangNext(control: *const Control, function: []const u8, opt: struct {
        block_signals: bool = false,
        /// Calls of function to let through first.
        skip: u8 = 0,
    }) void {
        var command: Command = .{
            .kind = .hang,
            .block_signals = opt.block_signals,
            .skip = opt.skip,
        };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn hangNextInRead(control: *const Control, function: []const u8, path: []const u8) void {
        var command: Command = .{ .kind = .hang_in_read };
        setFunction(&command.function, function);
        if (path.len >= path_size) exit("{s} is too long a path", .{path});
        @memcpy(command.path[0..path.len], path);
        control.send(&command);
    }

    pub fn hangNextPointingInto(
        control: *const Control,
        function: []const u8,
        path: []const u8,
    ) void {
        var command: Command = .{ .kind = .hang_pointing_into };
        setFunction(&command.function, function);
        if (path.len >= path_size) exit("{s} is too long a path", .{path});
        @memcpy(command.path[0..path.len], path);
        control.send(&command);
    }

    pub fn failNext(control: *const Control, function: []const u8, result: i32) void {
        var command: Command = .{ .kind = .fail, .result = result };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn failNextHostImport(control: *const Control, result: i32) void {
        var command: Command = .{ .kind = .fail_host_import, .result = result };
        setFunction(&command.function, "vkAllocateMemory");
        control.send(&command);
    }

    pub fn stallNextSubmit(control: *const Control) void {
        var command: Command = .{ .kind = .stall };
        setFunction(&command.function, "vkQueueSubmit");
        control.send(&command);
    }

    pub fn reportNext(control: *const Control, function: []const u8) void {
        var command: Command = .{ .kind = .report };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn crashNext(control: *const Control, function: []const u8) void {
        var command: Command = .{ .kind = .crash };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn crashOnTwoThreadsNext(control: *const Control, function: []const u8) void {
        var command: Command = .{ .kind = .crash_on_two_threads };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn overflowNext(control: *const Control, function: []const u8, guard: Guard) void {
        var command: Command = .{ .kind = .overflow, .guard = guard };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn exitWithChildNext(control: *const Control, function: []const u8, code: u8) void {
        var command: Command = .{ .kind = .exit_with_child, .result = code };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn closeSocketNext(
        control: *const Control,
        function: []const u8,
        socket: std.os.linux.fd_t,
    ) void {
        var command: Command = .{ .kind = .close_socket, .result = socket };
        setFunction(&command.function, function);
        control.send(&command);
    }

    pub fn unmappableNextExport(control: *const Control) void {
        var command: Command = .{ .kind = .unmappable_export };
        setFunction(&command.function, "vkAllocateMemory");
        control.send(&command);
    }

    pub fn unstall(control: *const Control) void {
        control.send(&.{ .kind = .unstall });
    }

    /// Blocks until the layer's next answer, which has to be kind, in
    /// function.
    pub fn awaitAnswer(control: *const Control, kind: Answer.Kind, function: []const u8) void {
        if (!control.answeredBeforeExit(kind, function)) exit(
            "sop exited before the test layer answered {t} in {s}; sop's log says why",
            .{ kind, function },
        );
    }

    /// As awaitAnswer, but false if sop exited first, which closes the
    /// layer's socket after any answer it sent: a sop killed before it got to
    /// function.
    pub fn answeredBeforeExit(
        control: *const Control,
        kind: Answer.Kind,
        function: []const u8,
    ) bool {
        var answer: Answer = undefined;
        const rc = std.os.linux.recvfrom(
            control.layer.?,
            @ptrCast(&answer),
            @sizeOf(Answer),
            0,
            null,
            null,
        );
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            else => |e| exit("recv from the test layer failed, errno {d}", .{@backingInt(e)}),
        }
        // the layer's socket closes only with sop's process
        if (rc == 0) return false;
        if (rc != @sizeOf(Answer)) exit("the test layer sent {d} bytes, not an Answer", .{rc});
        const answered = std.mem.asBytes(&answer)[@offsetOf(Answer, "kind")];
        const answered_kind = std.enums.fromInt(Answer.Kind, answered) orelse
            exit("the test layer answered kind {d}", .{answered});
        const answered_in = std.mem.sliceTo(&answer.function, 0);
        if (answered_kind != kind or !std.mem.eql(u8, answered_in, function)) {
            exit("the test layer answered {t} in {s}, not {t} in {s}", .{
                answered_kind,
                answered_in,
                kind,
                function,
            });
        }
        return true;
    }

    fn send(control: *const Control, command: *const Command) void {
        const rc = std.os.linux.sendto(
            control.layer.?,
            @ptrCast(command),
            @sizeOf(Command),
            0,
            null,
            0,
        );
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            else => |e| exit("send to the test layer failed, errno {d}", .{@backingInt(e)}),
        }
    }

    /// parent, with the layer added for sop: found through VK_ADD_LAYER_PATH
    /// in layer_dir, enabled by VK_INSTANCE_LAYERS after any layers parent
    /// enables, so it's next to the driver, and told control's socket.
    pub fn environ(
        control: *const Control,
        parent: std.process.Environ,
        layer_dir: []const u8,
    ) std.process.Environ {
        var count: usize = 0;
        var instance_layers: ?[]const u8 = null;
        for (parent.block.slice) |maybe_entry| {
            const entry = std.mem.span(maybe_entry.?);
            if (std.mem.startsWith(u8, entry, "VK_INSTANCE_LAYERS=")) {
                instance_layers = entry["VK_INSTANCE_LAYERS=".len..];
                continue;
            }
            if (std.mem.startsWith(u8, entry, "VK_ADD_LAYER_PATH=") or
                std.mem.startsWith(u8, entry, socket_variable ++ "="))
            {
                const name = entry[0..std.mem.indexOfScalar(u8, entry, '=').?];
                exit("the test sets {s} itself", .{name});
            }
            if (count == environ_entries.len - 3) exit("over {d} environment variables", .{count});
            environ_entries[count] = entry.ptr;
            count += 1;
        }
        environ_entries[count] = addVariable("VK_ADD_LAYER_PATH={s}", .{layer_dir});
        environ_entries[count + 1] = if (instance_layers) |layers|
            addVariable("VK_INSTANCE_LAYERS={s}:" ++ layer_name, .{layers})
        else
            addVariable("VK_INSTANCE_LAYERS=" ++ layer_name, .{});
        environ_entries[count + 2] = addVariable(socket_variable ++ "={s}", .{
            control.name[0..control.name_size],
        });
        environ_entries[count + 3] = null;
        return .{ .block = .{ .slice = environ_entries[0 .. count + 3 :null] } };
    }
};

var environ_entries: [1024:null]?[*:0]const u8 = undefined;
var variables: [4096]u8 = undefined;
var variables_size: usize = 0;

fn addVariable(comptime format: []const u8, args: anytype) [*:0]const u8 {
    const variable = std.fmt.bufPrintSentinel(variables[variables_size..], format, args, 0) catch
        exit("the test layer's environment variables are over {d} bytes", .{variables.len});
    variables_size += variable.len + 1;
    return variable.ptr;
}

fn setFunction(field: *[function_size]u8, function: []const u8) void {
    if (function.len >= function_size) exit("{s} is too long a name", .{function});
    @memcpy(field[0..function.len], function);
}

pub fn abstractAddress(name: []const u8) std.os.linux.sockaddr.un {
    var address: std.os.linux.sockaddr.un = .{ .family = std.os.linux.AF.UNIX, .path = @splat(0) };
    @memcpy(address.path[1..][0..name.len], name);
    return address;
}

pub fn addressSize(name: []const u8) std.os.linux.socklen_t {
    return @intCast(@offsetOf(std.os.linux.sockaddr.un, "path") + 1 + name.len);
}

fn close(fd: std.os.linux.fd_t) void {
    switch (std.os.linux.errno(std.os.linux.close(fd))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("close failed, errno {d}", .{@backingInt(e)}),
    }
}

var error_hook: ?*const fn () void = null;

fn exit(comptime format: []const u8, args: anytype) noreturn {
    if (error_hook) |hook| hook();
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
