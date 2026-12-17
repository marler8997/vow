//! Draws into an image with no display server and checks its pixels: a
//! clear, an opaque triangle, a blended one over both, a frame that keeps
//! what's there, a clear to transparent, and rects drawn as instances from a
//! buffer the shader reads by its address, then again after the buffer
//! changes, and a clipped draw then one that isn't. Then a texture drawn
//! past its edges with each sampler address mode, and a texel of each texture
//! format. Then dispatch after
//! another call took the drawn event the app's poll saw, which has to return
//! at once. An image whose pixels are over the shared memory vow allows
//! fails with too_large. sop runs under the validation layer, which has to report no
//! error.

const vow = @import("vow_template").configure(.{
    .ImageId = enum { main, other },
    .ModuleId = enum { app },
}, .{
    .application_name = "image",
    .application_version = 0,
    .images = .{
        .main = .{
            .max_uploads = texture_count,
            .max_passes = 2,
            .max_draws = 2,
            .max_clips = 1,
        },
        .other = .{ .max_passes = 1, .max_draws = 0 },
    },
    .modules = .{ .app = .{
        .buffers = &.{
            .{ .name = "rects", .size = max_rects * @sizeOf(Rect) },
            .{ .name = "texels", .size = texture_count * texel_stride },
        },
        .textures = &.{
            .{ .name = "stripes", .width = 2, .height = 1, .format = .rgba8_unorm },
            .{ .name = "bgra8_unorm", .width = 1, .height = 1, .format = .bgra8_unorm },
            .{ .name = "r8_unorm", .width = 1, .height = 1, .format = .r8_unorm },
            .{ .name = "rgba8_unorm", .width = 1, .height = 1, .format = .rgba8_unorm },
            .{ .name = "rg8_unorm", .width = 1, .height = 1, .format = .rg8_unorm },
            .{ .name = "bgra8_srgb", .width = 1, .height = 1, .format = .bgra8_srgb },
            .{ .name = "rgba8_srgb", .width = 1, .height = 1, .format = .rgba8_srgb },
        },
        .samplers = &.{
            .{ .name = "clamp_to_edge", .filter = .nearest },
            .{ .name = "repeat", .filter = .nearest, .address_mode = .repeat },
            .{ .name = "mirrored_repeat", .filter = .nearest, .address_mode = .mirrored_repeat },
        },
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
        }, .{
            .name = "textured",
            .Push = TexturedPush,
            .vertex_spirv = @embedFile("textured.vert.spv"),
            .fragment_spirv = @embedFile("textured.frag.spv"),
        } },
    } },
});

const SolidPush = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

/// rects.vert's, which draws an instance per rect.
const RectsPush = extern struct {
    /// The device address of the rects buffer.
    rects: u64,
};

/// In normalized device coordinates.
const Rect = extern struct {
    min: [2]f32,
    max: [2]f32,
    color: [4]f32,
};

const max_rects = 3;

const TexturedPush = extern struct {
    positions: [3][2]f32,
    uvs: [3][2]f32,
    texture: u32,
    sampler: u32,
};

const texture_count = 7;
/// Each texture's texels start this far after the last's in the texels
/// buffer, a multiple of every format's texel size.
const texel_stride = 16;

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

/// Beside the other tests, which create devices too, NVIDIA's vkCreateDevice
/// can take longer than vow's default. So can vkCreateInstance, in
/// loadVulkan, while NVIDIA's kernel driver tears down a sop another test
/// killed: a sop held there waited in os_acquire_rwlock_write (12-09).
const device_timeout_ms = 60_000;

