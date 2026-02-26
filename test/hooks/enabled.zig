//! The test hooks in vow's own tests (configureFrom in build.zig). A test
//! asks sop for one through Gpu.test_hooks, over a socketpair Gpu.init gives
//! sop at vowproto.fds.end, and sop answers there. It imports nothing that
//! depends on vow_config, so every configuration shares one module.

pub const enabled = true;

var sop_fd: std.os.linux.fd_t = undefined;

const Command = enum(u8) {
    /// The next window frame sop takes waits on the GPU for a semaphore
    /// nothing signals, so it never finishes. With no sync file for it, sop
    /// waits on its fence, and so blocks in the driver, as in a hang.
    stall_next_frame,
};

const Answer = enum(u8) {
    stalled,
};

pub const App = struct {
    socket: std.os.linux.fd_t,

    /// Before the frame's submit, so sop has it when it takes the frame.
    pub fn stallNextFrame(app: App) void {
        const command: Command = .stall_next_frame;
        switch (linux.send(app.socket, std.mem.asBytes(&command), 0)) {
            .size => |size| if (size != 1) std.debug.panic("send of a hook sent {d}", .{size}),
            .errno => |e| std.debug.panic("send of a hook failed, errno {d}", .{e}),
        }
    }

    pub fn awaitStalled(app: App, timeout_ms: i32) bool {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = app.socket, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, timeout_ms)) {
            .ready => |count| if (count == 0) return false,
            .errno => |e| std.debug.panic("poll of the hooks socket failed, errno {d}", .{e}),
        }
        var answer: Answer = undefined;
        switch (linux.recv(app.socket, std.mem.asBytes(&answer), 0)) {
            .size => |size| if (size != 1) std.debug.panic("sop's hooks socket closed", .{}),
            .errno => |e| std.debug.panic("recv of a hook's answer failed, errno {d}", .{e}),
        }
        if (answer != .stalled) std.debug.panic("sop answered {t}, not stalled", .{answer});
        return true;
    }

    pub fn deinit(app: App) void {
        linux.close(.socket, app.socket);
    }
};

/// The app's end, and sop's.
pub fn init() struct { App, std.os.linux.fd_t } {
    const sockets = switch (linux.socketpair(.stream, .{})) {
        .fds => |fds| fds,
        .errno => |e| std.debug.panic("socketpair for the hooks failed, errno {d}", .{e}),
    };
    return .{ .{ .socket = sockets[0] }, sockets[1] };
}

pub fn initSop(fd: std.os.linux.fd_t) void {
    sop_fd = fd;
}

/// In sop, about to submit a window's frame: returns true when the hook
/// submitted it instead, stalled because the test asked; otherwise false, and
/// sop submits it as usual. A stall's semaphore is never destroyed: sop is
/// stuck until it's killed.
pub fn onSubmitFrame(
    device: vk.DeviceProxy,
    queue: vk.Queue,
    command_buffer: vk.CommandBuffer,
    fence: vk.Fence,
) bool {
    var command: Command = undefined;
    switch (linux.recv(sop_fd, std.mem.asBytes(&command), std.os.linux.MSG.DONTWAIT)) {
        // 0: the test's Gpu closed its end
        .size => |size| if (size == 0) return false,
        .errno => |e| switch (e) {
            .AGAIN => return false,
            else => std.debug.panic("recv of a hook failed, errno {d}", .{e}),
        },
    }
    if (command != .stall_next_frame) std.debug.panic("the test sent hook {t}", .{command});
    const timeline: vk.SemaphoreTypeCreateInfo = .{
        .semaphore_type = .timeline,
        .initial_value = 0,
    };
    var semaphore: vk.Semaphore = undefined;
    switch (device.wrapper.dispatch.vkCreateSemaphore.?(
        device.handle,
        &.{ .p_next = &timeline },
        null,
        &semaphore,
    )) {
        .success => {},
        else => |result| std.debug.panic(
            "vkCreateSemaphore for a stall failed with VkResult {d}",
            .{@backingInt(result)},
        ),
    }
    const value: u64 = 1;
    const stage: vk.PipelineStageFlags = .{ .all_commands = true };
    switch (device.wrapper.dispatch.vkQueueSubmit.?(queue, 1, &.{.{
        .p_next = &vk.TimelineSemaphoreSubmitInfo{
            .wait_semaphore_value_count = 1,
            .p_wait_semaphore_values = @ptrCast(&value),
        },
        .wait_semaphore_count = 1,
        .p_wait_semaphores = @ptrCast(&semaphore),
        .p_wait_dst_stage_mask = @ptrCast(&stage),
        .command_buffer_count = 1,
        .p_command_buffers = @ptrCast(&command_buffer),
    }}, fence)) {
        .success => {},
        else => |result| std.debug.panic(
            "vkQueueSubmit of a stall failed with VkResult {d}",
            .{@backingInt(result)},
        ),
    }
    const answer: Answer = .stalled;
    switch (linux.send(sop_fd, std.mem.asBytes(&answer), 0)) {
        .size => |size| if (size != 1) std.debug.panic("send of an answer sent {d}", .{size}),
        .errno => |e| std.debug.panic("send of a hook's answer failed, errno {d}", .{e}),
    }
    return true;
}

const linux = @import("linux");
const std = @import("std");
const vk = @import("vulkan");
