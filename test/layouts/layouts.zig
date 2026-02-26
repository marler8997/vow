//! vow.h's structs for a window's images and buffers have display.h's
//! layout, so a C app passes one library's to the other as its own.

test "vow's window images and buffers have display's layout" {
    comptime {
        checkSame(vow.struct_vow_window_images, display.struct_display_window_images, "window images");
        checkSame(vow.struct_vow_window_buffers, display.struct_display_window_buffers, "window buffers");
        checkValue(vow.VOW_WINDOW_IMAGES_SHM, display.DISPLAY_WINDOW_IMAGES_SHM, "shm");
        checkValue(vow.VOW_WINDOW_IMAGES_DMABUF, display.DISPLAY_WINDOW_IMAGES_DMABUF, "dmabuf");
    }
}

/// The same size, alignment, and fields at the same offsets, down through
/// the fields' types and what pointers point to.
fn checkSame(comptime Vow: type, comptime Display: type, comptime what: []const u8) void {
    if (Vow == Display) return;
    if (@sizeOf(Vow) != @sizeOf(Display) or @alignOf(Vow) != @alignOf(Display)) @compileError(
        std.fmt.comptimePrint("{s}: vow's is {d} bytes aligned to {d}, display's {d} aligned to {d}", .{
            what,
            @sizeOf(Vow),
            @alignOf(Vow),
            @sizeOf(Display),
            @alignOf(Display),
        }),
    );
    switch (@typeInfo(Vow)) {
        .@"struct", .@"union" => {
            const vow_names = std.meta.fieldNames(Vow);
            const display_names = std.meta.fieldNames(Display);
            if (vow_names.len != display_names.len) @compileError(std.fmt.comptimePrint(
                "{s}: vow's has {d} fields, display's {d}",
                .{ what, vow_names.len, display_names.len },
            ));
            for (vow_names, display_names) |vow_name, display_name| {
                const field = what ++ "." ++ vow_name;
                if (!std.mem.eql(u8, vow_name, display_name)) @compileError(
                    field ++ ": display's field there is " ++ display_name,
                );
                // a union's fields are all at 0
                if (@typeInfo(Vow) == .@"struct" and
                    @offsetOf(Vow, vow_name) != @offsetOf(Display, display_name))
                {
                    @compileError(std.fmt.comptimePrint("{s}: at offset {d} in vow's, {d} in display's", .{
                        field,
                        @offsetOf(Vow, vow_name),
                        @offsetOf(Display, display_name),
                    }));
                }
                checkSame(@FieldType(Vow, vow_name), @FieldType(Display, display_name), field);
            }
        },
        .pointer => |pointer| checkSame(pointer.child, @typeInfo(Display).pointer.child, what ++ ".*"),
        else => @compileError(what ++ ": vow's is " ++ @typeName(Vow) ++ ", display's " ++ @typeName(Display)),
    }
}

fn checkValue(comptime vow_value: i64, comptime display_value: i64, comptime what: []const u8) void {
    if (vow_value != display_value) @compileError(std.fmt.comptimePrint(
        "{s}: vow's is {d}, display's {d}",
        .{ what, vow_value, display_value },
    ));
}

const std = @import("std");
const vow = @import("vow_h");
const display = @import("display_h");
