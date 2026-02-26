//! Checks that every global symbol a static library defines starts with
//! vow_.  An app links libvow.a with its own libc.  A libc function that
//! libvow.a defined, such as compiler_rt's memcpy, would replace the app's.

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.skip();
    const path = args.next() orelse errExit("missing the library's path", .{});
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});

    const fd = switch (linux.open(.cwd, path, .{ .ACCMODE = .RDONLY }, 0)) {
        .fd => |fd| fd,
        .errno => |e| errExit("open {s} failed, errno {d}", .{ path, e }),
    };
    defer linux.close(.ignore_flush_error, fd);
    const size = switch (linux.fileSize(fd)) {
        .size => |size| size,
        .errno => |e| errExit("statx {s} failed, errno {d}", .{ path, e }),
    };
    const archive = switch (linux.mmap(.private_read, fd, @intCast(size))) {
        .mapped => |mapped| mapped,
        .errno => |e| errExit("mmap {s} failed, errno {d}", .{ path, e }),
    };
    defer linux.munmap(archive);

    const magic = "!<arch>\n";
    if (!std.mem.startsWith(u8, archive, magic)) errExit("{s} isn't an archive", .{path});
    var offset: usize = magic.len;
    var long_names: []const u8 = "";
    var objects: usize = 0;
    var foreign: usize = 0;
    while (offset < archive.len) {
        const header_size = 60;
        if (archive.len - offset < header_size) errExit("{s} ends in a member's header", .{path});
        const header = archive[offset..][0..header_size];
        const member_size = std.fmt.parseInt(usize, std.mem.trimEnd(u8, header[48..58], " "), 10) catch
            errExit("{s} has a member of size '{s}'", .{ path, header[48..58] });
        const start = offset + header_size;
        if (archive.len - start < member_size) errExit("{s} ends in a member", .{path});
        const member = archive[start..][0..member_size];
        offset = start + member_size + member_size % 2;

        const name = std.mem.trimEnd(u8, header[0..16], " ");
        if (std.mem.eql(u8, name, "/") or std.mem.eql(u8, name, "/SYM64/")) continue;
        if (std.mem.eql(u8, name, "//")) {
            long_names = member;
            continue;
        }
        objects += 1;
        foreign += checkObject(path, memberName(path, name, long_names), member);
    }
    if (objects == 0) errExit("{s} has no objects", .{path});
    if (foreign != 0) errExit("{s} defines {d} symbols without vow_, any of which can " ++
        "replace the app's own", .{ path, foreign });
}

/// The member's name, from the long names if it's an offset into them.
fn memberName(path: []const u8, name: []const u8, long_names: []const u8) []const u8 {
    if (name.len < 2 or name[0] != '/') return std.mem.trimEnd(u8, name, "/");
    const start = std.fmt.parseInt(usize, name[1..], 10) catch
        errExit("{s} has a member named '{s}'", .{ path, name });
    if (start >= long_names.len) errExit("{s} has a member named '{s}'", .{ path, name });
    const end = std.mem.indexOfPos(u8, long_names, start, "/\n") orelse
        errExit("{s} has an unterminated long name", .{path});
    return long_names[start..end];
}

/// How many global symbols the object defines without vow_, each logged.
fn checkObject(path: []const u8, name: []const u8, object: []const u8) usize {
    const elf = std.elf.Elf64;
    if (object.len < @sizeOf(elf.Ehdr) or !std.mem.startsWith(u8, object, std.elf.MAGIC)) errExit(
        "{s}'s {s} isn't an ELF",
        .{ path, name },
    );
    const ehdr = std.mem.bytesAsValue(elf.Ehdr, object[0..@sizeOf(elf.Ehdr)]);
    if (ehdr.ident.class != .@"64" or ehdr.ident.data != .@"2LSB") errExit(
        "{s}'s {s} isn't a 64-bit little-endian ELF",
        .{ path, name },
    );
    if (ehdr.shentsize != @sizeOf(elf.Shdr)) errExit(
        "{s}'s {s} has section headers of another size",
        .{ path, name },
    );
    const sections = std.mem.bytesAsSlice(
        elf.Shdr,
        range(object, ehdr.shoff, @as(u64, ehdr.shnum) * @sizeOf(elf.Shdr)) orelse
            errExit("{s}'s {s} has truncated section headers", .{ path, name }),
    );
    var foreign: usize = 0;
    var symtabs: usize = 0;
    for (sections) |*section| {
        if (section.type != .SYMTAB) continue;
        symtabs += 1;
        if (section.link >= sections.len) errExit(
            "{s}'s {s} has a symbol table without strings",
            .{ path, name },
        );
        const strings = &sections[section.link];
        const strtab = range(object, strings.offset, strings.size) orelse
            errExit("{s}'s {s} has truncated symbol names", .{ path, name });
        const bytes = range(object, section.offset, section.size) orelse
            errExit("{s}'s {s} has a truncated symbol table", .{ path, name });
        const symbols = std.mem.bytesAsSlice(elf.Sym, bytes[0 .. bytes.len - bytes.len % @sizeOf(elf.Sym)]);
        for (symbols) |*symbol| {
            if (symbol.info.bind == .LOCAL or symbol.shndx == std.elf.SHN_UNDEF) continue;
            if (symbol.name >= strtab.len) errExit(
                "{s}'s {s} has a symbol name outside its strings",
                .{ path, name },
            );
            const symbol_name = std.mem.sliceTo(strtab[symbol.name..], 0);
            if (std.mem.startsWith(u8, symbol_name, "vow_")) continue;
            std.log.err("{s}'s {s} defines {s}", .{ path, name, symbol_name });
            foreign += 1;
        }
    }
    if (symtabs != 1) errExit("{s}'s {s} has {d} symbol tables", .{ path, name, symtabs });
    return foreign;
}

/// The size bytes of object at offset, if it has them.
fn range(object: []const u8, offset: u64, size: u64) ?[]const u8 {
    if (offset > object.len or size > object.len - offset) return null;
    return object[@intCast(offset)..][0..@intCast(size)];
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const linux = @import("linux");
