//! The types a vow configuration is written with. A separate module from
//! vow, since vow embeds sop, which imports the configuration.

pub const Format = enum {
    bgra8_unorm,
    r8_unorm,

    pub fn texelSize(format: Format) u8 {
        return switch (format) {
            .bgra8_unorm => 4,
            .r8_unorm => 1,
        };
    }
};
pub const Filter = enum { nearest, linear };

pub const FrameLimits = struct {
    max_uploads: u32 = 0,
    max_passes: u32,
    max_draws: u32,
};
pub const PipelineConfig = struct {
    name: []const u8,
    Push: type,
    vertex_spirv: []const u8,
    fragment_spirv: []const u8,
    topology: Topology = .triangle_list,
    /// Null writes each fragment over what's there.
    blend: ?Blend = null,
};
pub const Topology = enum { point_list, line_list, line_strip, triangle_list, triangle_strip };
/// Each of color and alpha is src * the fragment's, op'd with dst * what's
/// there.
pub const Blend = struct { color: BlendEquation, alpha: BlendEquation };
pub const BlendEquation = struct { src: BlendFactor, dst: BlendFactor, op: BlendOp = .add };
pub const BlendFactor = enum {
    zero,
    one,
    src_color,
    one_minus_src_color,
    dst_color,
    one_minus_dst_color,
    src_alpha,
    one_minus_src_alpha,
    dst_alpha,
    one_minus_dst_alpha,
};
/// min and max ignore the factors.
pub const BlendOp = enum { add, subtract, reverse_subtract, min, max };
pub const TextureConfig = struct { name: []const u8, width: u16, height: u16, format: Format };
pub const SamplerConfig = struct { name: []const u8, filter: Filter };
pub const BufferConfig = struct { name: []const u8, size: usize };
pub const ModuleConfig = struct {
    name: []const u8,
    pipelines: []const PipelineConfig = &.{},
    textures: []const TextureConfig = &.{},
    samplers: []const SamplerConfig = &.{},
    buffers: []const BufferConfig = &.{},
};

/// The configuration's windows field: each window's frame limits.
pub fn Windows(comptime WindowId: type) type {
    return std.enums.EnumFieldStruct(WindowId, FrameLimits, null);
}

/// The configuration's images field: each image's frame limits.
pub fn Images(comptime ImageId: type) type {
    return std.enums.EnumFieldStruct(ImageId, FrameLimits, null);
}

const std = @import("std");
