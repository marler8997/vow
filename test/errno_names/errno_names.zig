//! Checks whether a binary has std.os.linux.E's tag names, which a print of
//! an errno's name compiles in.  sop prints errno numbers, and leaves the
//! names out of its binary.

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.skip();
    const expect = args.next() orelse errExit("missing 'present' or 'absent'", .{});
    const path = args.next() orelse errExit("missing the binary's path", .{});
    const expect_present = if (std.mem.eql(u8, expect, "present"))
        true
    else if (std.mem.eql(u8, expect, "absent"))
        false
    else
        errExit("expected 'present' or 'absent', got '{s}'", .{expect});

    const fd = switch (linux.open(.cwd, path, .{ .ACCMODE = .RDONLY }, 0)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open {s} failed, errno {d}", .{ path, e }),
    };
    defer linux.close(.ignore_flush_error, fd);
    const size = switch (linux.fileSize(fd)) {
        .size => |size| size,
        .errno => |e| errExit("statx {s} failed, errno {d}", .{ path, e }),
    };
    const binary = switch (linux.mmap(.private_read, fd, @intCast(size))) {
        .mapped => |mapped| mapped,
        .errno => |e| errExit("mmap {s} failed, errno {d}", .{ path, e }),
    };
    defer linux.munmap(binary);

    // long names, each between NUL bytes, so no other string matches one
    var found: ?[]const u8 = null;
    inline for (comptime std.meta.fieldNames(std.os.linux.E)) |name| {
        if (name.len >= 8 and found == null) {
            if (std.mem.indexOf(u8, binary, "\x00" ++ name ++ "\x00") != null) found = name;
        }
    }
    if (expect_present and found == null) errExit(
        "{s} has none of std.os.linux.E's names",
        .{path},
    );
    if (!expect_present) if (found) |name| errExit(
        "{s} has std.os.linux.E's name {s}: print errno numbers, not names",
        .{ path, name },
    );
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const linux = @import("linux");
