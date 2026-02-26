//! Checks of the stack sop prints into its log when vow kills it stuck.
//! Each failure exits the test through deadline.fail, with cleanup.

pub fn SopStack(comptime cleanup: ?*const fn () void) type {
    return struct {
        /// The log's size, from before the call whose stack check comes
        /// later.
        pub fn logSize() u63 {
            return switch (linux.fileSize(sop_log.fd())) {
                .size => |size| @intCast(size),
                .errno => |e| fail("statx of sop's log failed, errno {d}", .{@backingInt(e)}),
            };
        }

        /// That the stack sop printed into its log past start is whole, and
        /// unless sop is stripped, shows sop calling function.
        pub fn check(
            start: u63,
            function: []const u8,
            inlined_caller: ?[]const u8,
            strip_sop: bool,
        ) void {
            const header = "exiting, since vow is killing sop stuck here:\n";
            var buffer: [64 * 1024]u8 = undefined;
            const log = switch (linux.preadAll(sop_log.fd(), &buffer, start)) {
                .full => fail("sop's log is over {d} bytes", .{buffer.len}),
                .eof => |size| buffer[0..size],
                .fail => |failure| fail("read of sop's log failed, errno {d}", .{
                    @backingInt(failure.errno),
                }),
            };
            const index = std.mem.indexOf(u8, log, header) orelse
                fail("sop's log has no stack after Gpu.deinit", .{});
            const stack = log[index + header.len ..];
            if (std.mem.indexOf(u8, stack, header) != null) {
                fail("sop printed its stack more than once", .{});
            }
            if (!hasReturnAddressInSop(stack)) {
                fail("sop's scan of its stack found no return address in its code", .{});
            }
            const sources_header = "the words in sop's code, with their source:\n";
            if (strip_sop) {
                if (std.mem.indexOf(u8, stack, "stack tracing is disabled") == null) {
                    fail("stripped sop didn't say it can't unwind", .{});
                }
                if (std.mem.indexOf(u8, stack, sources_header) != null) {
                    fail("stripped sop printed source for the words in its code", .{});
                }
                return;
            }
            const sources_start = std.mem.indexOf(u8, stack, sources_header) orelse
                fail("sop printed no source for the words in its code", .{});
            if (!showsSopCalling(stack[0..sources_start], function, inlined_caller)) {
                fail("sop's unwound stack doesn't show sop calling {s}", .{function});
            }
            if (!showsSopCalling(stack[sources_start..], function, inlined_caller)) {
                fail("the source of the words in sop's code doesn't show sop calling {s}", .{
                    function,
                });
            }
        }

        /// Whether log, as printed by stackscan's users, has a return address
        /// in sop's code, which runs from a memfd named sop.
        fn hasReturnAddressInSop(log: []const u8) bool {
            const sop_mapping: struct { start: u64, end: u64 } = blk: {
                var lines = std.mem.splitScalar(u8, log, '\n');
                while (lines.next()) |line| {
                    if (!std.mem.endsWith(u8, line, "/memfd:sop (deleted)")) continue;
                    const trimmed = std.mem.trimStart(u8, line, " ");
                    const dash = std.mem.indexOfScalar(u8, trimmed, '-').?;
                    const space = std.mem.indexOfScalar(u8, trimmed, ' ').?;
                    break :blk .{
                        .start = std.fmt.parseInt(u64, trimmed[0..dash], 16) catch unreachable,
                        .end = std.fmt.parseInt(u64, trimmed[dash + 1 .. space], 16) catch
                            unreachable,
                    };
                }
                return false;
            };
            var lines = std.mem.splitScalar(u8, log, '\n');
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, "  sp+0x")) continue;
                const colon = std.mem.indexOf(u8, line, ": 0x").?;
                const address = std.fmt.parseInt(u64, line[colon + 4 ..], 16) catch unreachable;
                if (address >= sop_mapping.start and address < sop_mapping.end) return true;
            }
            return false;
        }

        /// Whether trace, as std.debug prints a stack trace, has a frame in
        /// sop's code that calls function: sop.zig's, or the Vulkan bindings'
        /// that sop calls through.
        fn showsSopCalling(
            trace: []const u8,
            function: []const u8,
            inlined_caller: ?[]const u8,
        ) bool {
            var lines = std.mem.splitScalar(u8, trace, '\n');
            while (lines.next()) |line| {
                if (std.mem.indexOf(u8, line, "/sop/sop.zig:") == null and
                    std.mem.indexOf(u8, line, "/vk.zig:") == null) continue;
                // path:line:column: address in name (file)
                var fields = std.mem.splitScalar(u8, line, ':');
                const path = fields.next().?;
                const number = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch
                    continue;
                if (sourceCalls(path, number, function)) return true;
                if (inlined_caller) |caller| if (sourceCalls(path, number, caller)) return true;
            }
            return false;
        }

        /// Whether the line of path, or one of the two after it, names
        /// function. A call's return address can map to an earlier line of
        /// its statement, or to the declaration of one of its arguments just
        /// before it.
        fn sourceCalls(path: []const u8, line_number: u32, function: []const u8) bool {
            var path_buffer: [4096]u8 = undefined;
            const path_z = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{path}, 0) catch
                fail("the trace has a path over {d} bytes", .{path_buffer.len});
            const fd = switch (linux.open(.cwd, path_z, .{}, 0)) {
                .fd => |fd| fd,
                .errno => |e| fail("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
            };
            defer linux.close(.flush_unreachable, fd);
            const window_lines = 3;
            var window: [1024]u8 = undefined;
            var window_size: usize = 0;
            var line: u32 = 1;
            var buffer: [65536]u8 = undefined;
            var offset: u63 = 0;
            while (line < line_number + window_lines) {
                const size = switch (linux.preadAll(fd, &buffer, offset)) {
                    .full => buffer.len,
                    .eof => |size| size,
                    .fail => |failure| fail("read of {s} failed, errno {d}", .{
                        path,
                        @backingInt(failure.errno),
                    }),
                };
                for (buffer[0..size]) |byte| {
                    if (line >= line_number and line < line_number + window_lines) {
                        if (window_size == window.len) fail("{s}:{d} is too long", .{ path, line });
                        window[window_size] = byte;
                        window_size += 1;
                    }
                    if (byte == '\n') line += 1;
                }
                if (size < buffer.len) break;
                offset += buffer.len;
            }
            if (line < line_number) fail("{s} has no line {d}", .{ path, line_number });
            return std.mem.indexOf(u8, window[0..window_size], function) != null;
        }

        fn fail(comptime format: []const u8, args: anytype) noreturn {
            var buffer: [deadline.max_message_size]u8 = undefined;
            deadline.fail(deadline.formatMessage(&buffer, format, args), cleanup);
        }
    };
}

const std = @import("std");
const deadline = @import("deadline");
const linux = @import("linux");
const sop_log = @import("sop_log");
