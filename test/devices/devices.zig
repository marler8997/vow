//! Picking and creating a test's device, over the test's own configured vow.
//! Each failure exits the test through deadline.fail, with cleanup.

/// A device sop listed, by its index in the list.
pub const Picked = struct {
    index: u32,
    /// It exports sync files, so sop learns when a frame is done without
    /// waiting in the driver.
    sync_files: bool,
};

pub const PickOptions = struct {
    /// Only a device that exports sync files.
    sync_files: bool = false,
};

pub fn Devices(comptime vow: type, comptime cleanup: ?*const fn () void) type {
    return struct {
        /// The best device sop lists with what options asks for: a discrete
        /// GPU, then an integrated one. Null if none has it. The list stays
        /// allocated.
        pub fn pick(gpu: *vow.Gpu, options: PickOptions) ?Picked {
            const device_count = blk: {
                var err: vow.AllocDeviceListError = undefined;
                break :blk gpu.allocDeviceList(&err, .default) catch fail("vow error: {f}", .{&err});
            };
            var best: ?struct { picked: Picked, rank: u2 } = null;
            for (0..device_count) |index| {
                const device = blk: {
                    var err: vow.ReadDeviceError = undefined;
                    break :blk gpu.readDevice(&err, .default) catch fail("vow error: {f}", .{err});
                };
                if (device.missing != .nothing) continue;
                if (options.sync_files and !device.flags.sync_files) continue;
                const rank: u2 = switch (device.type) {
                    .discrete_gpu => 3,
                    .integrated_gpu => 2,
                    else => 1,
                };
                if (best == null or rank > best.?.rank) best = .{
                    .picked = .{ .index = @intCast(index), .sync_files = device.flags.sync_files },
                    .rank = rank,
                };
            }
            return if (best) |found| found.picked else null;
        }

        /// pick, with any device.
        pub fn pickAny(gpu: *vow.Gpu) Picked {
            return pick(gpu, .{}) orelse fail("vow found no GPU it can use", .{});
        }

        /// createDevice, again after device_lost, which NVIDIA's vkCreateDevice
        /// sometimes fails with, up to 3 times. A time-out logs sop's stacks.
        pub fn create(gpu: *vow.Gpu, index: u32, timeout_ms: u32) void {
            var attempt: u8 = 1;
            while (true) : (attempt += 1) {
                var err: vow.CreateDeviceError = undefined;
                gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = timeout_ms }) catch {
                    if (err.kind == .device_lost and attempt < 3) continue;
                    if (err.kind == .timed_out) gpu.logSopStacks();
                    fail("vow error: {f}", .{&err});
                };
                return;
            }
        }

        /// pickAny, then create, then frees the list.
        pub fn pickAndCreate(gpu: *vow.Gpu, timeout_ms: u32) void {
            create(gpu, pickAny(gpu).index, timeout_ms);
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch fail("vow error: {f}", .{err});
        }

        fn fail(comptime format: []const u8, args: anytype) noreturn {
            var buffer: [deadline.max_message_size]u8 = undefined;
            deadline.fail(deadline.formatMessage(&buffer, format, args), cleanup);
        }
    };
}

const deadline = @import("deadline");
