//! Starts sop on whatever libc the system has, for CI's containers of other
//! distributions: Gpu.init, loadVulkan and the device list. With a device
//! that's missing nothing, it creates it, draws a triangle over a clear into
//! an image, and checks two pixels. The argument "list" stops after the
//! device list and requires only that Vulkan lists a device, for systems
//! whose drivers are older than Vulkan 1.3. The arguments "crash" and the
//! test layer's directory, with the layer built for the system's libc,
//! crash sop in the layer's vkCreateDevice instead, and check that sop's
//! stack shows its source.

const vow = @import("vow_template").configure(.{
    .ImageId = enum { main },
    .ModuleId = enum { app },
}, .{
    .application_name = "libc",
    .application_version = 0,
    .images = .{ .main = .{ .max_passes = 1, .max_draws = 1 } },
    .modules = .{ .app = .{
        .pipelines = &.{.{
            .name = "solid",
            .Push = SolidPush,
            .vertex_spirv = @embedFile("solid.vert.spv"),
            .fragment_spirv = @embedFile("solid.frag.spv"),
        }},
    } },
});

const SolidPush = extern struct {
    colors: [3][4]f32,
    positions: [3][2]f32,
};

const width = 16;
const height = 16;
const device_timeout_ms = 60_000;

pub fn main(init: std.process.Init.Minimal) void {
    deadline.start(.{ .on_expire = sop_log.print });
    var args = init.args.iterate();
    _ = args.skip();
    const mode: Mode = if (args.next()) |arg| mode: {
        if (std.mem.eql(u8, arg, "list")) break :mode .list;
        if (std.mem.eql(u8, arg, "crash")) break :mode .{
            .crash = args.next() orelse errExit("no test layer directory after crash", .{}),
        };
        errExit("unknown argument '{s}'", .{arg});
    } else .draw;
    if (args.next()) |extra| errExit("extra argument '{s}'", .{extra});
    if (sop_log.create()) |e| errExit("memfd_create failed, errno {d}", .{@backingInt(e)});
    var sop_read_buffer: [vow.Gpu.sop_read_buffer_size]u8 = undefined;
    var sop_write_buffer: [vow.Gpu.sop_write_buffer_size]u8 = undefined;
    var gpu = blk: {
        var err: vow.InitError = undefined;
        break :blk vow.Gpu.init(&err, .{
            .environ = switch (mode) {
                .draw, .list => init.environ,
                .crash => |layer_dir| environ: {
                    control = .listen(&sop_log.print);
                    break :environ control.environ(init.environ, layer_dir);
                },
            },
            .display = .headless,
            .sop_stderr = .{ .fd = sop_log.fd() },
            .sop_log_level = .info,
            .sop_read_buffer = &sop_read_buffer,
            .sop_write_buffer = &sop_write_buffer,
        }) catch errExit("vow error: {f}", .{err});
    };
    {
        var err: vow.LoadVulkanError = undefined;
        gpu.loadVulkan(&err, .{ .millis = device_timeout_ms }) catch
            errExit("vow error: {f}", .{err});
    }
    const device_count = blk: {
        var err: vow.AllocDeviceListError = undefined;
        break :blk gpu.allocDeviceList(&err, .default) catch errExit("vow error: {f}", .{&err});
    };
    if (device_count == 0) errExit("Vulkan lists no device", .{});
    var usable: ?u32 = null;
    for (0..device_count) |index| {
        var err: vow.ReadDeviceError = undefined;
        const device = gpu.readDevice(&err, .default) catch errExit("vow error: {f}", .{err});
        std.log.info("device {d}: {s}, Vulkan {d}.{d}, missing {t}", .{
            index,
            std.mem.sliceTo(&device.name, 0),
            device.api_version >> 22,
            (device.api_version >> 12) & 0x3ff,
            device.missing,
        });
        if (device.missing == .nothing and usable == null) usable = @intCast(index);
    }
    const index = switch (mode) {
        .list => {
            gpu.deinit(.default);
            return;
        },
        .crash => {
            checkCrash(&gpu, usable orelse errExit("no device is missing nothing", .{}));
            return;
        },
        .draw => usable orelse errExit("no device is missing nothing", .{}),
    };
    {
        var err: vow.CreateDeviceError = undefined;
        gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms }) catch
            errExit("vow error: {f}", .{&err});
    }
    {
        var err: vow.DeallocDeviceListError = undefined;
        gpu.deallocDeviceList(&err, .default) catch errExit("vow error: {f}", .{err});
    }
    {
        var err: vow.CreateImageError = undefined;
        gpu.createImage(&err, .main, width, height, .default) catch errExit("vow error: {f}", .{err});
    }
    const frame = gpu.beginImageFrame(.main);
    frame.pass(.{ .clear = .{ 0, 0, 1, 1 } });
    // red over the top left half
    frame.draw(.{ .app = .solid }, .{
        .push = .{
            .colors = @splat(.{ 1, 0, 0, 1 }),
            .positions = .{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 } },
        },
        .vertex_count = 3,
    });
    {
        var err: vow.DrawImageError = undefined;
        gpu.drawImage(&err, .main, .{}, .default) catch errExit("vow error: {f}", .{err});
    }
    while (!gpu.imageDrawn(.main)) {
        if (gpu.imageFailure(.main)) |failure| errExit("vow error: {f}", .{failure});
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = gpu.fd(), .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        switch (linux.poll(&fds, -1)) {
            .ready => {},
            .errno => |e| errExit("poll failed, errno {d}", .{e}),
        }
        var err: vow.DispatchError = undefined;
        gpu.dispatch(&err) catch errExit("vow error: {f}", .{err});
    }
    const pixels = gpu.imagePixels(.main);
    // BGRA
    check(pixels, 1, 1, .{ 0, 0, 255, 255 });
    check(pixels, width - 2, height - 2, .{ 255, 0, 0, 255 });
    gpu.deinit(.default);
}

