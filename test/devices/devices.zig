//! Picking and creating a test's device, over the test's own configured vow.
//! Each failure exits the test through deadline.fail, with cleanup, except a
//! known driver fault, which the test gets past by starting its case over
//! with a new sop.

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

/// NVIDIA's vkCreateDevice sometimes fails with device_lost, which a create
/// in the same sop gets past.
const max_creates = 3;

/// The known driver faults the test has started a case over after.
var known_faults: u8 = 0;
/// knownDriverFault's, outside the stack.
var log_buffer: [1024 * 1024]u8 = undefined;

pub fn Devices(comptime vow: type, comptime cleanup: ?*const fn () void) type {
    return struct {
        /// The best device sop lists with what options asks for: the display
        /// server's GPU, which dma-bufs need, then a discrete GPU, then an
        /// integrated one. Null if none has it. The list stays allocated.
        pub fn pick(gpu: *vow.Gpu, options: PickOptions) ?Picked {
            const device_count = blk: {
                var err: vow.AllocDeviceListError = undefined;
                break :blk gpu.allocDeviceList(&err, .default) catch fail("vow error: {f}", .{&err});
            };
            var best: ?struct { picked: Picked, rank: u3 } = null;
            for (0..device_count) |index| {
                const device = blk: {
                    var err: vow.ReadDeviceError = undefined;
                    break :blk gpu.readDevice(&err, .default) catch fail("vow error: {f}", .{err});
                };
                if (device.missing != .nothing) continue;
                if (options.sync_files and !device.flags.sync_files) continue;
                const type_rank: u3 = switch (device.type) {
                    .discrete_gpu => 3,
                    .integrated_gpu => 2,
                    else => 1,
                };
                const rank = if (device.flags.display) 4 + type_rank else type_rank;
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

        /// createDevice, again after device_lost, up to max_creates times. A
        /// time-out logs sop's stacks. After a known driver fault, it deinits
        /// the Gpu and returns error.KnownDriverFault, for the caller to start
        /// its case over with a new sop.
        pub fn create(gpu: *vow.Gpu, index: u32, timeout_ms: u32) error{KnownDriverFault}!void {
            var attempt: u8 = 1;
            while (true) : (attempt += 1) {
                const log_start = sopLogSize();
                var err: vow.CreateDeviceError = undefined;
                const timeout: vow.Timeout = .{ .millis = timeout_ms };
                gpu.createDevice(&err, index, &.{}, .{}, timeout) catch switch (err.kind) {
                    .device_lost => {
                        if (attempt == max_creates) fail(
                            "createDevice lost the device {d} times in a row: {f}",
                            .{ attempt, &err },
                        );
                        continue;
                    },
                    .timed_out => {
                        gpu.logSopStacks();
                        knownDriverFault("createDevice", &err.message, log_start);
                        gpu.deinit(.default);
                        return error.KnownDriverFault;
                    },
                    .sop_exited => {
                        knownDriverFault("createDevice", &err.message, log_start);
                        gpu.deinit(.default);
                        return error.KnownDriverFault;
                    },
                    else => fail("createDevice failed: {f}", .{&err}),
                };
                return;
            }
        }

        /// pickAny, then create, then frees the list.
        pub fn pickAndCreate(gpu: *vow.Gpu, timeout_ms: u32) error{KnownDriverFault}!void {
            try create(gpu, pickAny(gpu).index, timeout_ms);
            var err: vow.DeallocDeviceListError = undefined;
            gpu.deallocDeviceList(&err, .default) catch fail("vow error: {f}", .{err});
        }

        /// Fails the test, naming call, unless message is a known driver
        /// fault (driver_faults) in sop's log since log_start, or once the
        /// test has started cases over driver_faults.max_known_faults
        /// times. Otherwise it prints that log, which has the fault's
        /// report, for the caller to start its case over with a new sop.
        pub fn knownDriverFault(
            call: []const u8,
            message: *const proto.ErrorMessage,
            log_start: u63,
        ) void {
            const log = switch (linux.preadAll(sop_log.fd(), &log_buffer, log_start)) {
                .full => fail("sop's log since {s} is over {d} bytes", .{ call, log_buffer.len }),
                .eof => |size| log_buffer[0..size],
                .fail => |e| fail("read of sop's log failed, errno {d}", .{@backingInt(e.errno)}),
            };
            const fault = driver_faults.match(message, log) orelse
                fail("{s} failed: {f}", .{ call, message });
            known_faults += 1;
            if (known_faults == driver_faults.max_known_faults) fail(
                "{s} failed: sop hit {f}, the test's limit of {d} known driver faults",
                .{ call, fault, known_faults },
            );
            std.debug.print("{s}", .{log});
            std.log.info("{s} failed: sop hit {f}, so the case starts over with a new sop", .{
                call,
                fault,
            });
            // A known hang alone can take most of the test's time. The limit
            // on known faults bounds the restarts.
            deadline.rearm();
        }

        /// Where sop's next output goes in its log.
        pub fn sopLogSize() u63 {
            return switch (linux.fileSize(sop_log.fd())) {
                .size => |size| @intCast(size),
                .errno => |e| fail("statx of sop's log failed, errno {d}", .{@backingInt(e)}),
            };
        }

        fn fail(comptime format: []const u8, args: anytype) noreturn {
            var buffer: [deadline.max_message_size]u8 = undefined;
            deadline.fail(deadline.formatMessage(&buffer, format, args), cleanup);
        }
    };
}

const std = @import("std");
const deadline = @import("deadline");
const driver_faults = @import("driver_faults");
const linux = @import("linux");
const proto = @import("proto");
const sop_log = @import("sop_log");
