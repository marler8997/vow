//! Finds the words on a stack that look like return addresses: each points
//! into an executable mapping, just past a call instruction. Without the
//! registers an unwind needs, or the unwind information for the code, it's
//! what can be found of a stack's frames, along with words that old frames
//! left behind. It reads memory through /proc/<pid>/mem, which reports an
//! unmapped address as EIO instead of faulting, so a process can scan its own
//! stack too.

/// The most of a stack worth reading, from the stack pointer up.
pub const max_scan_size = 256 * 1024;
/// The most return addresses worth printing from a stack.
pub const max_return_addresses = 64;

pub const Mapping = struct {
    start: u64,
    end: u64,
    readable: bool,
    executable: bool,
    /// Where the mapping starts in its file.
    offset: u64,
    /// Empty for an anonymous mapping.
    path: []const u8,
    /// The mapping's whole line.
    line: []const u8,
};

/// The lines of /proc/<pid>/maps.
pub const Mappings = struct {
    reader: linux.FdReader,

    /// Before the path, a line has about 80 bytes.
    pub const buffer_size = 128 + std.os.linux.PATH_MAX;

    pub fn init(fd: std.os.linux.fd_t, buffer: *[buffer_size]u8) Mappings {
        return .{ .reader = .init(fd, buffer) };
    }

    /// On error.ReadFailed, reader.errno says why.
    pub fn next(mappings: *Mappings) error{ReadFailed}!?Mapping {
        const line = mappings.reader.interface.takeDelimiter('\n') catch |e| switch (e) {
            error.ReadFailed => return error.ReadFailed,
            error.StreamTooLong => std.debug.panic("a line of maps is over {d} bytes", .{
                buffer_size,
            }),
        } orelse return null;
        // "start-end perms offset dev inode path", where the kernel pads the
        // inode with spaces before a path, and ends the line at the inode
        // without one
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const range = fields.next() orelse std.debug.panic("maps has '{s}'", .{line});
        const perms = fields.next() orelse std.debug.panic("maps has '{s}'", .{line});
        const offset = fields.next() orelse std.debug.panic("maps has '{s}'", .{line});
        _ = fields.next() orelse std.debug.panic("maps has '{s}'", .{line});
        _ = fields.next() orelse std.debug.panic("maps has '{s}'", .{line});
        const dash = std.mem.indexOfScalar(u8, range, '-') orelse
            std.debug.panic("maps has '{s}'", .{line});
        if (perms.len != 4) std.debug.panic("maps has '{s}'", .{line});
        return .{
            .start = std.fmt.parseInt(u64, range[0..dash], 16) catch
                std.debug.panic("maps has '{s}'", .{line}),
            .end = std.fmt.parseInt(u64, range[dash + 1 ..], 16) catch
                std.debug.panic("maps has '{s}'", .{line}),
            .readable = perms[0] == 'r',
            .executable = perms[2] == 'x',
            .offset = std.fmt.parseInt(u64, offset, 16) catch
                std.debug.panic("maps has '{s}'", .{line}),
            .path = std.mem.trimStart(u8, fields.rest(), " "),
            .line = line,
        };
    }
};

pub const Executable = struct {
    ranges: [256]Range = undefined,
    count: u16 = 0,

    const Range = struct { start: u64, end: u64 };

    /// Returns false when it's full.
    pub fn add(executable: *Executable, mapping: Mapping) bool {
        if (executable.count == executable.ranges.len) return false;
        executable.ranges[executable.count] = .{ .start = mapping.start, .end = mapping.end };
        executable.count += 1;
        return true;
    }

    pub fn contains(executable: *const Executable, address: u64) bool {
        for (executable.ranges[0..executable.count]) |range| {
            if (address >= range.start and address < range.end) return true;
        }
        return false;
    }
};

pub const ReturnAddress = struct {
    /// Where the word is, above the stack pointer.
    sp_offset: u64,
    address: u64,
};

