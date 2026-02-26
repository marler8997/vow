//! stall's vow configuration. vow and sop import it as vow_config, so both
//! agree on every slot, and vow re-exports it as vow.config.

const vow_types = @import("vow_types");

pub const application_name = "stall";
pub const application_version = 0;

pub const WindowId = enum { main };

pub const windows: vow_types.Windows(WindowId) = .{ .main = .{ .max_passes = 1, .max_draws = 0 } };

pub const ImageId = enum {};

pub const images: vow_types.Images(ImageId) = .{};

pub const modules: []const vow_types.ModuleConfig = &.{};
