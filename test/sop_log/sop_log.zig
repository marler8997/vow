//! sop's stderr, a memfd that a test prints only when it fails. A test that
//! passes prints nothing, so its run step can cache.

var memfd: std.os.linux.fd_t = -1;

/// Returns the errno that memfd_create failed with, or null.
pub fn create() ?std.os.linux.E {
    switch (linux.memfdCreate("sop log", .{})) {
        .fd => |created| memfd = created,
        .errno => |e| return e,
    }
    return null;
}

/// For Options.sop_stderr, and for a test that reads the log.
pub fn fd() std.os.linux.fd_t {
    if (memfd == -1) @panic("sop_log.fd before sop_log.create");
    return memfd;
}

/// Prints the whole log, or nothing before create.
pub fn print() void {
    if (memfd == -1) return;
    var buffer: [4096]u8 = undefined;
    var offset: u63 = 0;
    while (true) {
        const size = switch (linux.preadAll(memfd, &buffer, offset)) {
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
