//! Draws into an image with no display server and checks its pixels: a
//! clear, an opaque triangle, a blended one over both, a frame that keeps
//! what's there, a clear to transparent, and rects drawn as instances from a
//! buffer the shader reads by its address, then again after the buffer
//! changes, and a clipped draw then one that isn't.

const width = 64;
const height = 48;

/// Normalized device coordinates, -1 to 1 from the top left.
const top_left_half = [3][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 } };
const whole = [3][2]f32{ .{ -1, -1 }, .{ 3, -1 }, .{ -1, 3 } };
const in_top_left = Point{ .x = 2, .y = 2 };
const in_bottom_right = Point{ .x = width - 3, .y = height - 3 };
const in_top_right = Point{ .x = width - 3, .y = 2 };
const in_bottom_left = Point{ .x = 2, .y = height - 3 };

const red = [4]f32{ 1, 0, 0, 1 };
const green = [4]f32{ 0, 1, 0, 1 };
const blue = [4]f32{ 0, 0, 1, 1 };
const white = [4]f32{ 1, 1, 1, 1 };

const Point = struct { x: u32, y: u32 };

pub fn main(init: std.process.Init.Minimal) void {
    createSopLog();
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = init.environ,
            .display = .headless,
            .sop_stderr = .{ .fd = sop_log },
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    defer gpu.deinit();
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err) catch errExit("vow error: {f}", .{err});
    }
    createDevice(&gpu);
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, width, height) catch errExit("vow error: {f}", .{err});
    }

    var pixels: [width * height * 4]u8 = undefined;
    const frame = gpu.imageFrame(.main);
    frame.* = .{ .pass_count = 2, .passes = .{ .{
        .clear = .{ 0, 0, 1, 1 },
        .draw_count = 1,
        .draws = .{.{ .app = .{ .solid = .{
            .push = solidPush(.{ 1, 0, 0, 1 }, top_left_half),
            .vertex_count = 3,
        } } }},
    }, .{
        .clear = null,
        .draw_count = 1,
        .draws = .{.{ .app = .{ .blended = .{
            .push = solidPush(.{ 0, 1, 0, 0.5 }, whole),
            .vertex_count = 3,
        } } }},
    } } };
    draw(&gpu, &pixels);
    // half green over red, and over blue
    check(&pixels, "blended", in_top_left, .{ 0, 128, 128, 255 });
    check(&pixels, "blended", in_bottom_right, .{ 128, 128, 0, 255 });

    frame.pass_count = 1;
    frame.passes[0] = .{ .clear = null, .draw_count = 0, .draws = undefined };
    draw(&gpu, &pixels);
    check(&pixels, "kept", in_top_left, .{ 0, 128, 128, 255 });
    check(&pixels, "kept", in_bottom_right, .{ 128, 128, 0, 255 });

    frame.passes[0].clear = .{ 1, 1, 1, 0 };
    draw(&gpu, &pixels);
    check(&pixels, "transparent", in_top_left, .{ 255, 255, 255, 0 });

    // a rect in each quadrant but the bottom right
    const rects = std.mem.bytesAsValue(
        [vow.config.max_rects]vow.config.Rect,
        gpu.buffer(.{ .app = .rects }),
    );
    rects.* = .{
        .{ .min = .{ -1, -1 }, .max = .{ 0, 0 }, .color = red },
        .{ .min = .{ 0, -1 }, .max = .{ 1, 0 }, .color = green },
        .{ .min = .{ -1, 0 }, .max = .{ 0, 1 }, .color = blue },
    };
    frame.passes[0] = .{
        .clear = .{ 0, 0, 0, 1 },
        .draw_count = 1,
        .draws = .{.{ .app = .{ .rects = .{
            .push = .{ .rects = gpu.bufferAddress(.{ .app = .rects }) },
            .vertex_count = 6,
            .instance_count = vow.config.max_rects,
        } } }},
    };
    draw(&gpu, &pixels);
    check(&pixels, "instanced", in_top_left, .{ 0, 0, 255, 255 });
    check(&pixels, "instanced", in_top_right, .{ 0, 255, 0, 255 });
    check(&pixels, "instanced", in_bottom_left, .{ 255, 0, 0, 255 });
    check(&pixels, "instanced", in_bottom_right, .{ 0, 0, 0, 255 });

    rects[0].color = white;
    draw(&gpu, &pixels);
    check(&pixels, "rewritten buffer", in_top_left, .{ 255, 255, 255, 255 });
    check(&pixels, "rewritten buffer", in_top_right, .{ 0, 255, 0, 255 });

    // red clipped to x 16 to 47 and y 8 to 39, then rects[1], the green top
    // right quadrant, unclipped
    frame.pass_count = 2;
    frame.passes = .{ .{
        .clear = .{ 0, 0, 0, 1 },
        .draw_count = 1,
        .draws = .{.{ .app = .{ .solid = .{
            .push = solidPush(red, whole),
            .vertex_count = 3,
            .clip = .{ .x = 16, .y = 8, .width = 32, .height = 32 },
        } } }},
    }, .{
        .clear = null,
        .draw_count = 1,
        .draws = .{.{ .app = .{ .rects = .{
            .push = .{
                .rects = gpu.bufferAddress(.{ .app = .rects }) + @sizeOf(vow.config.Rect),
            },
            .vertex_count = 6,
        } } }},
    } };
    draw(&gpu, &pixels);
    check(&pixels, "clipped", .{ .x = 16, .y = 8 }, .{ 0, 0, 255, 255 });
    check(&pixels, "clipped", .{ .x = 20, .y = 39 }, .{ 0, 0, 255, 255 });
    check(&pixels, "clipped", .{ .x = 15, .y = 30 }, .{ 0, 0, 0, 255 });
    check(&pixels, "clipped", .{ .x = 20, .y = 7 }, .{ 0, 0, 0, 255 });
    check(&pixels, "clipped", .{ .x = 40, .y = 40 }, .{ 0, 0, 0, 255 });
    check(&pixels, "clipped", .{ .x = 31, .y = 30 }, .{ 0, 0, 255, 255 });
    check(&pixels, "clipped", .{ .x = 47, .y = 30 }, .{ 0, 0, 255, 255 });
    check(&pixels, "clipped", .{ .x = 48, .y = 30 }, .{ 0, 0, 0, 255 });
    check(&pixels, "unclipped after clipped", in_top_right, .{ 0, 255, 0, 255 });

    {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, .main) catch errExit("vow error: {f}", .{err});
    }
    var err: vow.DestroyDeviceError = undefined;
    gpu.destroyDevice(&err) catch errExit("vow error: {f}", .{err});
}

