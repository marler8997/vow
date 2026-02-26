//! Strings sop is built with in place of what differs between
//! systems. Gpu.init writes the system's over them in the copy it runs.

/// sop's dynamic linker, its PT_INTERP, as long as Zig allows one.
pub const interp = placeholder(
    "VOW_INTERP",
    @typeInfo(@FieldType(std.Target.DynamicLinker, "buffer")).array.len,
);
/// The soname of the libc sop gets dlopen from, its DT_NEEDED, as long as
/// a file name can be.
pub const libc = placeholder("VOW_LIBC", std.os.linux.NAME_MAX);

fn placeholder(comptime name: []const u8, comptime size: usize) *const [size:0]u8 {
    var string: [size:0]u8 = @splat('#');
    @memcpy(string[0..name.len], name);
    const final = string;
    return &final;
}

const std = @import("std");