/// sop crashing in the test layer's vkCreateDevice. std finds the source of
/// sop's code through the main program's name, which on musl is the path of
/// the fd vow runs sop from, closed by then.
fn checkCrash(gpu: *vow.Gpu, index: u32) void {
    control.accept();
    control.crashNext("vkCreateDevice");
    deadline.waitFor("createDevice to fail with sop crashed");
    {
        var err: vow.CreateDeviceError = undefined;
        if (gpu.createDevice(&err, index, &.{}, .{}, .{ .millis = device_timeout_ms })) {
            errExit("createDevice succeeded with sop crashed in vkCreateDevice", .{});
        } else |_| if (err.kind != .sop_exited) errExit("vow error: {f}", .{&err});
    }
    var buffer: [64 * 1024]u8 = undefined;
    const log = switch (linux.preadAll(sop_log.fd(), &buffer, 0)) {
        .full => errExit("sop's log is over {d} bytes", .{buffer.len}),
        .eof => |size| buffer[0..size],
        .fail => |failure| errExit("read of sop's log failed, errno {d}", .{
            @backingInt(failure.errno),
        }),
    };
    const header = "the words in sop's code, with their source:\n";
    const header_index = std.mem.indexOf(u8, log, header) orelse
        errExit("sop's log after its crash has no source for the words in its code", .{});
    if (std.mem.indexOf(u8, log[header_index + header.len ..], "/sop/sop.zig:") == null) errExit(
        "sop's stack after its crash names none of sop's source",
        .{},
    );
    gpu.deinit(.default);
}

fn check(pixels: []const u8, x: u32, y: u32, expected: [4]u8) void {
    const actual = pixels[(y * width + x) * 4 ..][0..4];
    if (!std.mem.eql(u8, actual, &expected)) errExit(
        "pixel at {d},{d} is {any}, not {any}",
        .{ x, y, actual.*, expected },
    );
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    sop_log.print();
    sop_log.printLayerExits();
    std.log.err(format, args);
    std.process.exit(1);
}

const Mode = union(enum) {
    draw,
    list,
    /// The test layer's directory.
    crash: []const u8,
};

var control: layer_control.Control = undefined;

const std = @import("std");
const deadline = @import("deadline");
const layer_control = @import("layer_control");
const linux = @import("linux");
const sop_log = @import("sop_log");