fn solidPush(color: [4]f32, positions: [3][2]f32) vow.config.SolidPush {
    return .{ .colors = @splat(color), .positions = positions };
}

fn draw(gpu: *vow.Gpu, pixels: []u8) void {
    var err: vow.DrawImageError = undefined;
    gpu.drawImage(&err, .main, pixels) catch errExit("vow error: {f}", .{err});
}

/// Within 1 of expected, since 0.5 can round either way.
fn check(pixels: []const u8, frame: []const u8, point: Point, expected: [4]u8) void {
    const actual = pixels[(point.y * width + point.x) * 4 ..][0..4];
    for (actual, expected) |a, e| if (@max(a, e) - @min(a, e) > 1) errExit(
        "the {s} frame's pixel at {d},{d} is BGRA {any}, not {any}",
        .{ frame, point.x, point.y, actual.*, expected },
    );
}

/// On the best GPU sop lists: a discrete one, then an integrated one.
fn createDevice(gpu: *vow.Gpu) void {
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err) catch errExit("vow error: {f}", .{&err});
    };
    var best: ?struct { index: u32, rank: u2 } = null;
    for (0..device_count) |index| {
        const device = blk: {
            var err: vow.ReadDeviceError = undefined;
            break :blk gpu.readDevice(&err) catch errExit("vow error: {f}", .{err});
        };
        if (device.missing != .nothing) continue;
        const rank: u2 = switch (device.type) {
            .discrete_gpu => 3,
            .integrated_gpu => 2,
            else => 1,
        };
        if (best == null or rank > best.?.rank) best = .{ .index = @intCast(index), .rank = rank };
    }
    const picked = best orelse errExit("vow found no GPU it can use", .{});
    {
        var err: vow.CreateDeviceError = undefined;
        gpu.createDevice(&err, picked.index, &.{}) catch errExit("vow error: {f}", .{&err});
    }
    var err: vow.DeallocDeviceListError = undefined;
    gpu.deallocDeviceList(&err) catch errExit("vow error: {f}", .{err});
}

/// sop's stderr, which errExit prints, so a test that passes prints nothing
/// and its run step can cache.
var sop_log: std.os.linux.fd_t = -1;

fn createSopLog() void {
    sop_log = switch (linux.memfdCreate("sop log", .{})) {
        .fd => |memfd| memfd,
        .errno => |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    if (sop_log != -1) printSopLog();
    std.log.err(format, args);
    std.process.exit(1);
}

fn printSopLog() void {
    var buffer: [4096]u8 = undefined;
    var offset: u63 = 0;
    while (true) {
        const size = switch (linux.preadAll(sop_log, &buffer, offset)) {
            .full => buffer.len,
            .eof => |size| size,
            .fail => |fail| {
                std.log.err("read of sop's log failed, errno {d}", .{@backingInt(fail.errno)});
                return;
            },
        };
        std.debug.print("{s}", .{buffer[0..size]});
        if (size < buffer.len) return;
        offset += buffer.len;
    }
}

const std = @import("std");
const linux = @import("linux");
const vow = @import("vow");
