//! sop's stderr, a memfd that a test prints only when it fails. A test that
//! passes prints nothing, so its run step can cache.

var memfd: std.os.linux.fd_t = -1;
/// How much of the log print printed.
var printed: u63 = 0;
/// Where the part print prints starts, past what skipTo skipped.
var print_start: u63 = 0;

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

/// Has print print only what sop writes past offset.
pub fn skipTo(offset: u63) void {
    printed = offset;
    print_start = offset;
}

/// Prints the log past what it printed before, or nothing before create.
pub fn print() void {
    if (memfd == -1) return;
    var buffer: [4096]u8 = undefined;
    while (true) {
        const size = read(&buffer, printed) orelse return;
        std.debug.print("{s}", .{buffer[0..size]});
        printed += @intCast(size);
        if (size < buffer.len) break;
    }
}

/// Repeats the test layer's errors in what print printed, for a test to call
/// last on a failure, since each exited sop and the stacks and logs printed
/// after it can be thousands of lines.
pub fn printLayerExits() void {
    if (memfd == -1) return;
    var buffer: [4096]u8 = undefined;
    var heading_printed = false;
    var offset = print_start;
    // a chunk repeats the last bytes of the one before, so a prefix split
    // across two is found in the second
    const keep = layer_prefix.len;
    while (offset < printed) {
        const size = read(buffer[0..@min(buffer.len, printed - offset)], offset) orelse return;
        const chunk = buffer[0..size];
        var index: usize = 0;
        while (std.mem.indexOfPos(u8, chunk, index, layer_prefix)) |found| {
            index = found + 1;
            // print starts at a line's start; a later chunk's first bytes
            // are the previous chunk's, which found any line there
            const line_start = if (found == 0) offset == print_start else chunk[found - 1] == '\n';
            if (!line_start) continue;
            if (!heading_printed) {
                std.debug.print("the test layer exited sop:\n", .{});
                heading_printed = true;
            }
            var line: [layer_line_size_max]u8 = undefined;
            const line_size = read(&line, offset + @as(u63, @intCast(found))) orelse return;
            const end = std.mem.indexOfScalar(u8, line[0..line_size], '\n') orelse line_size;
            std.debug.print("  {s}\n", .{line[0..end]});
        }
        if (offset + size == printed) break;
        offset += @intCast(size - keep);
    }
}

/// How the test layer's errors start.
const layer_prefix = "vow test layer: ";
/// Of a test layer error, which it formats in 512 bytes.
const layer_line_size_max = 512;

fn read(buffer: []u8, offset: u63) ?usize {
    return switch (linux.preadAll(memfd, buffer, offset)) {
        .full => buffer.len,
        .eof => |size| size,
        .fail => |fail| {
            std.log.err("read of sop's log failed, errno {d}", .{@backingInt(fail.errno)});
            return null;
        },
    };
}

const std = @import("std");
const linux = @import("linux");
