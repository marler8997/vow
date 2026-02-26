//! vow's log, which a test keeps to check what vow logged, instead of
//! printing it. The test sets its std_options.logFn to logFn.

/// Whether logFn keeps vow's lines. A test that checks only one call's turns
/// it on around that call.
pub var capturing = true;
/// Whether logFn prints vow's lines too.
pub var printing = false;
var buffer: [64 * 1024]u8 = undefined;
var size: usize = 0;

/// The lines kept so far. Where one call's start is the size before it.
pub fn text() []const u8 {
    return buffer[0..size];
}

pub fn clear() void {
    size = 0;
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (scope != .vow) return std.log.defaultLog(level, scope, format, args);
    if (capturing) {
        const line = std.fmt.bufPrint(buffer[size..], format ++ "\n", args) catch
            std.debug.panic("vow's log is over {d} bytes", .{buffer.len});
        size += line.len;
    }
    if (printing) std.log.defaultLog(level, scope, format, args);
}

const std = @import("std");
