//! Writes a Zig file with sop's ELF machine and the offsets of its
//! placeholders. The app replaces each placeholder with the system's string.
//! sop_layout fails if sop names any library besides its placeholders.

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.skip();
    const sop_path = args.next() orelse errExit("missing sop's path", .{});
    const out_path = args.next() orelse errExit("missing the output path", .{});

    const fd = switch (linux.open(.cwd, sop_path, .{ .ACCMODE = .RDONLY }, 0)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open {s} failed, errno {d}", .{ sop_path, e }),
    };
    defer linux.close(.ignore_flush_error, fd);
    const size = switch (linux.fileSize(fd)) {
        .size => |size| size,
        .errno => |e| errExit("statx {s} failed, errno {d}", .{ sop_path, e }),
    };
    const elf = switch (linux.mmap(.private_read, fd, @intCast(size))) {
        .mapped => |mapped| mapped,
        .errno => |e| errExit("mmap {s} failed, errno {d}", .{ sop_path, e }),
    };
    defer linux.munmap(elf);

    const Ehdr = std.elf.Elf64.Ehdr;
    const Phdr = std.elf.Elf64.Phdr;
    if (elf.len < @sizeOf(Ehdr) or !std.mem.eql(u8, elf[0..4], std.elf.MAGIC)) {
        errExit("sop isn't an ELF", .{});
    }
    const ehdr = std.mem.bytesAsValue(Ehdr, elf[0..@sizeOf(Ehdr)]);
    if (ehdr.ident.class != .@"64" or ehdr.phentsize != @sizeOf(Phdr)) {
        errExit("sop isn't a 64-bit ELF", .{});
    }
    const phdrs = std.mem.bytesAsSlice(
        Phdr,
        range(elf, ehdr.phoff, @as(u64, ehdr.phnum) * @sizeOf(Phdr)),
    );

    var interp_offset: ?u64 = null;
    var dynamic: []align(1) const std.elf.Elf64_Dyn = &.{};
    for (phdrs) |*phdr| switch (phdr.type) {
        .INTERP => {
            const interp = std.mem.sliceTo(range(elf, phdr.offset, phdr.filesz), 0);
            if (!std.mem.eql(u8, interp, placeholders.interp)) {
                errExit("sop has dynamic linker {s}", .{interp});
            }
            interp_offset = phdr.offset;
        },
        .DYNAMIC => dynamic = std.mem.bytesAsSlice(
            std.elf.Elf64_Dyn,
            range(elf, phdr.offset, phdr.filesz - phdr.filesz % @sizeOf(std.elf.Elf64_Dyn)),
        ),
        else => {},
    };

    const strtab_addr = for (dynamic) |*dyn| {
        if (dyn.d_tag == std.elf.DT_STRTAB) break dyn.d_val;
    } else errExit("sop has no DT_STRTAB", .{});
    const strtab_offset = for (phdrs) |*phdr| {
        if (phdr.type == .LOAD and strtab_addr >= phdr.vaddr and
            strtab_addr < phdr.vaddr + phdr.filesz)
        {
            break phdr.offset + (strtab_addr - phdr.vaddr);
        }
    } else errExit("sop has its DT_STRTAB outside its segments", .{});
    const needed_names = [_][]const u8{ placeholders.libdl, placeholders.libpthread };
    var needed_offsets: [needed_names.len]?u64 = @splat(null);
    for (dynamic) |*dyn| {
        if (dyn.d_tag != std.elf.DT_NEEDED) continue;
        const offset = strtab_offset + dyn.d_val;
        if (offset >= elf.len) errExit("sop has a DT_NEEDED past its end", .{});
        const name = std.mem.sliceTo(elf[@intCast(offset)..], 0);
        for (needed_names, &needed_offsets) |needed, *needed_offset| {
            if (std.mem.eql(u8, name, needed)) {
                needed_offset.* = offset;
                break;
            }
        } else errExit("sop needs {s}", .{name});
    }
    for (needed_names, needed_offsets) |name, offset| {
        if (offset == null) errExit("sop has no DT_NEEDED {s}", .{name});
    }

    var buffer: [256]u8 = undefined;
    const zig = std.fmt.bufPrint(
        &buffer,
        "pub const machine = {d};\n" ++
            "pub const interp_offset = {d};\n" ++
            "pub const libdl_offset = {d};\n" ++
            "pub const libpthread_offset = {d};\n",
        .{
            @backingInt(ehdr.machine),
            interp_offset orelse errExit("sop has no PT_INTERP", .{}),
            needed_offsets[0].?,
            needed_offsets[1].?,
        },
    ) catch unreachable;
    const out = switch (linux.open(
        .cwd,
        out_path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
        0o644,
    )) {
        .fd => |out| out,
        .errno => |e| errExit("open {s} failed, errno {d}", .{ out_path, e }),
    };
    if (linux.writeAll(out, zig)) |incomplete| {
        errExit("write {s} failed, errno {d}", .{ out_path, incomplete.errno });
    }
    const close_errno = linux.close(.{}, out);
    if (close_errno != .SUCCESS) {
        errExit("close {s} failed, errno {d}", .{ out_path, close_errno });
    }
}

/// The size bytes of elf at offset.
fn range(elf: []const u8, offset: u64, size: u64) []const u8 {
    if (offset > elf.len or size > elf.len - offset) errExit("sop is truncated", .{});
    return elf[@intCast(offset)..][0..@intCast(size)];
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const linux = @import("linux");
const placeholders = @import("placeholders");