pub fn main(init: std.process.Init.Minimal) void {
    // twice the longest call's timeout, so the call's own, which names sop's
    // step, ends a hang first
    deadline.start(.{
        .seconds = 2 * device_timeout_ms / std.time.ms_per_s,
        .on_expire = sop_log.print,
    });
    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    var validation: test_validation.Validation = undefined;
    validation.start(init.environ);
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = while (true) {
        var started = blk: {
            var err: vow.InitError = undefined;
            break :blk vow.Gpu.init(&err, .{
                .environ = validation.environ(init.environ),
                .display = .headless,
                .sop_stderr = .{ .fd = sop_log.fd() },
                .sop_log_level = .info,
                .sop_read_buffer = &sop_read_buffer,
                .sop_write_buffer = &sop_write_buffer,
            }) catch errExit("vow error: {f}", .{err});
        };
        {
            var err: vow.LoadVulkanError = undefined;
            started.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch
                errExit("vow error: {f}", .{err});
        }
        devices.pickAndCreate(&started, device_timeout_ms) catch continue;
        break started;
    };
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, width, height, .default) catch errExit("vow error: {f}", .{err});
    }

    var pixels: []const u8 = undefined;
    var frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 0, 0, 1, 1 } });
    frame.draw(.{ .app = .solid }, .{
        .push = solidPush(.{ 1, 0, 0, 1 }, top_left_half),
        .vertex_count = 3,
    });
    frame.pass(.load);
    frame.draw(.{ .app = .blended }, .{
        .push = solidPush(.{ 0, 1, 0, 0.5 }, whole),
        .vertex_count = 3,
    });
    pixels = draw(&gpu);
    // half green over red, and over blue
    check(pixels, "blended", in_top_left, .{ 0, 128, 128, 255 });
    check(pixels, "blended", in_bottom_right, .{ 128, 128, 0, 255 });

    frame = gpu.beginImageFrame(.main);
    frame.pass(.load);
    pixels = draw(&gpu);
    check(pixels, "kept", in_top_left, .{ 0, 128, 128, 255 });
    check(pixels, "kept", in_bottom_right, .{ 128, 128, 0, 255 });

    frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 1, 1, 1, 0 } });
    pixels = draw(&gpu);
    check(pixels, "transparent", in_top_left, .{ 255, 255, 255, 0 });

    // a rect in each quadrant but the bottom right
    const rects = std.mem.bytesAsValue(
        [max_rects]Rect,
        gpu.buffer(.{ .app = .rects }),
    );
    rects.* = .{
        .{ .min = .{ -1, -1 }, .max = .{ 0, 0 }, .color = red },
        .{ .min = .{ 0, -1 }, .max = .{ 1, 0 }, .color = green },
        .{ .min = .{ -1, 0 }, .max = .{ 0, 1 }, .color = blue },
    };
    frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 0, 0, 0, 1 } });
    frame.draw(.{ .app = .rects }, .{
        .push = .{ .rects = gpu.bufferAddress(.{ .app = .rects }) },
        .vertex_count = 6,
        .instance_count = max_rects,
    });
    pixels = draw(&gpu);
    check(pixels, "instanced", in_top_left, .{ 0, 0, 255, 255 });
    check(pixels, "instanced", in_top_right, .{ 0, 255, 0, 255 });
    check(pixels, "instanced", in_bottom_left, .{ 255, 0, 0, 255 });
    check(pixels, "instanced", in_bottom_right, .{ 0, 0, 0, 255 });

    rects[0].color = white;
    pixels = draw(&gpu);
    check(pixels, "rewritten buffer", in_top_left, .{ 255, 255, 255, 255 });
    check(pixels, "rewritten buffer", in_top_right, .{ 0, 255, 0, 255 });

    // red clipped to x 16 to 47 and y 8 to 39, then rects[1], the green top
    // right quadrant, unclipped
    frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 0, 0, 0, 1 } });
    frame.draw(.{ .app = .solid }, .{
        .push = solidPush(red, whole),
        .vertex_count = 3,
        .clip = frame.clip(.{ .x = 16, .y = 8, .width = 32, .height = 32 }),
    });
    frame.pass(.load);
    frame.draw(.{ .app = .rects }, .{
        .push = .{ .rects = gpu.bufferAddress(.{ .app = .rects }) + @sizeOf(Rect) },
        .vertex_count = 6,
    });
    pixels = draw(&gpu);
    check(pixels, "clipped", .{ .x = 16, .y = 8 }, .{ 0, 0, 255, 255 });
    check(pixels, "clipped", .{ .x = 20, .y = 39 }, .{ 0, 0, 255, 255 });
    check(pixels, "clipped", .{ .x = 15, .y = 30 }, .{ 0, 0, 0, 255 });
    check(pixels, "clipped", .{ .x = 20, .y = 7 }, .{ 0, 0, 0, 255 });
    check(pixels, "clipped", .{ .x = 40, .y = 40 }, .{ 0, 0, 0, 255 });
    check(pixels, "clipped", .{ .x = 31, .y = 30 }, .{ 0, 0, 255, 255 });
    check(pixels, "clipped", .{ .x = 47, .y = 30 }, .{ 0, 0, 255, 255 });
    check(pixels, "clipped", .{ .x = 48, .y = 30 }, .{ 0, 0, 0, 255 });
    check(pixels, "unclipped after clipped", in_top_right, .{ 0, 255, 0, 255 });

    checkTextures(&gpu);
    checkTooLarge(&gpu);
    checkOverDeviceLimit(&gpu);
    checkDispatchAfterTaken(&gpu);

    for ([_]vow.ImageId{ .main, .other }) |id| {
        var err: vow.DestroyImageError = undefined;
        gpu.destroyImage(&err, id, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.DestroyDeviceError = undefined;
        gpu.destroyDevice(&err, .{ .millis = device_timeout_ms }) catch
            errExit("vow error: {f}", .{err});
    }
    gpu.deinit(.default);
    validation.check(&failValidation);
    validation.stop();
}