/// The words from the stack pointer up to an end that point into an
/// executable mapping just past a call instruction, innermost first. It skips
/// the pages it can't read, such as guard pages that madvise installed in a
/// stack's own mapping.
pub const ReturnAddresses = struct {
    /// /proc/<pid>/mem.
    mem: std.os.linux.fd_t,
    executable: *const Executable,
    sp: u64,
    end: u64,
    /// Where words[0] came from.
    words_address: u64,
    /// A page's words, since a read that fails gives none of its words.
    words: [std.heap.page_size_min / 8]u64 = undefined,
    word_count: usize = 0,
    index: usize = 0,
    /// The size of the pages skipped.
    unreadable_size: u64 = 0,
    /// The errno behind the last error.ReadFailed.
    errno: std.os.linux.E = undefined,

    pub fn init(
        mem: std.os.linux.fd_t,
        executable: *const Executable,
        sp: u64,
        end: u64,
    ) ReturnAddresses {
        return .{
            .mem = mem,
            .executable = executable,
            .sp = sp,
            .end = end,
            .words_address = std.mem.alignForward(u64, sp, 8),
        };
    }

    /// error.EndOfStream means the process is gone.
    pub fn next(addresses: *ReturnAddresses) error{ ReadFailed, EndOfStream }!?ReturnAddress {
        while (true) {
            if (addresses.index == addresses.word_count) {
                const start = addresses.words_address + addresses.word_count * 8;
                if (start >= addresses.end) return null;
                const page_end = std.mem.alignBackward(u64, start, std.heap.page_size_min) +
                    std.heap.page_size_min;
                const count = (@min(page_end, addresses.end) - start) / 8;
                if (count == 0) return null;
                addresses.words_address = start;
                addresses.word_count = count;
                addresses.index = 0;
                const words = std.mem.sliceAsBytes(addresses.words[0..count]);
                addresses.read(words, start) catch |e| switch (e) {
                    error.ReadFailed => if (addresses.errno == .IO) {
                        addresses.unreadable_size += count * 8;
                        addresses.index = count;
                        continue;
                    } else return e,
                    error.EndOfStream => return e,
                };
            }
            const word = addresses.words[addresses.index];
            const word_address = addresses.words_address + addresses.index * 8;
            addresses.index += 1;
            if (word < 8 or !addresses.executable.contains(word)) continue;
            var code: [12]u8 = undefined;
            addresses.read(&code, word - 8) catch |e| switch (e) {
                // the bytes around it aren't all mapped
                error.ReadFailed => if (addresses.errno == .IO) continue else return e,
                error.EndOfStream => return e,
            };
            if (isReturnAddress(&code)) return .{
                .sp_offset = word_address - addresses.sp,
                .address = word,
            };
        }
    }

    fn read(
        addresses: *ReturnAddresses,
        buffer: []u8,
        address: u64,
    ) error{ ReadFailed, EndOfStream }!void {
        switch (linux.preadAll(addresses.mem, buffer, @intCast(address))) {
            .full => {},
            .eof => return error.EndOfStream,
            .fail => |fail| {
                addresses.errno = fail.errno;
                return error.ReadFailed;
            },
        }
    }
};

/// Whether code, the 8 bytes before an address and the 4 at it, has a call
/// instruction just before the address, and no function's entry at it. A
/// function that ends in a call to one that doesn't return, such as abort, can
/// be right before another's entry. Code built for Intel's CET or Arm's BTI
/// starts each function a pointer can reach with an instruction that a return
/// address doesn't land on, except after a call to a function like setjmp.
fn isReturnAddress(code: *const [12]u8) bool {
    switch (builtin.cpu.arch) {
        .x86_64 => {
            if (std.mem.eql(u8, code[8..12], &.{ 0xf3, 0x0f, 0x1e, 0xfa })) return false;
            // call rel32
            if (code[3] == 0xe8) return true;
            // call r/m64, FF /2, which takes 2 to 7 bytes
            for (2..8) |length| {
                const at = 8 - length;
                if (code[at] != 0xff) continue;
                const modrm = code[at + 1];
                if ((modrm >> 3) & 7 != 2) continue;
                const sib = if (at + 2 < 8) code[at + 2] else 0;
                if (callLength(modrm, sib) == length) return true;
            }
            return false;
        },
        .aarch64 => {
            // bti c, or bti jc
            const at = std.mem.readInt(u32, code[8..12], .little);
            if (at == 0xd503245f or at == 0xd50324df) return false;
            const before = std.mem.readInt(u32, code[4..8], .little);
            // bl, or blr
            return before & 0xfc000000 == 0x94000000 or before & 0xfffffc1f == 0xd63f0000;
        },
        else => @compileError("isReturnAddress needs this architecture's call instructions"),
    }
}

/// The length of an FF /2 call with this ModRM byte, and the SIB byte after
/// it when ModRM says there is one.
fn callLength(modrm: u8, sib: u8) usize {
    const mod = modrm >> 6;
    const rm = modrm & 7;
    if (mod == 3) return 2;
    var length: usize = if (rm == 4) 3 else 2;
    switch (mod) {
        0 => if (rm == 5 or (rm == 4 and sib & 7 == 5)) {
            length += 4;
        },
        1 => length += 1,
        2 => length += 4,
        else => unreachable,
    }
    return length;
}

