//! cycle's vow configuration: triangle's, from examples. vow and sop import it as
//! vow_config, so both agree on every slot, and vow re-exports it as
//! vow.config.

const vow_types = @import("vow_types");

pub const application_name = "cycle";
pub const application_version = 0;

pub const WindowId = enum { main };

pub const Push = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

pub const windows: vow_types.Windows(WindowId) = .{ .main = .{ .max_passes = 1, .max_draws = 1 } };

pub const ImageId = enum {};

pub const images: vow_types.Images(ImageId) = .{};

pub const modules: []const vow_types.ModuleConfig = &.{.{
    .name = "app",
    .pipelines = &.{.{
        .name = "triangle",
        .Push = Push,
        .vertex_spirv = @embedFile("cycle.vert.spv"),
        .fragment_spirv = @embedFile("cycle.frag.spv"),
    }},
}};
