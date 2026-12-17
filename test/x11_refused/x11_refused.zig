//! The X server refuses a request that made a window's pixmaps. The test is
//! the X server, over a socketpair. sop replies to attachWindow before the
//! server's error comes, so the error has to fail the window's frame, not
//! end sop. A resize then makes the window's pixmaps again, and its frame
//! renders.

const vow = @import("vow_template").configure(.{
    .WindowId = enum { main },
    .ModuleId = enum { app },
}, .{
    .application_name = "x11_refused",
    .application_version = 0,
    .windows = .{ .main = .{ .max_passes = 1, .max_draws = 0 } },
    .window_buffering = .double_buffered,
    .modules = .{ .app = .{} },
});

pub const std_options: std.Options = .{ .logFn = vow_log.logFn };

const x11_window = 0x0040_0001;
const shm_opcode = 130;
const present_opcode = 131;
const shm_attach_fd = 6;
const present_query_version = 0;
const present_pixmap = 1;
const free_pixmap = 54;
const bad_access = 10;
const bad_pixmap = 4;
const device_timeout_ms = 60_000;

var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    deadline.start(.{ .seconds = 120, .on_expire = printLogs });
    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    while (true) {
        run(init.environ) catch continue;
        break;
    }
}

/// The test with one sop, which a known driver fault starts over.
fn run(environ: std.process.Environ) error{KnownDriverFault}!void {
    const sockets = switch (linux.socketpair(.stream, .{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.socket, sockets[0]);
    var server: Server = .{ .socket = sockets[0] };
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = environ,
            .display = .{ .x11 = .{
                .socket = sockets[1],
                .resource_id_base = 0x0200_0000,
                .resource_id_mask = 0x001f_ffff,
                .depth = 24,
                .shm_opcode = shm_opcode,
                .present_opcode = present_opcode,
                .dri3 = null,
                .root = 0x0000_0100,
                .present_serial_base = 0,
            } },
            .sop_stderr = .{ .fd = sop_log.fd() },
            .sop_log_level = .info,
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch errExit("vow error: {f}", .{err});
    }
    try devices.pickAndCreate(&gpu, device_timeout_ms);
    defer gpu.deinit(.default);
    {
        var err: vow.AttachWindowError = undefined;
        gpu.attachWindow(&err, .main, .{
            .width = 64,
            .height = 48,
            .handle = .{ .x11 = x11_window },
        }, .default) catch errExit("vow error: {f}", .{err});
    }

    deadline.waitFor("sop's MIT-SHM AttachFd");
    const attach_fd = server.awaitRequest(shm_opcode, shm_attach_fd);
    server.sendError(bad_access, attach_fd, 0, shm_opcode, shm_attach_fd);
    const failure = awaitRefusal(&gpu, &server);
    switch (failure.message) {
        .x11_refused => |refused| if (refused.code != bad_access or
            refused.major_opcode != shm_opcode or refused.minor_opcode != shm_attach_fd)
        {
            errExit("the frame failed with the wrong refusal: {f}", .{failure});
        },
        else => errExit("the frame failed with something other than the refusal: {f}", .{failure}),
    }
    if (failure.kind != .other) errExit("the refusal's kind is {t}, not other", .{failure.kind});

    // sop frees the pixmaps the refused requests may have made, and the
    // server's error for one never made is expected
    deadline.waitFor("sop's FreePixmap of the refused window's pixmap");
    while (server.first_free == null) _ = server.nextBuffered() orelse server.receive();
    server.sendError(bad_pixmap, server.first_free.?, 0, free_pixmap, 0);

    {
        var err: vow.ResizeWindowError = undefined;
        gpu.resizeWindow(&err, .main, 32, 24, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    if (!gpu.windowReady(.main)) errExit(
        "the window isn't ready for a frame after its resize",
        .{},
    );
    gpu.beginFrame(.main).pass(.{ .clear = .{ 0, 0, 1, 1 } });
    gpu.submit(.main, .{});
    deadline.waitFor("the Present Pixmap of the frame after the resize");
    _ = server.awaitRequest(present_opcode, present_pixmap);
    if (gpu.frameFailure(.main)) |after| errExit("the frame after the resize failed: {f}", .{after});
    if (!gpu.frameRendered(.main)) errExit("sop presented the frame before it rendered", .{});
    gpu.frameShown(.main);

    // the detach's sync comes after its requests, so every FreePixmap since
    // the refusal is in: the refusal's two, and the detach's two. The
    // resize, from no pixmaps, freed none.
    {
        var err: vow.DetachWindowError = undefined;
        var result = gpu.detachWindow(&err, .main, .{}, .{ .millis = 0 });
        // sop can still be on the frame, which leaves the request unsent
        while (true) {
            if (result) {
                errExit("detachWindow succeeded with the X server's reply unsent", .{});
            } else |_| if (err.kind != .timed_out) errExit("vow error: {f}", .{err});
            const wait = switch (err.message) {
                .sop_timed_out => |timed_out| timed_out.wait,
                else => errExit("vow error: {f}", .{err}),
            };
            std.log.info("detachWindow timed out waiting for the {t}", .{wait});
            if (wait == .reply) break;
            deadline.waitFor("sop to return from the frame for the detach");
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            switch (linux.poll(&fds, -1)) {
                .ready => {},
                .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
            }
            result = gpu.detachWindowResume(&err, .{ .millis = 0 });
        }
    }
    deadline.waitFor("sop's Present QueryVersion, the detach's sync");
    const sync = server.awaitRequest(present_opcode, present_query_version);
    if (server.free_pixmaps != 4) errExit(
        "sop sent {d} FreePixmap since the refusal, not 4",
        .{server.free_pixmaps},
    );
    server.sendQueryVersionReply(sync);
    {
        var err: vow.DetachWindowError = undefined;
        gpu.detachWindowResume(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    std.log.info("the refused window's frame failed, and its resize made it present again", .{});
}

/// Submits frames until one fails. A frame that sop presents before it takes
/// the server's error is shown, as the X server would say.
fn awaitRefusal(gpu: *vow.Gpu, server: *Server) vow.FrameError {
    deadline.waitFor("a frame failing with the X server's refusal");
    var shown: u32 = 0;
    var in_flight = false;
    while (true) {
        if (gpu.frameFailure(.main)) |failure| return failure;
        if (!in_flight) {
            gpu.beginFrame(.main).pass(.{ .clear = .{ 0, 0, 1, 1 } });
            gpu.submit(.main, .{});
            in_flight = true;
        }
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
            .{ .fd = server.socket, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        if (fds[0].revents != 0) {
            var err: vow.DispatchError = undefined;
            gpu.dispatch(&err) catch errExit("vow error: {f}", .{err});
        }
        if (fds[1].revents != 0) {
            server.receive();
            while (server.nextBuffered()) |_| {}
        }
        if (server.presents == shown) continue;
        shown = server.presents;
        if (!gpu.frameRendered(.main)) errExit("sop presented a frame before it rendered", .{});
        gpu.frameShown(.main);
        in_flight = false;
    }
}

/// The test's side of sop's X11 connection: it reads sop's requests, and
/// sends what the test asks.
const Server = struct {
    socket: std.os.linux.fd_t,
    buffer: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    /// Of the last request read.
    sequence: u16 = 0,
    /// FreePixmap requests read since the refusal.
    free_pixmaps: u32 = 0,
    /// The sequence number of the first of them.
    first_free: ?u16 = null,
    presents: u32 = 0,
    refused: bool = false,

    /// Reads sop's requests up to the first with major and minor, and returns
    /// its sequence number. A null minor matches any.
    fn awaitRequest(server: *Server, major: u8, minor: ?u8) u16 {
        while (true) {
            const request = server.nextBuffered() orelse {
                server.receive();
                continue;
            };
            if (request[0] == major and (minor == null or request[1] == minor.?)) return server.sequence;
        }
    }

    /// The next request whole in the buffer, counted.
    fn nextBuffered(server: *Server) ?[]const u8 {
        const buffered = server.buffer[server.start..server.end];
        if (buffered.len < 4) return null;
        const size = @as(usize, std.mem.readInt(u16, buffered[2..4], .little)) * 4;
        if (size == 0) errExit("sop sent a request of length 0, a BIG-REQUESTS one", .{});
        if (buffered.len < size) return null;
        server.start += size;
        server.sequence +%= 1;
        const request = buffered[0..size];
        recent_requests[request_count % recent_requests.len] = .{
            .sequence = server.sequence,
            .major = request[0],
            .minor = request[1],
        };
        request_count += 1;
        if (request[0] == free_pixmap and server.refused) {
            if (server.first_free == null) server.first_free = server.sequence;
            server.free_pixmaps += 1;
        }
        if (request[0] == present_opcode and request[1] == present_pixmap) server.presents += 1;
        return request;
    }

    fn receive(server: *Server) void {
        const buffered_size = server.end - server.start;
        @memmove(server.buffer[0..buffered_size], server.buffer[server.start..server.end]);
        server.start = 0;
        server.end = buffered_size;
        if (server.end == server.buffer.len) errExit(
            "sop sent a request over {d} bytes",
            .{server.buffer.len},
        );
        var fds: [1]std.os.linux.fd_t = undefined;
        const received = switch (linux.recvWithFds(server.socket, server.buffer[server.end..], &fds, 0)) {
            .received => |received| received,
            .errno => |e| errExit("recvmsg from sop failed, errno {d}", .{@backingInt(e)}),
        };
        if (received.size == 0) errExit("sop closed its X11 connection", .{});
        if (received.fds_truncated) errExit("sop sent more than 1 fd at once", .{});
        for (fds[0..received.fds_count]) |fd| linux.close(.flush_unreachable, fd);
        server.end += received.size;
    }

    fn sendError(server: *Server, code: u8, sequence: u16, generic: u32, major: u8, minor: u16) void {
        var message: [32]u8 = @splat(0);
        message[1] = code;
        std.mem.writeInt(u16, message[2..4], sequence, .little);
        std.mem.writeInt(u32, message[4..8], generic, .little);
        std.mem.writeInt(u16, message[8..10], minor, .little);
        message[10] = major;
        server.send(&message);
        server.refused = true;
    }

    fn sendQueryVersionReply(server: *Server, sequence: u16) void {
        var message: [32]u8 = @splat(0);
        message[0] = 1;
        std.mem.writeInt(u16, message[2..4], sequence, .little);
        std.mem.writeInt(u32, message[8..12], 1, .little);
        std.mem.writeInt(u32, message[12..16], 2, .little);
        server.send(&message);
    }

    fn send(server: *const Server, message: *const [32]u8) void {
        switch (linux.write(server.socket, message)) {
            .size => |size| if (size != message.len) errExit("sent {d} bytes of 32", .{size}),
            .errno => |e| errExit("write to sop failed, errno {d}", .{@backingInt(e)}),
        }
    }
};

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &printLogs);
}

/// sop's log, then vow's.
/// sop's last X11 requests, for printLogs, as a hang's stacks can't say
/// what sop sent.
var recent_requests: [16]struct { sequence: u16, major: u8, minor: u8 } = undefined;
var request_count: u32 = 0;

fn printLogs() void {
    sop_log.print();
    std.debug.print("vow's log:\n{s}", .{vow_log.text()});
    std.debug.print("sop's last X11 requests, by sequence number, major and minor opcode:\n", .{});
    const first = request_count -| recent_requests.len;
    for (first..request_count) |index| {
        const request = recent_requests[index % recent_requests.len];
        std.debug.print("  {d}: {d}.{d}\n", .{ request.sequence, request.major, request.minor });
    }
    sop_log.printLayerExits();
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
const sop_log = @import("sop_log");
const vow_log = @import("vow_log");
const devices = @import("devices").Devices(vow, &printLogs);
