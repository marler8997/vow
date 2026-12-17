//! The types a vow configuration is written with, for an app and for the
//! libraries that bring their own modules.

/// The enums that name the app's windows, images and modules.
pub const Ids = struct {
    WindowId: type = enum {},
    ImageId: type = enum {},
    ModuleId: type = enum {},
};

/// A field for each window, image and module that ids names, with its
/// configuration.  A kind with no ids may be left out, and so may
/// window_buffering with no windows.
pub fn Config(comptime ids: Ids) type {
    const Windows = std.enums.EnumFieldStruct(ids.WindowId, FrameLimits, null);
    const Images = std.enums.EnumFieldStruct(ids.ImageId, FrameLimits, null);
    const Modules = std.enums.EnumFieldStruct(ids.ModuleId, Module, null);
    const unused: WindowBuffering = .double_buffered;
    return @Struct(.auto, null, &.{
        "application_name",
        "application_version",
        "windows",
        "window_buffering",
        "images",
        "modules",
    }, &.{ []const u8, u32, Windows, WindowBuffering, Images, Modules }, &.{
        .{},
        .{},
        emptyDefault(ids.WindowId, Windows),
        if (@typeInfo(ids.WindowId).@"enum".field_names.len != 0)
            .{}
        else
            .{ .default_value_ptr = &unused },
        emptyDefault(ids.ImageId, Images),
        emptyDefault(ids.ModuleId, Modules),
    });
}

fn emptyDefault(comptime Id: type, comptime Fields: type) std.lang.Type.Struct.FieldAttributes {
    if (@typeInfo(Id).@"enum".field_names.len != 0) return .{};
    const empty: Fields = .{};
    return .{ .default_value_ptr = &empty };
}

/// How many images each window has, which it shows its frames from in turn:
/// its wl_buffers on Wayland, its pixmaps on X11.
pub const WindowBuffering = enum {
    // Disabled until an app needs it.  On Wayland, the compositor keeps the
    // shown buffer until another buffer replaces it, so a window with one
    // image stops after its first frame.
    // x11_single_buffered,
    double_buffered,
    triple_buffered,
    // Disabled until an app needs it.  A fourth image helps only if the
    // compositor holds three buffers at once, and no compositor we know of
    // does.
    // quad_buffered,

    pub fn count(buffering: WindowBuffering) u8 {
        return switch (buffering) {
            .double_buffered => 2,
            .triple_buffered => 3,
        };
    }
};

/// One component's pipelines, textures, samplers and buffers.  configure
/// places every module's after the ones before it, and vow.module gives a
/// module its own ids.
pub const Module = struct {
    pipelines: []const PipelineConfig = &.{},
    textures: []const TextureConfig = &.{},
    samplers: []const SamplerConfig = &.{},
    buffers: []const BufferConfig = &.{},
};

/// A shader samples srgb formats as linear values, decoded from sRGB.
pub const Format = enum {
    bgra8_unorm,
    r8_unorm,
    rgba8_unorm,
    rg8_unorm,
    bgra8_srgb,
    rgba8_srgb,

    pub fn texelSize(format: Format) u8 {
        return switch (format) {
            .bgra8_unorm, .rgba8_unorm, .bgra8_srgb, .rgba8_srgb => 4,
            .rg8_unorm => 2,
            .r8_unorm => 1,
        };
    }
};
pub const Filter = enum { nearest, linear };
/// What a sampler reads for coordinates outside 0 to 1, on both axes.
pub const AddressMode = enum { clamp_to_edge, repeat, mirrored_repeat };

/// The most of each that one frame can have, across all its passes.
pub const FrameLimits = struct {
    max_uploads: u32 = 0,
    max_passes: u32,
    max_draws: u32,
    max_clips: u16 = 0,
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
pub const SamplerConfig = struct {
    name: []const u8,
    filter: Filter,
    address_mode: AddressMode = .clamp_to_edge,
};
pub const BufferConfig = struct { name: []const u8, size: usize };

const std = @import("std");
