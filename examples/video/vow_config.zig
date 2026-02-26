//! The video example's vow configuration. vow and sop import it as
//! vow_config, so both agree on every slot, and vow re-exports it as
//! vow.config.

const vow_types = @import("vow_types");

pub const application_name = "video";
pub const application_version = 0;

pub const WindowId = enum { main };

pub const width = 320;
pub const height = 180;
pub const chroma_width = (width + 1) / 2;
pub const chroma_height = (height + 1) / 2;
pub const y_size = width * height;
pub const chroma_size = chroma_width * chroma_height;
pub const frame_size = y_size + 2 * chroma_size;

pub const Push = extern struct {
    y_plane: u32,
    u_plane: u32,
    v_plane: u32,
    plane_sampler: u32,
};

pub const windows: vow_types.Windows(WindowId) = .{
    .main = .{ .max_uploads = 3, .max_passes = 1, .max_draws = 1 },
};

pub const ImageId = enum {};

pub const images: vow_types.Images(ImageId) = .{};

pub const modules: []const vow_types.ModuleConfig = &.{.{
    .name = "app",
    .textures = &.{
        .{ .name = "y_plane", .width = width, .height = height, .format = .r8_unorm },
        .{
            .name = "u_plane",
            .width = chroma_width,
            .height = chroma_height,
            .format = .r8_unorm,
        },
        .{
            .name = "v_plane",
            .width = chroma_width,
            .height = chroma_height,
            .format = .r8_unorm,
        },
    },
    .samplers = &.{.{ .name = "linear", .filter = .linear }},
    // one I420 frame, written by the app
    .buffers = &.{.{ .name = "frame", .size = frame_size }},
    .pipelines = &.{.{
        .name = "video",
        .Push = Push,
        .vertex_spirv = @embedFile("video.vert.spv"),
        .fragment_spirv = @embedFile("video.frag.spv"),
    }},
}};
