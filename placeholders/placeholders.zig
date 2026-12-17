//! Strings sop is built with in place of what differs between
//! systems. Gpu.init writes the system's over them in the copy it runs.

/// sop's dynamic linker, its PT_INTERP, as long as Zig allows one.
pub const interp = placeholder(
    "VOW_INTERP",
    @typeInfo(@FieldType(std.Target.DynamicLinker, "buffer")).array.len,
);
/// sop's two DT_NEEDED entries, which name the libraries that provide dlopen
/// and pthread_key_create. glibc before 2.34 has these functions in
/// libdl.so.2 and libpthread.so.0, so on glibc Gpu.init writes those names.
/// On any other libc, Gpu.init writes libc's name in both. Each placeholder
/// is as long as a file name can be.
pub const libdl = placeholder("VOW_LIBDL", std.os.linux.NAME_MAX);
pub const libpthread = placeholder("VOW_LIBPTHREAD", std.os.linux.NAME_MAX);

fn placeholder(comptime name: []const u8, comptime size: usize) *const [size:0]u8 {
    var string: [size:0]u8 = @splat('#');
    @memcpy(string[0..name.len], name);
    const final = string;
    return &final;
}

const std = @import("std");
