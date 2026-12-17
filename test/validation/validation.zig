//! The Khronos validation layer, for the test's sops, with synchronization
//! validation. It logs every error to a file, which check reads, so any error
//! fails the test.

pub const Validation = struct {
    dir: temp_dir.TempDir,

    /// parent's variables locate the layer, as they do for the loader.
    pub fn start(validation: *Validation, parent: std.process.Environ) void {
        const version = layerVersion(parent);
        validation.dir = .create();
        var settings_buffer: [1024]u8 = undefined;
        const settings = std.fmt.bufPrint(&settings_buffer,
            \\khronos_validation.report_flags = error
            \\khronos_validation.debug_action = VK_DBG_LAYER_ACTION_LOG_MSG
            \\khronos_validation.enables = VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT
            \\khronos_validation.log_filename = {s}/{s}
            \\{s}
        , .{
            validation.dir.slice(),
            log_name,
            if (version.order(counts_lost_waits) == .lt) lost_waits_filter else "",
        }) catch unreachable;
        var path: [temp_dir.path_size + 32:0]u8 = undefined;
        const fd = switch (linux.open(
            .cwd,
            validation.filePath(&path, settings_name),
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
            0o600,
        )) {
            .fd => |fd| fd,
            .errno => |e| exit("open of the layer's settings failed, errno {d}", .{@backingInt(e)}),
        };
        if (linux.writeAll(fd, settings)) |incomplete| exit(
            "write of the layer's settings failed, errno {d}",
            .{@backingInt(incomplete.errno)},
        );
        switch (linux.close(.any, fd)) {
            .SUCCESS => {},
            else => |e| exit("close of the layer's settings failed, errno {d}", .{@backingInt(e)}),
        }
    }

    /// parent, with the layer enabled. A layer the test adds after, like
    /// layer_control's, comes nearer the driver.
    pub fn environ(validation: *const Validation, parent: std.process.Environ) std.process.Environ {
        var count: usize = 0;
        for (parent.block.slice) |maybe_entry| {
            const entry = std.mem.span(maybe_entry.?);
            for ([_][]const u8{ "VK_INSTANCE_LAYERS=", "VK_LAYER_SETTINGS_PATH=" }) |name| {
                if (std.mem.startsWith(u8, entry, name)) exit("the test sets {s} itself", .{name});
            }
            if (count == environ_entries.len - 2) exit("over {d} environment variables", .{count});
            environ_entries[count] = entry.ptr;
            count += 1;
        }
        environ_entries[count] = "VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation";
        environ_entries[count + 1] = (std.fmt.bufPrintSentinel(
            &settings_path_variable,
            "VK_LAYER_SETTINGS_PATH={s}",
            .{validation.dir.slice()},
            0,
        ) catch unreachable).ptr;
        environ_entries[count + 2] = null;
        return .{ .block = .{ .slice = environ_entries[0 .. count + 2 :null] } };
    }

    /// Fails the test if the layer logged an error, or never loaded, which
    /// leaves no log.
    pub fn check(validation: *const Validation, on_fail: *const fn () noreturn) void {
        var path: [temp_dir.path_size + 32:0]u8 = undefined;
        const fd = switch (linux.open(.cwd, validation.filePath(&path, log_name), .{}, 0)) {
            .fd => |fd| fd,
            .errno => |e| switch (e) {
                .NOENT => {
                    std.log.err("the validation layer didn't load; install the Khronos " ++
                        "validation layer (vulkan-validationlayers)", .{});
                    on_fail();
                },
                else => exit("open of the layer's log failed, errno {d}", .{@backingInt(e)}),
            },
        };
        // a regular file has nothing to flush on close
        defer linux.close(.flush_unreachable, fd);
        var buffer: [4096]u8 = undefined;
        var offset: u63 = 0;
        while (true) {
            const size = switch (linux.preadAll(fd, &buffer, offset)) {
                .full => buffer.len,
                .eof => |size| size,
                .fail => |fail| exit("read of the layer's log failed, errno {d}", .{
                    @backingInt(fail.errno),
                }),
            };
            if (offset == 0 and size == 0) return;
            if (offset == 0) std.debug.print("the validation layer's log:\n", .{});
            std.debug.print("{s}", .{buffer[0..size]});
            if (size < buffer.len) break;
            offset += buffer.len;
        }
        std.log.err("the validation layer reported errors", .{});
        on_fail();
    }

    pub fn stop(validation: *Validation) void {
        validation.dir.remove();
    }

    fn filePath(validation: *const Validation, buffer: []u8, name: []const u8) [*:0]const u8 {
        const path = std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{
            validation.dir.slice(),
            name,
        }, 0) catch unreachable;
        return path.ptr;
    }
};

