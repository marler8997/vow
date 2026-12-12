//! A library that fills a frame with one color, through a vow module of its
//! own.  The app adds vow_module to its configuration, and hands its
//! vow.module for it to vow_template.

pub const vow_module: vow_config.Module = .{ .pipelines = &.{.{
    .name = "fill",
    .Push = Push,
    .vertex_spirv = @embedFile("backdrop.vert.spv"),
    .fragment_spirv = @embedFile("backdrop.frag.spv"),
}} };
pub fn vow_template(comptime vow_backdrop: type) type {
    return struct {
        pub fn draw(frame: *const vow_backdrop.Frame, color: [4]f32) void {
            frame.draw(vow_backdrop.pipeline(.fill), .{
                .push = .{ .color = color },
                .vertex_count = 3,
            });
        }
    };
}

const Push = extern struct { color: [4]f32 };

const vow_config = @import("vow_config");