/// Code as isReturnAddress takes it: 8 bytes before an address, then 4 at it.
fn testCode(before: []const u8, at: [4]u8) [12]u8 {
    var code: [12]u8 = @splat(0x90);
    @memcpy(code[8 - before.len .. 8], before);
    code[8..12].* = at;
    return code;
}

test Mappings {
    const fd = switch (linux.memfdCreate("maps", .{})) {
        .fd => |fd| fd,
        .errno => |e| std.debug.panic("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.memfd, fd);
    const maps =
        "7f00a0242000-7f00a0f06000 r-xp 00242000 103:03 6296331                   " ++
        "/usr/lib/libnvidia-eglcore.so.580.196.07\n" ++
        "0101e000-0109e000 r-xp 0001d000 00:01 2121871                            " ++
        "/memfd:sop (deleted)\n" ++
        "7f00a1000000-7f00a1021000 rw-p 00000000 00:00 0 \n" ++
        "7f00a1021000-7f00a1022000 ---p 00000000 00:00 0\n";
    if (linux.writeAll(fd, maps)) |incomplete| std.debug.panic("write failed, errno {d}", .{
        @backingInt(incomplete.errno),
    });
    switch (std.os.linux.errno(std.os.linux.lseek(fd, 0, std.os.linux.SEEK.SET))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("lseek failed, errno {d}", .{@backingInt(e)}),
    }
    var buffer: [Mappings.buffer_size]u8 = undefined;
    var mappings: Mappings = .init(fd, &buffer);
    const expected = [_]struct { start: u64, offset: u64, executable: bool, path: []const u8 }{
        .{ .start = 0x7f00a0242000, .offset = 0x242000, .executable = true, .path = "/usr/lib/libnvidia-eglcore.so.580.196.07" },
        .{ .start = 0x0101e000, .offset = 0x1d000, .executable = true, .path = "/memfd:sop (deleted)" },
        .{ .start = 0x7f00a1000000, .offset = 0, .executable = false, .path = "" },
        .{ .start = 0x7f00a1021000, .offset = 0, .executable = false, .path = "" },
    };
    for (expected) |e| {
        const mapping = (try mappings.next()).?;
        try std.testing.expectEqual(e.start, mapping.start);
        try std.testing.expectEqual(e.offset, mapping.offset);
        try std.testing.expectEqual(e.executable, mapping.executable);
        try std.testing.expectEqualStrings(e.path, mapping.path);
    }
    try std.testing.expectEqual(null, try mappings.next());
}

test isReturnAddress {
    switch (builtin.cpu.arch) {
        .x86_64 => {
            const mov = [4]u8{ 0x48, 0x89, 0xc7, 0x90 };
            const endbr64 = [4]u8{ 0xf3, 0x0f, 0x1e, 0xfa };
            // call rel32
            try std.testing.expect(isReturnAddress(&testCode(&.{ 0xe8, 1, 2, 3, 4 }, mov)));
            // a function's entry right after a call to abort
            try std.testing.expect(!isReturnAddress(&testCode(&.{ 0xe8, 1, 2, 3, 4 }, endbr64)));
            // call *%rax, call *0x10(%rax), call *(%rax,%rbx,8),
            // call *0x12345678(%rip), call *0x12345678(%rax,%rbx,8)
            for ([_][]const u8{
                &.{ 0xff, 0xd0 },
                &.{ 0xff, 0x50, 0x10 },
                &.{ 0xff, 0x14, 0xd8 },
                &.{ 0xff, 0x15, 0x78, 0x56, 0x34, 0x12 },
                &.{ 0xff, 0x94, 0xd8, 0x78, 0x56, 0x34, 0x12 },
            }) |call| try std.testing.expect(isReturnAddress(&testCode(call, mov)));
            // push 0x10(%rax), which is FF /6; and call *%rax, then a nop
            try std.testing.expect(!isReturnAddress(&testCode(&.{ 0xff, 0x70, 0x10 }, mov)));
            try std.testing.expect(!isReturnAddress(&testCode(&.{ 0xff, 0xd0, 0x90 }, mov)));
        },
        .aarch64 => {
            const nop = [4]u8{ 0x1f, 0x20, 0x03, 0xd5 };
            const bti_c = [4]u8{ 0x5f, 0x24, 0x03, 0xd5 };
            const bl = [4]u8{ 0x10, 0x00, 0x00, 0x94 };
            const blr_x8 = [4]u8{ 0x00, 0x01, 0x3f, 0xd6 };
            try std.testing.expect(isReturnAddress(&testCode(&bl, nop)));
            try std.testing.expect(isReturnAddress(&testCode(&blr_x8, nop)));
            try std.testing.expect(!isReturnAddress(&testCode(&bl, bti_c)));
            try std.testing.expect(!isReturnAddress(&testCode(&nop, nop)));
        },
        else => @compileError("the test needs this architecture's call instructions"),
    }
}

test ReturnAddresses {
    // code with a call, then a function's entry, then a return address after
    // another call; the scan only asks that the range be in Executable
    const call = switch (builtin.cpu.arch) {
        .x86_64 => [_]u8{ 0xe8, 1, 2, 3, 4 },
        .aarch64 => [_]u8{ 0x10, 0x00, 0x00, 0x94 },
        else => @compileError("the test needs this architecture's call instructions"),
    };
    const entry = switch (builtin.cpu.arch) {
        .x86_64 => [_]u8{ 0xf3, 0x0f, 0x1e, 0xfa },
        .aarch64 => [_]u8{ 0x5f, 0x24, 0x03, 0xd5 },
        else => unreachable,
    };
    var code: [32]u8 align(8) = @splat(0);
    @memcpy(code[8 - call.len .. 8], &call);
    @memcpy(code[8..12], &entry);
    @memcpy(code[24 - call.len .. 24], &call);
    const function_entry = @intFromPtr(&code) + 8;
    const return_address = @intFromPtr(&code) + 24;
    var executable: Executable = .{};
    try std.testing.expect(executable.add(.{
        .start = @intFromPtr(&code),
        .end = @intFromPtr(&code) + code.len,
        .readable = true,
        .executable = true,
        .offset = 0,
        .path = "",
        .line = "",
    }));
    const stack = [_]u64{ 1, function_entry, return_address, 0, return_address - 4 };
    const mem = switch (linux.open(.cwd, "/proc/self/mem", .{}, 0)) {
        .fd => |fd| fd,
        .errno => |e| std.debug.panic("open of /proc/self/mem failed, errno {d}", .{
            @backingInt(e),
        }),
    };
    defer linux.close(.ignore_flush_error, mem);
    const sp = @intFromPtr(&stack);
    var addresses: ReturnAddresses = .init(mem, &executable, sp, sp + @sizeOf(@TypeOf(stack)));
    const found = (try addresses.next()) orelse return error.TestUnexpectedResult;
    const expected: ReturnAddress = .{ .sp_offset = 16, .address = return_address };
    try std.testing.expectEqual(expected, found);
    try std.testing.expectEqual(null, try addresses.next());

    // a stack overflow's stack pointer in guard pages that madvise installed
    const page_size = std.heap.page_size_min;
    const rc = std.os.linux.mmap(
        null,
        2 * page_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| std.debug.panic("mmap failed, errno {d}", .{@backingInt(e)}),
    }
    defer switch (std.os.linux.errno(std.os.linux.munmap(@ptrFromInt(rc), 2 * page_size))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("munmap failed, errno {d}", .{@backingInt(e)}),
    };
    const words: *[2]u64 = @ptrFromInt(rc + page_size);
    words.* = .{ 0, return_address };
    const madv_guard_install = 102;
    const guard = std.os.linux.madvise(@ptrFromInt(rc), page_size, madv_guard_install);
    switch (std.os.linux.errno(guard)) {
        .SUCCESS => {},
        // before Linux 6.13
        .INVAL => return error.SkipZigTest,
        else => |e| std.debug.panic("madvise failed, errno {d}", .{@backingInt(e)}),
    }
    const guard_sp = rc + 64;
    addresses = .init(mem, &executable, guard_sp, rc + page_size + @sizeOf([2]u64));
    const past_guard = (try addresses.next()) orelse return error.TestUnexpectedResult;
    const expected_past_guard: ReturnAddress = .{
        .sp_offset = page_size - 64 + 8,
        .address = return_address,
    };
    try std.testing.expectEqual(expected_past_guard, past_guard);
    try std.testing.expectEqual(page_size - 64, addresses.unreadable_size);
    try std.testing.expectEqual(null, try addresses.next());
}

const builtin = @import("builtin");
const std = @import("std");
const linux = @import("linux");
