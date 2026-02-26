//! A window's frames render and reach the compositor until the test asks sop
//! to stall one (a test hook): that one never finishes on the GPU, with sop
//! stuck waiting for it in the driver, as if the GPU hung. It has to never be
//! rendered, and Gpu.deinit has to return. The test is the window's Wayland
//! compositor itself, over a socketpair, so it needs no display server.

const width = 64;
const height = 48;
const surface = 3;
const buffers = [_]u32{ 4, 5 };
/// Before the one that stalls.
const rendered_frames = 3;
/// For a frame to render, or sop to stall one, on any GPU, under validation.
const timeout_ms = 10_000;

pub fn main(init: std.process.Init.Minimal) void {
    const sockets = switch (linux.socketpair(.stream, .{})) {
        .fds => |fds| fds,
        .errno => |e| errExit("socketpair failed, errno {d}", .{@backingInt(e)}),
    };
    const compositor = sockets[0];
    defer linux.close(.socket, compositor);
    defer linux.close(.socket, sockets[1]);

    createSopLog();
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = init.environ,
            .display = .{ .wayland = .{ .socket = sockets[1] } },
            .sop_stderr = .{ .fd = sop_log },
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err) catch errExit("vow error: {f}", .{err});
    }
    createDevice(&gpu);
    {
        var err: vow.AttachWindowError = undefined;
        gpu.attachWindow(&err, .main, .{
            .width = width,
            .height = height,
            .handle = .{ .wayland = surface },
        }) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.NewWindowImagesError = undefined;
        _ = (gpu.newWindowImages(&err, .main) catch errExit("vow error: {f}", .{err})) orelse
            errExit("no images for the window", .{});
    }
    {
        var err: vow.SetWindowBuffersError = undefined;
        gpu.setWindowBuffers(&err, .main, &buffers) catch errExit("vow error: {f}", .{err});
    }
    if (!gpu.windowReady(.main)) errExit("the window isn't ready for a frame", .{});

    const frame = gpu.frame(.main);
    frame.upload_count = 0;
    frame.pass_count = 1;
    frame.passes[0] = .{ .clear = .{ 0, 0, 1, 1 }, .draw_count = 0, .draws = undefined };
    for (0..rendered_frames) |index| {
        gpu.submit(.main);
        expectCommit(compositor, buffers[index % buffers.len]);
        if (!gpu.frameRendered(.main)) {
            errExit("frame {d} was committed but not rendered", .{index});
        }
        gpu.frameShown(.main);
        // done with the frame before, now that this one's committed
        if (index != 0) gpu.releaseWindowBuffer(.main, @intCast((index - 1) % buffers.len));
    }

    gpu.test_hooks.stallNextFrame();
    gpu.submit(.main);
    if (!gpu.test_hooks.awaitStalled(timeout_ms)) {
        errExit("sop didn't stall the frame within {d} ms", .{timeout_ms});
    }
    if (gpu.frameRendered(.main)) errExit("the stalled frame was rendered", .{});
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = compositor, .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    switch (linux.poll(&fds, 0)) {
        .ready => |count| if (count != 0) errExit("the stalled frame was committed", .{}),
        .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
    }
    gpu.deinit();
}

/// sop's frame on the compositor's end: attach of buffer, damage and commit.
fn expectCommit(compositor: std.os.linux.fd_t, buffer: u32) void {
    var actual: [13]u32 = undefined;
    const bytes = std.mem.asBytes(&actual);
    var size: usize = 0;
    while (size < bytes.len) {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = compositor, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, timeout_ms)) {
            .ready => |count| if (count == 0) errExit(
                "sop didn't commit a frame within {d} ms",
                .{timeout_ms},
            ),
            .errno => |e| errExit("poll failed, errno {d}", .{@backingInt(e)}),
        }
        size += switch (linux.recv(compositor, bytes[size..], 0)) {
            .size => |received| if (received == 0)
                errExit("sop's end of the Wayland socket closed", .{})
            else
                received,
            .errno => |e| errExit("recv failed, errno {d}", .{@backingInt(e)}),
        };
    }
    const expected = [13]u32{
        surface, 20 << 16 | 1, buffer, 0, 0, // attach at 0,0
        surface, 24 << 16 | 2, 0, 0, width, height, // damage of all of it
        surface, 8 << 16 | 6, // commit
    };
    if (!std.mem.eql(u32, &actual, &expected)) errExit(
        "sop sent {any}, not attach, damage and commit {any}",
        .{ actual, expected },
    );
}

/// On the best GPU sop lists: a discrete one, then an integrated one.
fn createDevice(gpu: *vow.Gpu) void {
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err) catch errExit("vow error: {f}", .{&err});
    };
    var best: ?struct { index: u32, rank: u2 } = null;
    for (0..device_count) |index| {
        const device = blk: {
            var err: vow.ReadDeviceError = undefined;
            break :blk gpu.readDevice(&err) catch errExit("vow error: {f}", .{err});
        };
        if (device.missing != .nothing) continue;
        const rank: u2 = switch (device.type) {
            .discrete_gpu => 3,
            .integrated_gpu => 2,
            else => 1,
        };
        if (best == null or rank > best.?.rank) best = .{ .index = @intCast(index), .rank = rank };
    }
    const picked = best orelse errExit("vow found no GPU it can use", .{});
    {
        var err: vow.CreateDeviceError = undefined;
        gpu.createDevice(&err, picked.index, &.{}) catch errExit("vow error: {f}", .{&err});
    }
    var err: vow.DeallocDeviceListError = undefined;
    gpu.deallocDeviceList(&err) catch errExit("vow error: {f}", .{err});
}

/// sop's stderr, which errExit prints, so a test that passes prints nothing
/// and its run step can cache.
var sop_log: std.os.linux.fd_t = -1;

fn createSopLog() void {
    sop_log = switch (linux.memfdCreate("sop log", .{})) {
        .fd => |memfd| memfd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    if (sop_log != -1) printSopLog();
    std.log.err(format, args);
    std.process.exit(1);
}

fn printSopLog() void {
    var buffer: [4096]u8 = undefined;
    var offset: u63 = 0;
    while (true) {
        const size = switch (linux.preadAll(sop_log, &buffer, offset)) {
            .full => buffer.len,
            .eof => |size| size,
            .fail => |fail| {
                std.log.err("read of sop's log failed, errno {d}", .{@backingInt(fail.errno)});
                return;
            },
        };
        std.debug.print("{s}", .{buffer[0..size]});
        if (size < buffer.len) return;
        offset += buffer.len;
    }
}

const std = @import("std");
const linux = @import("linux");
const vow = @import("vow");