const settings_name = "vk_layer_settings.txt";
const manifest_name = "VkLayer_khronos_validation.json";

/// The spec's Lost Device section counts VK_ERROR_DEVICE_LOST from a wait
/// like VK_SUCCESS in deciding whether objects are in use. 1.3.275 counts
/// only VK_SUCCESS, so it reports a lost device's objects in use when sop
/// destroys them after its waits; 1.4.341 doesn't.
const counts_lost_waits: std.SemanticVersion = .{ .major = 1, .minor = 4, .patch = 341 };
const lost_waits_filter = "khronos_validation.message_id_filter = " ++
    "VUID-vkDestroySemaphore-semaphore-05149," ++
    "VUID-vkDestroyFence-fence-01120," ++
    "VUID-vkDestroyCommandPool-commandPool-00041\n";

/// From the manifest the loader takes the layer from: the first in
/// VK_LAYER_PATH's directories if it's set, otherwise in the loader's own.
fn layerVersion(parent: std.process.Environ) std.SemanticVersion {
    if (parent.getPosix("VK_LAYER_PATH")) |list| {
        if (firstVersion(list, "")) |version| return version;
        exit("no " ++ manifest_name ++ " in VK_LAYER_PATH, {s}", .{list});
    }
    var config_home: [4096]u8 = undefined;
    var data_home: [4096]u8 = undefined;
    for ([_][]const u8{
        parent.getPosix("XDG_CONFIG_HOME") orelse homePath(&config_home, parent, ".config"),
        parent.getPosix("XDG_CONFIG_DIRS") orelse "/etc/xdg",
        "/etc",
        parent.getPosix("XDG_DATA_HOME") orelse homePath(&data_home, parent, ".local/share"),
        parent.getPosix("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share",
    }) |list| {
        if (firstVersion(list, "/vulkan/explicit_layer.d")) |version| return version;
    }
    exit("no " ++ manifest_name ++ " in the Vulkan loader's directories; install the " ++
        "Khronos validation layer (vulkan-validationlayers)", .{});
}

fn homePath(buffer: []u8, parent: std.process.Environ, name: []const u8) []const u8 {
    const home = parent.getPosix("HOME") orelse
        exit("no HOME, in which the Vulkan loader looks for layers", .{});
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ home, name }) catch
        exit("HOME, {s}, is too long", .{home});
}

/// Of the first manifest in list, directories separated by colons, each with
/// suffix appended.
fn firstVersion(list: []const u8, suffix: []const u8) ?std.SemanticVersion {
    var dirs = std.mem.tokenizeScalar(u8, list, ':');
    while (dirs.next()) |dir| {
        var path_buffer: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}{s}/" ++ manifest_name, .{
            dir,
            suffix,
        }, 0) catch exit("{s} is too long a directory for the Vulkan loader", .{dir});
        const fd = switch (linux.open(.cwd, path, .{}, 0)) {
            .fd => |fd| fd,
            .errno => |e| switch (e) {
                .NOENT, .NOTDIR => continue,
                else => exit("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
            },
        };
        // a regular file has nothing to flush on close
        defer linux.close(.flush_unreachable, fd);
        // api_version is near the start, before the settings' descriptions
        var buffer: [4096]u8 = undefined;
        const manifest = switch (linux.preadAll(fd, &buffer, 0)) {
            .full => &buffer,
            .eof => |size| buffer[0..size],
            .fail => |fail| exit("read of {s} failed, errno {d}", .{
                path,
                @backingInt(fail.errno),
            }),
        };
        const key = "\"api_version\"";
        const key_index = std.mem.indexOf(u8, manifest, key) orelse
            exit("{s} has no api_version in its first {d} bytes", .{ path, buffer.len });
        var fields = std.mem.splitScalar(u8, manifest[key_index + key.len ..], '"');
        _ = fields.next();
        const text = fields.next() orelse exit("{s}'s api_version has no value", .{path});
        return std.SemanticVersion.parse(text) catch
            exit("{s}'s api_version, {s}, isn't a version", .{ path, text });
    }
    return null;
}
const log_name = "validation.log";

var environ_entries: [1024:null]?[*:0]const u8 = undefined;
var settings_path_variable: [temp_dir.path_size + 32:0]u8 = undefined;

fn exit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const std = @import("std");
const linux = @import("linux");
const temp_dir = @import("temp_dir");