fn failValidation() noreturn {
    errExit("sop broke Vulkan's rules", .{});
}

fn solidPush(color: [4]f32, positions: [3][2]f32) SolidPush {
    return .{ .colors = @splat(color), .positions = positions };
}

fn draw(gpu: *vow.Gpu) []const u8 {
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("sop to draw the image");
    while (!gpu.imageDrawn(.main)) {
        if (gpu.imageFailure(.main)) |failure| errExit("vow error: {f}", .{failure});
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{e}),
        }
        {
            var err: vow.DispatchError = undefined;
            gpu.dispatch(&err) catch errExit("vow error: {f}", .{err});
        }
    }
    return gpu.imagePixels(.main);
}

/// stripes is red then blue, drawn over the image with u from 0 at the left
/// to 2 at the right, so each address mode reads its own texel at u 1.25 and
/// 1.75. Each 1x1 texture is drawn over the whole image. An srgb texel of 188
/// decodes to 0.503, which the UNORM image stores as 128.
fn checkTextures(gpu: *vow.Gpu) void {
    const texels = gpu.buffer(.{ .app = .texels });
    const Texel = struct { texture: vow.TextureId, bytes: []const u8, expected: [4]u8 };
    const formats = [_]Texel{
        .{
            .texture = .{ .app = .bgra8_unorm },
            .bytes = &.{ 10, 20, 30, 255 },
            .expected = .{ 10, 20, 30, 255 },
        },
        .{ .texture = .{ .app = .r8_unorm }, .bytes = &.{128}, .expected = .{ 0, 0, 128, 255 } },
        .{
            .texture = .{ .app = .rgba8_unorm },
            .bytes = &.{ 10, 20, 30, 40 },
            .expected = .{ 30, 20, 10, 40 },
        },
        .{
            .texture = .{ .app = .rg8_unorm },
            .bytes = &.{ 64, 200 },
            .expected = .{ 0, 200, 64, 255 },
        },
        .{
            .texture = .{ .app = .bgra8_srgb },
            .bytes = &.{ 188, 0, 255, 128 },
            .expected = .{ 128, 0, 255, 128 },
        },
        .{
            .texture = .{ .app = .rgba8_srgb },
            .bytes = &.{ 188, 0, 255, 128 },
            .expected = .{ 255, 0, 128, 128 },
        },
    };
    const stripes = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 255 };
    @memcpy(texels[0..stripes.len], &stripes);
    for (&formats, 1..) |*texel, slot| {
        @memcpy(texels[slot * texel_stride ..][0..texel.bytes.len], texel.bytes);
    }

    var frame = gpu.beginImageFrame(.main);
    frame.upload(.{
        .buffer = .{ .app = .texels },
        .offset = 0,
        .texture = .{ .app = .stripes },
    });
    for (&formats, 1..) |*texel, slot| frame.upload(.{
        .buffer = .{ .app = .texels },
        .offset = @intCast(slot * texel_stride),
        .texture = texel.texture,
    });
    frame.pass(.{ .clear = .{ 0, 0, 0, 1 } });
    _ = draw(gpu);

    const red_texel = [4]u8{ 0, 0, 255, 255 };
    const blue_texel = [4]u8{ 255, 0, 0, 255 };
    const Mode = struct { sampler: vow.SamplerId, at_1_25: [4]u8, at_1_75: [4]u8 };
    for ([_]Mode{
        .{ .sampler = .{ .app = .clamp_to_edge }, .at_1_25 = blue_texel, .at_1_75 = blue_texel },
        .{ .sampler = .{ .app = .repeat }, .at_1_25 = red_texel, .at_1_75 = blue_texel },
        .{
            .sampler = .{ .app = .mirrored_repeat },
            .at_1_25 = blue_texel,
            .at_1_75 = red_texel,
        },
    }) |mode| {
        frame = gpu.beginImageFrame(.main);
        frame.pass(.{ .clear = .{ 0, 0, 0, 1 } });
        frame.draw(.{ .app = .textured }, .{
            .push = .{
                .positions = whole,
                .uvs = .{ .{ 0, 0 }, .{ 4, 0 }, .{ 0, 4 } },
                .texture = vow.textureIndex(.{ .app = .stripes }),
                .sampler = vow.samplerIndex(mode.sampler),
            },
            .vertex_count = 3,
        });
        const pixels = draw(gpu);
        const name = @tagName(mode.sampler.app);
        // u is 2 * (x + 0.5) / width
        check(pixels, name, .{ .x = 8, .y = 2 }, red_texel);
        check(pixels, name, .{ .x = 24, .y = 2 }, blue_texel);
        check(pixels, name, .{ .x = 40, .y = 2 }, mode.at_1_25);
        check(pixels, name, .{ .x = 56, .y = 2 }, mode.at_1_75);
    }

    for (&formats) |*texel| {
        frame = gpu.beginImageFrame(.main);
        frame.pass(.{ .clear = .{ 0, 0, 0, 1 } });
        frame.draw(.{ .app = .textured }, .{
            .push = .{
                .positions = whole,
                .uvs = .{ .{ 0, 0 }, .{ 2, 0 }, .{ 0, 2 } },
                .texture = vow.textureIndex(texel.texture),
                .sampler = vow.samplerIndex(.{ .app = .clamp_to_edge }),
            },
            .vertex_count = 3,
        });
        check(draw(gpu), @tagName(texel.texture.app), in_top_left, texel.expected);
    }
}

