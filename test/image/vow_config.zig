//! image's vow configuration. vow and sop import it as vow_config, so both
//! agree on every slot, and vow re-exports it as vow.config.

const vow_types = @import("vow_types");

pub const application_name = "image";
pub const application_version = 0;

pub const WindowId = enum {};

pub const windows: vow_types.Windows(WindowId) = .{};

pub const ImageId = enum { main };

pub const images: vow_types.Images(ImageId) = .{ .main = .{ .max_passes = 2, .max_draws = 1 } };

pub const SolidPush = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

/// rects.vert's, which draws an instance per rect.
pub const RectsPush = extern struct {
    /// The device address of the rects buffer.
    rects: u64,
};

/// In normalized device coordinates.
pub const Rect = extern struct {
    min: [2]f32,
    max: [2]f32,
    color: [4]f32,
};

pub const max_rects = 3;

pub const modules: []const vow_types.ModuleConfig = &.{.{
    .name = "app",
    .buffers = &.{.{ .name = "rects", .size = max_rects * @sizeOf(Rect) }},
    .pipelines = &.{ .{
        .name = "solid",
        .Push = SolidPush,
        .vertex_spirv = @embedFile("solid.vert.spv"),
        .fragment_spirv = @embedFile("solid.frag.spv"),
    }, .{
        .name = "blended",
        .Push = SolidPush,
        .vertex_spirv = @embedFile("solid.vert.spv"),
        .fragment_spirv = @embedFile("solid.frag.spv"),
        .blend = .{
            .color = .{ .src = .src_alpha, .dst = .one_minus_src_alpha },
            .alpha = .{ .src = .one, .dst = .one_minus_src_alpha },
        },
    }, .{
        .name = "rects",
        .Push = RectsPush,
        .vertex_spirv = @embedFile("rects.vert.spv"),
        .fragment_spirv = @embedFile("solid.frag.spv"),
    } },
}};
