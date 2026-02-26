//! The driver faults that a test starts a new sop after, instead of failing:
//! NVIDIA 580.196.07's, on a GTX 1650. A crash matches only if each line of
//! sop's report matches, so the test still fails on a crash at another
//! address, on sop's main thread, in another library or driver version, at
//! another instruction, called from another library, or with no report.

/// A test fails at this many known faults, since one that keeps happening
/// would start a case over forever.
pub const max_known_faults = 3;

pub const Fault = union(enum) {
    crash: *const Crash,
    /// sop stuck in the driver past the call's timeout, at hang_step.
    hang,

    pub fn format(fault: Fault, w: *std.Io.Writer) error{WriteFailed}!void {
        switch (fault) {
            .crash => |crash| {
                try w.writeAll("the known driver crash, a segfault ");
                if (crash.address) |address| {
                    try w.print("at address 0x{x}", .{address});
                } else {
                    try w.writeAll("at any address");
                }
                try w.print(" on a driver thread at {s}", .{crash.pc_at});
                if (crash.caller) |caller| try w.print(", called from {s}", .{caller});
            },
            .hang => try w.print("the known driver hang at the driver step {t}", .{hang_step}),
        }
    }
};

pub const Crash = struct {
    /// The segfault's address, from the first line of sop's crash report, or
    /// null for a crash whose address varies.
    address: ?u64,
    /// The end of the report's pc line: the library's file name, which
    /// includes the driver's version, and the instruction's offset in it.
    pc_at: []const u8,
    /// The end of the path of the library that called the faulting function,
    /// from the stack trace's second frame, or null for a crash listed from a
    /// build without stack traces.
    caller: ?[]const u8,
};

pub const crashes = [_]Crash{
    // From 12-09 to 12-12, in test/create and test/cycle: a thread that the
    // driver made in vkCreateDevice reads through a null pointer.
    .{
        .address = 0x38,
        .pc_at = "/libnvidia-eglcore.so.580.196.07+0xc18f36",
        .caller = null,
    },
    // From 12-11 to 12-15, in test/cycle and the fuzz: a thread that the
    // driver made calls pthread_cond_broadcast on a bad pointer.
    .{
        .address = null,
        .pc_at = "/libc.so.6+0x9a946",
        .caller = "/libnvidia-eglcore.so.580.196.07",
    },
};

/// Where the driver hangs now and then, in a process's first GPU work.
const hang_step: proto.DriverStep = .vkCreateDevice;

/// The known fault behind message, an error a call returned, or null. log is
/// what sop wrote since it started.
pub fn match(message: *const proto.ErrorMessage, log: []const u8) ?Fault {
    switch (message.*) {
        .sop_exited => |*exit| {
            const signal = switch (exit.*) {
                .signal, .signal_core_dumped => |signal| signal,
                .code, .not_exited_ms => return null,
            };
            // sop's crash handler aborts once it has printed its report.
            if (signal != @backingInt(std.os.linux.SIG.ABRT)) return null;
            return .{ .crash = crashIn(log) orelse return null };
        },
        .timed_out => |*timed_out| return if (timed_out.driver_step == hang_step) .hang else null,
        else => return null,
    }
}

/// The known crash whose report is in log, or null.
fn crashIn(log: []const u8) ?*const Crash {
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        const address = segfaultAddress(line) orelse continue;
        var rest = lines;
        const thread = rest.next() orelse return null;
        const pc = rest.next() orelse return null;
        // the stack trace's first frame is the pc's
        _ = rest.next();
        const caller = rest.next();
        for (&crashes) |*crash| {
            if (crash.address) |expected| if (address != expected) continue;
            if (crash.caller) |expected| {
                const frame = caller orelse continue;
                if (!isFrameIn(frame, expected)) continue;
            }
            if (isDriverThread(thread) and isPcAt(pc, crash.pc_at)) return crash;
        }
    }
    return null;
}

/// The address of line, the report's "Segmentation fault at address
/// 0x<address>", or null for another line.
fn segfaultAddress(line: []const u8) ?u64 {
    const address = std.mem.cutPrefix(u8, line, "Segmentation fault at address 0x") orelse return null;
    return std.fmt.parseInt(u64, address, 16) catch null;
}

/// Whether line is a stack trace frame "<source>: 0x<pc> in <name> (<path>)"
/// whose path ends with in.
fn isFrameIn(line: []const u8, in: []const u8) bool {
    const library = std.mem.cutSuffix(u8, line, ")") orelse return false;
    if (std.mem.indexOf(u8, line, ": 0x") == null) return false;
    return std.mem.endsWith(u8, library, in);
}

/// Whether line is the report's "on driver thread <tid>".
fn isDriverThread(line: []const u8) bool {
    const tid = std.mem.cutPrefix(u8, line, "on driver thread ") orelse return false;
    _ = std.fmt.parseInt(std.os.linux.pid_t, tid, 10) catch return false;
    return true;
}

/// Whether line is the report's "pc 0x<pc> is at <path>+0x<offset>", ending
/// with at.
fn isPcAt(line: []const u8, at: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, line, "pc 0x") orelse return false;
    const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return false;
    _ = std.fmt.parseInt(u64, rest[0..space], 16) catch return false;
    const path = std.mem.cutPrefix(u8, rest[space..], " is at ") orelse return false;
    return std.mem.endsWith(u8, path, at);
}