/// The app's poll sees the drawn event, then createImage takes it, so dispatch
/// has nothing to read. It has to return at once, not wait out its timeout
/// and kill sop as stuck.
fn checkTooLarge(gpu: *vow.Gpu) void {
    var err: vow.CreateImageError = undefined;
    if (gpu.createImage(&err, .other, 32768, 32768, .default)) {
        errExit("createImage of 32768x32768 succeeded", .{});
    } else |_| if (err.kind != .too_large) errExit("vow error: {f}", .{err});
}

/// An image wider than any device's maxImageDimension2D, which fits in vow's
/// shared memory.
fn checkOverDeviceLimit(gpu: *vow.Gpu) void {
    var err: vow.CreateImageError = undefined;
    if (gpu.createImage(&err, .other, 65535, 1, .default)) {
        errExit("createImage of 65535x1 succeeded", .{});
    } else |_| {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "{f}", .{&err}) catch unreachable;
        if (err.kind != .too_large or
            std.mem.indexOf(u8, message, "65535x1 is over the device's maxImageDimension2D of ") == null)
        {
            errExit("createImage of 65535x1: {s}", .{message});
        }
    }
}

fn checkDispatchAfterTaken(gpu: *vow.Gpu) void {
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    deadline.waitFor("sop's image_drawn event, which the next call takes");
    var fds = [_]std.os.linux.pollfd{
        .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    switch (linux.poll(&fds, -1)) {
        .ready => {},
        .errno => |e| errExit("poll failed, errno {d}", .{e}),
    }
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .other, width, height, .default) catch errExit("vow error: {f}", .{err});
    }
    if (!gpu.imageDrawn(.main)) errExit("createImage didn't take the drawn event", .{});
    var err: vow.DispatchError = undefined;
    gpu.dispatch(&err) catch
        errExit("dispatch with nothing to read failed: {f}", .{err});
}

/// Within 1 of expected, since 0.5 can round either way.
fn check(pixels: []const u8, frame: []const u8, point: Point, expected: [4]u8) void {
    const actual = pixels[(point.y * width + point.x) * 4 ..][0..4];
    for (actual, expected) |a, e| if (@max(a, e) - @min(a, e) > 1) errExit(
        "the {s} frame's pixel at {d},{d} is BGRA {any}, not {any}",
        .{ frame, point.x, point.y, actual.*, expected },
    );
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [deadline.max_message_size]u8 = undefined;
    deadline.fail(deadline.formatMessage(&buffer, format, args), &sop_log.print);
}

const std = @import("std");
const test_validation = @import("validation");
const deadline = @import("deadline");
const linux = @import("linux");
const sop_log = @import("sop_log");
const devices = @import("devices").Devices(vow, &sop_log.print);
