const vow_types = @import("vow_types");

pub const application_name = "fuzz";
pub const application_version = 0;

pub const WindowId = enum { w0, w1, w2, w3, w4, w5, w6, w7, w8, w9 };

pub const SolidPush = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

pub const TexturedPush = extern struct {
    positions: [3][2]f32,
    texture: u32,
    sampler: u32,
};

/// rects.vert's, which draws an instance per rect.
pub const RectsPush = extern struct {
    /// The device address of a module's small buffer, where the rects are.
    rects: u64,
};

/// In normalized device coordinates.
pub const Rect = extern struct {
    min: [2]f32,
    max: [2]f32,
    color: [4]f32,
};

pub const max_rects = 4;

const limits: vow_types.FrameLimits = .{ .max_uploads = 4, .max_passes = 3, .max_draws = 4 };

pub const windows: vow_types.Windows(WindowId) = .{
    .w0 = limits,
    .w1 = limits,
    .w2 = limits,
    .w3 = limits,
    .w4 = limits,
    .w5 = limits,
    .w6 = limits,
    .w7 = limits,
    .w8 = limits,
    .w9 = limits,
};

pub const ImageId = enum { i0, i1, i2 };

pub const images: vow_types.Images(ImageId) = .{ .i0 = limits, .i1 = limits, .i2 = limits };

pub const modules: []const vow_types.ModuleConfig = &.{ module("a"), module("b"), module("c") };

fn module(comptime name: []const u8) vow_types.ModuleConfig {
    return .{
        .name = name,
        .textures = &.{
            .{ .name = "color", .width = 64, .height = 32, .format = .bgra8_unorm },
            .{ .name = "mask", .width = 33, .height = 17, .format = .r8_unorm },
        },
        .samplers = &.{
            .{ .name = "nearest", .filter = .nearest },
            .{ .name = "linear", .filter = .linear },
        },
        .buffers = &.{
            .{ .name = "staging", .size = 64 * 32 * 4 + 33 * 17 },
            .{ .name = "small", .size = 600 },
        },
        .pipelines = &.{
            .{
                .name = "solid",
                .Push = SolidPush,
                .vertex_spirv = @embedFile("solid.vert.spv"),
                .fragment_spirv = @embedFile("solid.frag.spv"),
            },
            .{
                .name = "blended",
                .Push = SolidPush,
                .vertex_spirv = @embedFile("solid.vert.spv"),
                .fragment_spirv = @embedFile("solid.frag.spv"),
                .topology = .triangle_strip,
                .blend = .{
                    .color = .{ .src = .src_alpha, .dst = .one_minus_src_alpha },
                    .alpha = .{ .src = .one, .dst = .one_minus_src_alpha },
                },
            },
            .{
                .name = "textured",
                .Push = TexturedPush,
                .vertex_spirv = @embedFile("textured.vert.spv"),
                .fragment_spirv = @embedFile("textured.frag.spv"),
            },
            .{
                .name = "rects",
                .Push = RectsPush,
                .vertex_spirv = @embedFile("rects.vert.spv"),
                .fragment_spirv = @embedFile("solid.frag.spv"),
            },
        },
    };
}
