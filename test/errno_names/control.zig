//! Prints an errno's name, so errno_names can show that it finds the names
//! in a binary that has them.

pub fn main(init: std.process.Init.Minimal) void {
    const errno: u16 = @intCast(init.args.vector.len);
    const name = std.enums.tagName(std.os.linux.E, @fromBackingInt(errno)) orelse "unnamed";
    std.debug.print("{s}\n", .{name});
}

const std = @import("std");