const abort: proto.ErrorMessage = .{ .sop_exited = .{ .signal = 6 } };
const report =
    "info(sop): using NVIDIA GeForce GTX 1650\n" ++
    "Segmentation fault at address 0x38\n" ++
    "on driver thread 1234\n" ++
    "pc 0x7be630c18f36 is at /usr/lib/x86_64-linux-gnu/libnvidia-eglcore.so.580.196.07+0xc18f36\n" ++
    "Cannot print stack trace: stack tracing is disabled\n";

const libc_report =
    "info(sop): using NVIDIA GeForce GTX 1650\n" ++
    "Segmentation fault at address 0x291ef\n" ++
    "on driver thread 3849498\n" ++
    "pc 0x7355aa29a946 is at /usr/lib/x86_64-linux-gnu/libc.so.6+0x9a946\n" ++
    libc_stack;
const libc_stack =
    "???:?:?: 0x7355aa29a946 in ??? (/lib/x86_64-linux-gnu/libc.so.6)\n" ++
    "???:?:?: 0x735590a0f5a9 in ??? (/lib/x86_64-linux-gnu/libnvidia-eglcore.so.580.196.07)\n" ++
    "???:?:?: 0x735590c168c4 in ??? (/lib/x86_64-linux-gnu/libnvidia-eglcore.so.580.196.07)\n";

test "match takes the known crash's report" {
    try std.testing.expectEqual(Fault{ .crash = &crashes[0] }, match(&abort, report).?);
    const core_dumped: proto.ErrorMessage = .{ .sop_exited = .{ .signal_core_dumped = 6 } };
    try std.testing.expectEqual(Fault{ .crash = &crashes[0] }, match(&core_dumped, report).?);
    try std.testing.expectEqual(Fault{ .crash = &crashes[1] }, match(&abort, libc_report).?);
    var buffer: [libc_report.len]u8 = undefined;
    const other_address = try replace(&buffer, libc_report, "0x291ef", "0x8484");
    try std.testing.expectEqual(Fault{ .crash = &crashes[1] }, match(&abort, other_address).?);
}

fn replace(buffer: []u8, text: []const u8, from: []const u8, to: []const u8) error{NoSpaceLeft}![]u8 {
    const index = std.mem.indexOf(u8, text, from).?;
    return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ text[0..index], to, text[index + from.len ..] });
}

test "match refuses a report that differs in any line" {
    const Change = struct { from: []const u8, to: []const u8 };
    for ([_]Change{
        .{ .from = "Segmentation fault", .to = "Bus error" },
        .{ .from = "address 0x38", .to = "address 0x1286c" },
        .{ .from = "on driver thread 1234", .to = "on sop's main thread" },
        .{ .from = "on driver thread 1234\n", .to = "" },
        .{ .from = "so.580.196.07", .to = "so.580.200.01" },
        .{ .from = "libnvidia-eglcore", .to = "libc" },
        .{ .from = "+0xc18f36", .to = "+0xc18f37" },
        .{ .from = "is at /usr", .to = "is 0x10 into an anonymous mapping\n/usr" },
    }) |change| {
        var buffer: [report.len + 64]u8 = undefined;
        const changed = try replace(&buffer, report, change.from, change.to);
        try std.testing.expectEqual(null, match(&abort, changed));
    }
    try std.testing.expectEqual(null, match(&abort, "info(sop): using NVIDIA GeForce GTX 1650\n"));
    for ([_]Change{
        .{ .from = "on driver thread 3849498", .to = "on sop's main thread" },
        .{ .from = "+0x9a946", .to = "+0x9a947" },
        .{ .from = "0x735590a0f5a9 in ??? (/lib/x86_64-linux-gnu/libnvidia-eglcore", .to = "0x735590a0f5a9 in ??? (/lib/x86_64-linux-gnu/libnvidia-glcore" },
        .{ .from = libc_stack, .to = "Cannot print stack trace: stack tracing is disabled\n" },
    }) |change| {
        var buffer: [libc_report.len + 64]u8 = undefined;
        const changed = try replace(&buffer, libc_report, change.from, change.to);
        try std.testing.expectEqual(null, match(&abort, changed));
    }
}

test "match refuses an exit other than the crash handler's abort" {
    for ([_]proto.SopExit{
        .{ .code = 1 },
        .{ .signal = 11 },
        .{ .signal = 9 },
        .{ .not_exited_ms = 2000 },
    }) |exit| {
        const message: proto.ErrorMessage = .{ .sop_exited = exit };
        try std.testing.expectEqual(null, match(&message, report));
    }
}

test "match takes the hang only at its step" {
    const hang: proto.ErrorMessage = .{ .timed_out = .{ .ms = 60_000, .driver_step = .vkCreateDevice } };
    try std.testing.expectEqual(Fault.hang, match(&hang, "").?);
    const other: proto.ErrorMessage = .{ .timed_out = .{ .ms = 60_000, .driver_step = .await_gpu } };
    try std.testing.expectEqual(null, match(&other, ""));
}

const std = @import("std");
const proto = @import("proto");
