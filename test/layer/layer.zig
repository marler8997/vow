//! A Vulkan layer that stands in for a driver that hangs or fails, so tests
//! inject faults where real ones happen without changing sop. It wraps every
//! instance and device command, and on the test's command, the next call of
//! one hangs, fails, or says it came, and the next vkQueueSubmit can submit
//! work the GPU doesn't finish until the test unstalls it. It's next to the
//! driver, below any other layer.
//!
//! sop creates one instance and at most one device at a time, so the layer
//! keeps one table of the next layer's commands for each.

const instance_commands = @typeInfo(vk.InstanceDispatch).@"struct";
const device_commands = @typeInfo(vk.DeviceDispatch).@"struct";
const InstanceCommand = std.meta.FieldEnum(vk.InstanceDispatch);
const DeviceCommand = std.meta.FieldEnum(vk.DeviceDispatch);

var next_instance_commands: [instance_commands.field_names.len]?*const anyopaque = @splat(null);
var next_device_commands: [device_commands.field_names.len]?*const anyopaque = @splat(null);
var next_get_instance_proc_addr: ?vk.PfnGetInstanceProcAddr = null;
var created_instance: ?vk.Instance = null;
var created_device: ?vk.Device = null;
var next_get_device_proc_addr: ?vk.PfnGetDeviceProcAddr = null;

/// The test's socket, connected when the loader loads the layer.
var control: ?std.os.linux.fd_t = null;

const at_load: *const fn () callconv(.c) void linksection(".init_array") = &atLoad;
comptime {
    @export(&at_load, .{ .name = "vow_test_at_load" });
}

fn atLoad() callconv(.c) void {
    const value = std.mem.span(std.c.getenv(layer_control.at_load_variable) orelse return);
    switch (std.meta.stringToEnum(layer_control.AtLoad, value) orelse
        exit("{s} is '{s}'", .{ layer_control.at_load_variable, value })) {
        .thread => {
            var thread: std.c.pthread_t = undefined;
            switch (std.c.pthread_create(&thread, null, &threadAtLoadStart, null)) {
                .SUCCESS => {},
                else => |e| exit("pthread_create at load failed, errno {d}", .{@backingInt(e)}),
            }
            switch (std.c.pthread_join(thread, null)) {
                .SUCCESS => {},
                else => |e| exit("pthread_join at load failed, errno {d}", .{@backingInt(e)}),
            }
        },
        .interrupt => {
            var blocked: std.os.linux.sigset_t = undefined;
            switch (std.os.linux.errno(std.os.linux.sigprocmask(
                std.os.linux.SIG.BLOCK,
                null,
                &blocked,
            ))) {
                .SUCCESS => {},
                else => |e| exit("sigprocmask at load failed, errno {d}", .{@backingInt(e)}),
            }
            if (!std.os.linux.sigismember(&blocked, .INT)) exit("SIGINT isn't blocked at load", .{});
            const pid = std.os.linux.getpid();
            switch (std.os.linux.errno(std.os.linux.tgkill(pid, pid, .INT))) {
                .SUCCESS => {},
                else => |e| exit("tgkill at load failed, errno {d}", .{@backingInt(e)}),
            }
        },
        // sop keeps the connection when it loads Vulkan
        .hang => {
            connect();
            hanging.store(1, .monotonic);
            hang("load", false);
        },
    }
}

fn threadAtLoadStart(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    return arg;
}
/// Taken by sop's threads that call Vulkan and by the reader thread, which
/// reads commands while sop makes no call, as when it waits on a stalled
/// submit. It guards pending, closed, stalls, device_lost, unmappable_memory,
/// and created_device after vkCreateDevice.
var lock: std.atomic.Value(bool) = .init(false);
/// From a call the test failed with VK_ERROR_DEVICE_LOST until vkDestroyDevice:
/// a lost device stays lost, so the calls in lost_device_calls fail too, and
/// the validation layer, which then skips its own waits, sees a consistent
/// device. Each of those calls first waits for the driver to finish the work
/// submitted before, since a lost device runs nothing, and sop frees what that
/// work uses once a wait returns.
var device_lost = false;
/// The device's calls the spec lets return VK_ERROR_DEVICE_LOST.
const lost_device_calls = [_][]const u8{
    "vkQueueSubmit",
    "vkQueueSubmit2",
    "vkQueueBindSparse",
    "vkQueueWaitIdle",
    "vkDeviceWaitIdle",
    "vkWaitForFences",
    "vkGetFenceStatus",
    "vkGetEventStatus",
    "vkWaitSemaphores",
    "vkGetSemaphoreCounterValue",
    "vkGetQueryPoolResults",
};
/// From the allocation an unmappable_export command took, until sop gets its
/// fd or destroys the device.
var unmappable_memory: ?vk.DeviceMemory = null;
var pending: [8]layer_control.Command = undefined;
var pending_count: usize = 0;
/// The test closed its socket, so there are no more commands.
var closed = false;
/// 1 while a call hangs, until the test's unstall: a futex word.
var hanging: std.atomic.Value(u32) = .init(0);
/// The timeline semaphores stalled submits wait on, signaled at unstall and
/// destroyed with the device.
var stalls: [8]struct { semaphore: vk.Semaphore, signaled: bool } = undefined;
var stall_count: usize = 0;
/// Counts sop's exports that start and return while a stall is pending, odd
/// while one is in the driver: a futex word.
var stalled_exports: std.atomic.Value(u32) = .init(0);
/// Longer than an export that doesn't wait for the GPU takes, and shorter than
/// vow's request timeout, so the check's error comes before vow's.
const stalled_export_timeout_ms = 1000;

const NegotiateLayerInterface = extern struct {
    s_type: u32,
    p_next: ?*anyopaque,
    loader_layer_interface_version: u32,
    get_instance_proc_addr: ?vk.PfnGetInstanceProcAddr,
    get_device_proc_addr: ?vk.PfnGetDeviceProcAddr,
    get_physical_device_proc_addr: ?*const anyopaque,
};
const layer_negotiate_interface_struct = 1;

// From the loader's vk_layer.h, which the bindings don't have.
const layer_link_info = 0;
const LayerInstanceLink = extern struct {
    next: ?*LayerInstanceLink,
    get_instance_proc_addr: vk.PfnGetInstanceProcAddr,
    get_physical_device_proc_addr: ?*const anyopaque,
};
const LayerInstanceCreateInfo = extern struct {
    s_type: vk.StructureType,
    p_next: ?*const anyopaque,
    function: u32,
    u: extern union { layer_info: ?*LayerInstanceLink, layer_device: [2]?*const anyopaque },
};
const LayerDeviceLink = extern struct {
    next: ?*LayerDeviceLink,
    get_instance_proc_addr: vk.PfnGetInstanceProcAddr,
    get_device_proc_addr: vk.PfnGetDeviceProcAddr,
};
const LayerDeviceCreateInfo = extern struct {
    s_type: vk.StructureType,
    p_next: ?*const anyopaque,
    function: u32,
    u: extern union { layer_info: ?*LayerDeviceLink, set_device_loader_data: ?*const anyopaque },
};
const BaseStructure = extern struct {
    s_type: vk.StructureType,
    p_next: ?*const anyopaque,
};

export fn vkNegotiateLoaderLayerInterfaceVersion(
    interface: *NegotiateLayerInterface,
) callconv(vk.vulkan_call_conv) vk.Result {
    if (interface.s_type != layer_negotiate_interface_struct) {
        exit("the loader negotiated with struct type {d}", .{interface.s_type});
    }
    if (interface.loader_layer_interface_version < 2) {
        exit("the loader's layer interface is version {d}, not 2", .{
            interface.loader_layer_interface_version,
        });
    }
    interface.loader_layer_interface_version = 2;
    interface.get_instance_proc_addr = &getInstanceProcAddr;
    interface.get_device_proc_addr = &getDeviceProcAddr;
    interface.get_physical_device_proc_addr = null;
    if (control == null) connect();
    return .success;
}

fn getInstanceProcAddr(
    instance: ?vk.Instance,
    name_ptr: [*:0]const u8,
) callconv(vk.vulkan_call_conv) vk.PfnVoidFunction {
    const name = std.mem.span(name_ptr);
    if (std.mem.eql(u8, name, "vkGetInstanceProcAddr")) return @ptrCast(&getInstanceProcAddr);
    if (std.mem.eql(u8, name, "vkGetDeviceProcAddr")) return @ptrCast(&getDeviceProcAddr);
    if (std.mem.eql(u8, name, "vkCreateInstance")) return @ptrCast(&createInstance);
    if (std.mem.eql(u8, name, "vkCreateDevice")) return @ptrCast(&createDevice);
    const next_proc_addr = next_get_instance_proc_addr orelse return null;
    const next = next_proc_addr(instance, name_ptr) orelse return null;
    // a device command from here is the loader's trampoline, which would come
    // back to this layer
    const command = std.meta.stringToEnum(InstanceCommand, name) orelse return next;
    next_instance_commands[@backingInt(command)] = next;
    return instance_wrappers[@backingInt(command)];
}

fn getDeviceProcAddr(
    device: vk.Device,
    name_ptr: [*:0]const u8,
) callconv(vk.vulkan_call_conv) vk.PfnVoidFunction {
    const name = std.mem.span(name_ptr);
    if (std.mem.eql(u8, name, "vkGetDeviceProcAddr")) return @ptrCast(&getDeviceProcAddr);
    const next = next_get_device_proc_addr.?(device, name_ptr) orelse return null;
    const command = std.meta.stringToEnum(DeviceCommand, name) orelse return next;
    next_device_commands[@backingInt(command)] = next;
    return switch (command) {
        .vkQueueSubmit => @ptrCast(&queueSubmit),
        .vkDestroyDevice => @ptrCast(&destroyDevice),
        .vkGetSemaphoreFdKHR => @ptrCast(&getSemaphoreFd),
        .vkAllocateMemory => @ptrCast(&allocateMemory),
        .vkGetMemoryFdKHR => @ptrCast(&getMemoryFd),
        else => device_wrappers[@backingInt(command)],
    };
}

fn createInstance(
    create_info: *const vk.InstanceCreateInfo,
    allocator: ?*const vk.AllocationCallbacks,
    instance: *vk.Instance,
) callconv(vk.vulkan_call_conv) vk.Result {
    switch (enter("vkCreateInstance", .{ .returns_result = true })) {
        .call => {},
        .fail => |result| return result,
        .stall => notSubmit("vkCreateInstance"),
        .unmappable_export => unreachable,
    }
    const link_info: *LayerInstanceCreateInfo = @ptrCast(@alignCast(@constCast(
        findLinkInfo(create_info.p_next, .loader_instance_create_info) orelse
            exit("vkCreateInstance had no link to the next layer", .{}),
    )));
    const link = link_info.u.layer_info.?;
    next_get_instance_proc_addr = link.get_instance_proc_addr;
    link_info.u.layer_info = link.next;
    const next: vk.PfnCreateInstance = @ptrCast(
        link.get_instance_proc_addr(null, "vkCreateInstance") orelse
            exit("the next layer has no vkCreateInstance", .{}),
    );
    const result = next(create_info, allocator, instance);
    if (result == .success) created_instance = instance.*;
    return result;
}

fn createDevice(
    physical_device: vk.PhysicalDevice,
    create_info: *const vk.DeviceCreateInfo,
    allocator: ?*const vk.AllocationCallbacks,
    device: *vk.Device,
) callconv(vk.vulkan_call_conv) vk.Result {
    switch (enter("vkCreateDevice", .{ .returns_result = true })) {
        .call => {},
        .fail => |result| return result,
        .stall => notSubmit("vkCreateDevice"),
        .unmappable_export => unreachable,
    }
    const link_info: *LayerDeviceCreateInfo = @ptrCast(@alignCast(@constCast(
        findLinkInfo(create_info.p_next, .loader_device_create_info) orelse
            exit("vkCreateDevice had no link to the next layer", .{}),
    )));
    const link = link_info.u.layer_info.?;
    link_info.u.layer_info = link.next;
    const next: vk.PfnCreateDevice = @ptrCast(link.get_instance_proc_addr(
        created_instance.?,
        "vkCreateDevice",
    ) orelse exit("the next layer has no vkCreateDevice", .{}));
    // for stalls, which sop's createDevice doesn't ask for itself
    const features: *vk.PhysicalDeviceVulkan12Features = @ptrCast(@alignCast(@constCast(
        findStructure(create_info.p_next, .physical_device_vulkan_1_2_features) orelse
            exit("vkCreateDevice had no Vulkan 1.2 features for timeline semaphores", .{}),
    )));
    features.timeline_semaphore = .true;
    const result = next(physical_device, create_info, allocator, device);
    if (result == .success) {
        next_get_device_proc_addr = link.get_device_proc_addr;
        acquire();
        created_device = device.*;
        release();
    }
    return result;
}

fn findStructure(chain: ?*const anyopaque, s_type: vk.StructureType) ?*const anyopaque {
    var next = chain;
    while (next) |structure| {
        const base: *const BaseStructure = @ptrCast(@alignCast(structure));
        if (base.s_type == s_type) return structure;
        next = base.p_next;
    }
    return null;
}

/// Of the one batch sop submits: with stall, it first waits on a timeline
/// semaphore that the test's unstall signals.
fn queueSubmit(
    queue: vk.Queue,
    submit_count: u32,
    submits: ?[*]const vk.SubmitInfo,
    fence: vk.Fence,
) callconv(vk.vulkan_call_conv) vk.Result {
    const next: vk.PfnQueueSubmit = @ptrCast(next_device_commands[
        @backingInt(DeviceCommand.vkQueueSubmit)
    ].?);
    switch (enter("vkQueueSubmit", .{ .returns_result = true })) {
        .call => return if (deviceLost()) lost() else next(
            queue,
            submit_count,
            submits,
            fence,
        ),
        .fail => |result| return failed(result),
        .stall => {},
        .unmappable_export => unreachable,
    }
    if (submit_count != 1) exit("a stalled vkQueueSubmit has {d} batches, not 1", .{submit_count});
    const batch = submits.?[0];
    if (batch.p_next != null) exit("a stalled vkQueueSubmit's batch has a p_next chain", .{});
    const max_waits = 8;
    if (batch.wait_semaphore_count >= max_waits) {
        exit("a stalled vkQueueSubmit waits on {d} semaphores", .{batch.wait_semaphore_count});
    }
    const device = created_device.?;
    var semaphore: vk.Semaphore = undefined;
    const create_semaphore: vk.PfnCreateSemaphore = @ptrCast(next_get_device_proc_addr.?(
        device,
        "vkCreateSemaphore",
    ).?);
    switch (create_semaphore(device, &.{
        .p_next = &vk.SemaphoreTypeCreateInfo{ .semaphore_type = .timeline, .initial_value = 0 },
    }, null, &semaphore)) {
        .success => {},
        else => |result| exit("vkCreateSemaphore for a stall failed with {d}", .{
            @backingInt(result),
        }),
    }
    acquire();
    if (stall_count == stalls.len) exit("the test stalled over {d} submits", .{stalls.len});
    stalls[stall_count] = .{ .semaphore = semaphore, .signaled = false };
    stall_count += 1;
    release();
    const count = batch.wait_semaphore_count;
    var waits: [max_waits]vk.Semaphore = undefined;
    var stages: [max_waits]vk.PipelineStageFlags = undefined;
    // binary semaphores ignore their values
    var values: [max_waits]u64 = @splat(0);
    if (count != 0) {
        @memcpy(waits[0..count], batch.p_wait_semaphores.?[0..count]);
        @memcpy(stages[0..count], batch.p_wait_dst_stage_mask.?[0..count]);
    }
    waits[count] = semaphore;
    stages[count] = .{ .all_commands = true };
    values[count] = 1;
    const timeline: vk.TimelineSemaphoreSubmitInfo = .{
        .wait_semaphore_value_count = count + 1,
        .p_wait_semaphore_values = &values,
    };
    var stalled = batch;
    stalled.p_next = &timeline;
    stalled.wait_semaphore_count = count + 1;
    stalled.p_wait_semaphores = &waits;
    stalled.p_wait_dst_stage_mask = &stages;
    const result = next(queue, 1, @ptrCast(&stalled), fence);
    answer(.stalled, "vkQueueSubmit");
    return result;
}

/// Checks that the driver can stall: an export of a sync file while a stall
/// is pending must return before the GPU does the stalled work. Mesa's drivers
/// hold back a batch that waits on a semaphore nothing has signaled, and their
/// export waits until that batch reaches the GPU, which is at the unstall.
fn getSemaphoreFd(
    device: vk.Device,
    get_fd_info: *const vk.SemaphoreGetFdInfoKHR,
    fd: *c_int,
) callconv(vk.vulkan_call_conv) vk.Result {
    const next: vk.PfnGetSemaphoreFdKHR = @ptrCast(next_device_commands[
        @backingInt(DeviceCommand.vkGetSemaphoreFdKHR)
    ].?);
    switch (enter("vkGetSemaphoreFdKHR", .{ .returns_result = true })) {
        .call => {},
        .fail => |result| return result,
        .stall => notSubmit("vkGetSemaphoreFdKHR"),
        .unmappable_export => unreachable,
    }
    acquire();
    const stalled = for (stalls[0..stall_count]) |stall| {
        if (!stall.signaled) break true;
    } else false;
    release();
    if (!stalled) return next(device, get_fd_info, fd);
    const started = stalled_exports.fetchAdd(1, .monotonic) + 1;
    if (started % 2 == 0) exit("sop exported two sync files at once with a stall pending", .{});
    startThread(&watchStalledExport, @ptrFromInt(started));
    const result = next(device, get_fd_info, fd);
    _ = stalled_exports.fetchAdd(1, .monotonic);
    const rc = std.os.linux.futex_3arg(
        &stalled_exports.raw,
        .{ .cmd = .WAKE, .private = true },
        1,
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| exit("futex wake failed, errno {d}", .{@backingInt(e)}),
    }
    return result;
}

fn allocateMemory(
    device: vk.Device,
    allocate_info: *const vk.MemoryAllocateInfo,
    allocator: ?*const vk.AllocationCallbacks,
    memory: *vk.DeviceMemory,
) callconv(vk.vulkan_call_conv) vk.Result {
    const next: vk.PfnAllocateMemory = @ptrCast(next_device_commands[
        @backingInt(DeviceCommand.vkAllocateMemory)
    ].?);
    var flags: ?vk.MemoryAllocateFlagsInfo = null;
    var exports = false;
    var imports_host = false;
    var uncopied: ?vk.StructureType = null;
    var chain = allocate_info.p_next;
    while (chain) |structure| {
        const base: *const BaseStructure = @ptrCast(@alignCast(structure));
        switch (base.s_type) {
            .memory_allocate_flags_info => flags = @as(
                *const vk.MemoryAllocateFlagsInfo,
                @ptrCast(@alignCast(structure)),
            ).*,
            .export_memory_allocate_info => exports = true,
            .import_memory_host_pointer_info_ext => {
                imports_host = true;
                uncopied = base.s_type;
            },
            else => uncopied = base.s_type,
        }
        chain = base.p_next;
    }
    switch (enter("vkAllocateMemory", .{
        .returns_result = true,
        .exports = exports,
        .imports_host = imports_host,
    })) {
        .call => return next(device, allocate_info, allocator, memory),
        .fail => |result| {
            memory.* = @fromBackingInt(stale_handle);
            return result;
        },
        .stall => notSubmit("vkAllocateMemory"),
        .unmappable_export => {},
    }
    if (uncopied) |s_type| exit(
        "the vkAllocateMemory for an unmappable export has a structure of type {d}, " ++
            "which the layer doesn't copy",
        .{@backingInt(s_type)},
    );
    var unexported = allocate_info.*;
    unexported.p_next = null;
    if (flags) |*f| {
        f.p_next = null;
        unexported.p_next = f;
    }
    const result = next(device, &unexported, allocator, memory);
    if (result == .success) {
        acquire();
        unmappable_memory = memory.*;
        release();
    }
    return result;
}

fn getMemoryFd(
    device: vk.Device,
    get_fd_info: *const vk.MemoryGetFdInfoKHR,
    fd: *c_int,
) callconv(vk.vulkan_call_conv) vk.Result {
    switch (enter("vkGetMemoryFdKHR", .{ .returns_result = true })) {
        .call => {},
        .fail => |result| return result,
        .stall => notSubmit("vkGetMemoryFdKHR"),
        .unmappable_export => unreachable,
    }
    acquire();
    const unmappable = unmappable_memory == get_fd_info.memory;
    if (unmappable) unmappable_memory = null;
    release();
    if (!unmappable) {
        const next: vk.PfnGetMemoryFdKHR = @ptrCast(next_device_commands[
            @backingInt(DeviceCommand.vkGetMemoryFdKHR)
        ].?);
        return next(device, get_fd_info, fd);
    }
    var pipe: [2]i32 = undefined;
    switch (std.os.linux.errno(std.os.linux.pipe2(&pipe, .{ .CLOEXEC = true }))) {
        .SUCCESS => {},
        else => |e| exit("pipe2 failed, errno {d}", .{@backingInt(e)}),
    }
    switch (std.os.linux.errno(std.os.linux.close(pipe[1]))) {
        .SUCCESS => {},
        else => |e| exit("close of a pipe failed, errno {d}", .{@backingInt(e)}),
    }
    fd.* = pipe[0];
    return .success;
}

/// Ends sop if the export that made stalled_exports started hasn't returned
/// within stalled_export_timeout_ms.
fn watchStalledExport(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const started: u32 = @intCast(@intFromPtr(arg));
    const end = monotonicNs() + stalled_export_timeout_ms * std.time.ns_per_ms;
    while (stalled_exports.load(.monotonic) == started) {
        const now = monotonicNs();
        if (now >= end) exit(
            "vkGetSemaphoreFdKHR hasn't returned within {d} ms of its call with a stall " ++
                "pending. This driver holds back a submit that waits on a semaphore " ++
                "nothing has signaled, and its export of the submit's sync file waits " ++
                "for that submit, so the test layer can't stall GPU work on it. Build " ++
                "the tests with -Dskip-gpu-stalls to skip the cases that stall.",
            .{stalled_export_timeout_ms},
        );
        const remaining: std.os.linux.timespec = .{
            .sec = @intCast((end - now) / std.time.ns_per_s),
            .nsec = @intCast((end - now) % std.time.ns_per_s),
        };
        const wait: std.os.linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
        const rc = std.os.linux.futex_4arg(&stalled_exports.raw, wait, started, &remaining);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS, .AGAIN, .INTR, .TIMEDOUT => {},
            else => |e| exit("futex wait failed, errno {d}", .{@backingInt(e)}),
        }
    }
    return null;
}

fn monotonicNs() u64 {
    var now: std.os.linux.timespec = undefined;
    switch (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &now))) {
        .SUCCESS => {},
        else => |e| exit("clock_gettime failed, errno {d}", .{@backingInt(e)}),
    }
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

/// Destroys the stalls' semaphores first, which the device's work is done
/// with, as sop waits for it before.
fn destroyDevice(
    device: ?vk.Device,
    allocator: ?*const vk.AllocationCallbacks,
) callconv(vk.vulkan_call_conv) void {
    switch (enter("vkDestroyDevice", .{ .returns_result = false })) {
        .call => {},
        .fail => unreachable,
        .stall => notSubmit("vkDestroyDevice"),
        .unmappable_export => unreachable,
    }
    const destroy_semaphore: vk.PfnDestroySemaphore = @ptrCast(next_get_device_proc_addr.?(
        device.?,
        "vkDestroySemaphore",
    ).?);
    acquire();
    for (stalls[0..stall_count]) |stall| {
        if (!stall.signaled) {
            exit("sop destroyed its device with a stall the test didn't end", .{});
        }
        destroy_semaphore(device.?, stall.semaphore, null);
    }
    stall_count = 0;
    created_device = null;
    device_lost = false;
    unmappable_memory = null;
    release();
    const next: vk.PfnDestroyDevice = @ptrCast(next_device_commands[
        @backingInt(DeviceCommand.vkDestroyDevice)
    ].?);
    next(device, allocator);
}

fn notSubmit(name: []const u8) noreturn {
    exit("the test stalled {s}, which isn't vkQueueSubmit", .{name});
}

fn findLinkInfo(chain: ?*const anyopaque, s_type: vk.StructureType) ?*const anyopaque {
    var next = chain;
    while (next) |structure| {
        const base: *const BaseStructure = @ptrCast(@alignCast(structure));
        // every loader create info shares its layout up to function
        if (base.s_type == s_type and
            @as(*const LayerDeviceCreateInfo, @ptrCast(@alignCast(structure))).function ==
                layer_link_info)
        {
            return structure;
        }
        next = base.p_next;
    }
    return null;
}

const instance_wrappers = wrappers(instance_commands, &next_instance_commands);
const device_wrappers = wrappers(device_commands, &next_device_commands);

fn wrappers(
    comptime commands: std.builtin.Type.Struct,
    comptime next: []const ?*const anyopaque,
) [commands.field_names.len]vk.PfnVoidFunction {
    @setEvalBranchQuota(1_000_000);
    var result: [commands.field_names.len]vk.PfnVoidFunction = undefined;
    for (commands.field_names, commands.field_types, &result, 0..) |name, T, *wrapper, index| {
        const Fn = @typeInfo(@typeInfo(T).optional.child).pointer.child;
        wrapper.* = @ptrCast(&Wrapper(name, Fn, &next[index]).call);
    }
    return result;
}

/// A function of Fn's type that takes the test's command for name, then
/// calls the next layer's.
fn Wrapper(
    comptime name: [:0]const u8,
    comptime Fn: type,
    comptime next: *const ?*const anyopaque,
) type {
    const info = @typeInfo(Fn).@"fn";
    const R = info.return_type.?;
    const cc = info.attrs.@"callconv";
    const P = struct {
        fn at(comptime index: usize) type {
            return info.param_types[index].?;
        }
    }.at;
    const Args = std.meta.ArgsTuple(Fn);
    const forward = struct {
        fn forward(args: Args) R {
            switch (enter(name, .{ .returns_result = R == vk.Result })) {
                .call => {},
                .fail => |result| if (R == vk.Result) {
                    if (comptime createdHandle(name, Args)) |index| args[index].* = @fromBackingInt(stale_handle);
                    return failed(result);
                } else unreachable,
                .stall => notSubmit(name),
                .unmappable_export => unreachable,
            }
            if (comptime losesDevice(name)) if (deviceLost()) return lost();
            if (comptime std.mem.startsWith(u8, name, "vkDestroy") or std.mem.startsWith(u8, name, "vkFree")) {
                inline for (args) |arg| if (@typeInfo(@TypeOf(arg)) == .@"enum" and
                    @backingInt(arg) == stale_handle) exit("{s} of the handle a failed create left", .{name});
            }
            const function: *const Fn = @ptrCast(next.*.?);
            return @call(.auto, function, args);
        }
    }.forward;
    return switch (info.param_types.len) {
        0 => struct {
            fn call() callconv(cc) R {
                return forward(.{});
            }
        },
        1 => struct {
            fn call(a: P(0)) callconv(cc) R {
                return forward(.{a});
            }
        },
        2 => struct {
            fn call(a: P(0), b: P(1)) callconv(cc) R {
                return forward(.{ a, b });
            }
        },
        3 => struct {
            fn call(a: P(0), b: P(1), c: P(2)) callconv(cc) R {
                return forward(.{ a, b, c });
            }
        },
        4 => struct {
            fn call(a: P(0), b: P(1), c: P(2), d: P(3)) callconv(cc) R {
                return forward(.{ a, b, c, d });
            }
        },
        5 => struct {
            fn call(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4)) callconv(cc) R {
                return forward(.{ a, b, c, d, e });
            }
        },
        6 => struct {
            fn call(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4), f: P(5)) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f });
            }
        },
        7 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g });
            }
        },
        8 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h });
            }
        },
        9 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
                i: P(8),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h, i });
            }
        },
        10 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
                i: P(8),
                j: P(9),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h, i, j });
            }
        },
        11 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
                i: P(8),
                j: P(9),
                k: P(10),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h, i, j, k });
            }
        },
        12 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
                i: P(8),
                j: P(9),
                k: P(10),
                l: P(11),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h, i, j, k, l });
            }
        },
        13 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
                i: P(8),
                j: P(9),
                k: P(10),
                l: P(11),
                m: P(12),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h, i, j, k, l, m });
            }
        },
        14 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
                i: P(8),
                j: P(9),
                k: P(10),
                l: P(11),
                m: P(12),
                n: P(13),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h, i, j, k, l, m, n });
            }
        },
        15 => struct {
            fn call(
                a: P(0),
                b: P(1),
                c: P(2),
                d: P(3),
                e: P(4),
                f: P(5),
                g: P(6),
                h: P(7),
                i: P(8),
                j: P(9),
                k: P(10),
                l: P(11),
                m: P(12),
                n: P(13),
                o: P(14),
            ) callconv(cc) R {
                return forward(.{ a, b, c, d, e, f, g, h, i, j, k, l, m, n, o });
            }
        },
        else => @compileError(std.fmt.comptimePrint("{s} has {d} parameters", .{
            name,
            info.param_types.len,
        })),
    };
}

const Action = union(enum) {
    call,
    fail: vk.Result,
    stall,
    unmappable_export,
};

/// Takes the test's commands, and the one for name if there is one: hangs,
/// says the call came, or says how else to take it.
fn enter(name: []const u8, opt: struct {
    returns_result: bool,
    /// The call is a vkAllocateMemory that exports a dma-buf, the only one an
    /// unmappable_export command is for.
    exports: bool = false,
    /// The call is a vkAllocateMemory that imports host memory, the only one
    /// a fail_host_import command is for.
    imports_host: bool = false,
}) Action {
    acquire();
    // the test's command is here, even if the reader thread hasn't taken it,
    // as the test sends it before the request that has sop make this call
    takeCommands();
    const command = for (pending[0..pending_count], 0..) |*command, index| {
        if (!std.mem.eql(u8, std.mem.sliceTo(&command.function, 0), name)) continue;
        if (command.kind == .unmappable_export and !opt.exports) continue;
        if (command.kind == .fail_host_import and !opt.imports_host) continue;
        if (command.skip != 0) {
            command.skip -= 1;
            release();
            return .call;
        }
        const taken = command.*;
        std.mem.copyForwards(
            layer_control.Command,
            pending[index .. pending_count - 1],
            pending[index + 1 .. pending_count],
        );
        pending_count -= 1;
        break taken;
    } else {
        release();
        return .call;
    };
    if (command.kind == .hang or command.kind == .hang_pointing_into or
        command.kind == .close_socket)
    {
        hanging.store(1, .monotonic);
    }
    release();
    switch (command.kind) {
        .hang => {
            hang(name, command.block_signals);
            return .call;
        },
        .hang_in_read => hangInRead(name, &command.path),
        .hang_pointing_into => hangPointingInto(name, &command.path),
        .fail, .fail_host_import => {
            if (!opt.returns_result) {
                exit("the test failed {s}, which returns no VkResult", .{name});
            }
            return .{ .fail = @fromBackingInt(@intCast(command.result)) };
        },
        .stall => return .stall,
        .unmappable_export => return .unmappable_export,
        .report => {
            answer(.called, name);
            return .call;
        },
        .crash => crash(name),
        .crash_on_two_threads => {
            var thread: std.c.pthread_t = undefined;
            switch (std.c.pthread_create(&thread, null, &crashOnceReset, null)) {
                .SUCCESS => {},
                else => |e| exit("pthread_create failed, errno {d}", .{@backingInt(e)}),
            }
            crash(name);
        },
        .overflow => overflow(name, command.guard),
        .exit_with_child => exitWithChild(name, @intCast(command.result)),
        .close_socket => {
            switch (std.os.linux.errno(std.os.linux.close(command.result))) {
                .SUCCESS => {},
                else => |e| exit("close of sop's socket failed, errno {d}", .{@backingInt(e)}),
            }
            hang(name, false);
            return .call;
        },
        .unstall => unreachable,
    }
}

fn crash(name: []const u8) noreturn {
    const code = switch (builtin.cpu.arch) {
        // mov rax, [0x38]
        .x86_64 => [_]u8{ 0x48, 0x8b, 0x04, 0x25, 0x38, 0x00, 0x00, 0x00 },
        // mov x0, #0x38; ldr x0, [x0]
        .aarch64 => [_]u8{ 0x00, 0x07, 0x80, 0xd2, 0x00, 0x00, 0x40, 0xf9 },
        else => @compileError("the crash needs this architecture's code"),
    };
    const fd_rc = std.os.linux.memfd_create("vow-test-crash", std.os.linux.MFD.CLOEXEC);
    const fd: std.os.linux.fd_t = switch (std.os.linux.errno(fd_rc)) {
        .SUCCESS => @intCast(fd_rc),
        else => |e| exit("memfd_create failed, errno {d}", .{@backingInt(e)}),
    };
    const written = std.os.linux.write(fd, &code, code.len);
    switch (std.os.linux.errno(written)) {
        .SUCCESS => if (written != code.len) exit("wrote {d} bytes of the crash's code", .{
            written,
        }),
        else => |e| exit("write of the crash's code failed, errno {d}", .{@backingInt(e)}),
    }
    const rc = std.os.linux.mmap(
        null,
        std.heap.page_size_min,
        .{ .READ = true, .EXEC = true },
        .{ .TYPE = .PRIVATE },
        fd,
        0,
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| exit("mmap of the crash's code failed, errno {d}", .{@backingInt(e)}),
    }
    const function: *const fn () callconv(.c) void = @ptrFromInt(rc);
    function();
    exit("the crash in {s} returned", .{name});
}

fn crashOnceReset(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    _ = arg;
    for (0..1000) |_| {
        var action: std.os.linux.Sigaction = undefined;
        switch (std.os.linux.errno(std.os.linux.sigaction(.SEGV, null, &action))) {
            .SUCCESS => {},
            else => |e| exit("sigaction failed, errno {d}", .{@backingInt(e)}),
        }
        if (action.handler.handler == std.os.linux.SIG.DFL) break;
        switch (std.os.linux.errno(std.os.linux.nanosleep(&.{
            .sec = 0,
            .nsec = std.time.ns_per_ms,
        }, null))) {
            .SUCCESS, .INTR => {},
            else => |e| exit("nanosleep failed, errno {d}", .{@backingInt(e)}),
        }
    }
    crash("the second thread");
}

fn exitWithChild(name: []const u8, code: u8) noreturn {
    const rc = std.os.linux.fork();
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| exit("fork in {s} failed, errno {d}", .{ name, @backingInt(e) }),
    }
    if (rc == 0) {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = control.?, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        while (true) switch (std.os.linux.errno(std.os.linux.poll(&fds, fds.len, 60_000))) {
            .SUCCESS => std.os.linux.exit_group(0),
            .INTR => {},
            else => |e| exit("poll in sop's child failed, errno {d}", .{@backingInt(e)}),
        };
    }
    std.os.linux.exit_group(code);
}

/// sop's crash handler ends sop, and this call with it.
fn overflow(name: []const u8, guard: layer_control.Guard) noreturn {
    var attr: std.c.pthread_attr_t = undefined;
    switch (std.c.pthread_attr_init(&attr)) {
        .SUCCESS => {},
        else => |e| exit("pthread_attr_init failed, errno {d}", .{@backingInt(e)}),
    }
    switch (guard) {
        .mapping => {},
        .madvise => {
            const size = 8 * 1024 * 1024;
            const rc = std.os.linux.mmap(
                null,
                size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
                -1,
                0,
            );
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {},
                else => |e| exit("mmap of a stack failed, errno {d}", .{@backingInt(e)}),
            }
            const stack: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
            const page_size = std.heap.page_size_min;
            const guard_rc = std.os.linux.madvise(stack, page_size, layer_control.madv_guard_install);
            switch (std.os.linux.errno(guard_rc)) {
                .SUCCESS => {},
                else => |e| exit("madvise of a stack's guard failed, errno {d}", .{
                    @backingInt(e),
                }),
            }
            switch (std.c.pthread_attr_setstack(&attr, stack, size)) {
                .SUCCESS => {},
                else => |e| exit("pthread_attr_setstack failed, errno {d}", .{@backingInt(e)}),
            }
        },
    }
    // not startThread's, since a thread with SIGSEGV blocked dies of it
    // without a handler
    var thread: std.c.pthread_t = undefined;
    switch (std.c.pthread_create(&thread, &attr, &overflowStack, null)) {
        .SUCCESS => {},
        else => |e| exit("pthread_create failed, errno {d}", .{@backingInt(e)}),
    }
    switch (std.os.linux.errno(std.os.linux.nanosleep(&.{ .sec = 10, .nsec = 0 }, null))) {
        .SUCCESS, .INTR => {},
        else => |e| exit("nanosleep failed, errno {d}", .{@backingInt(e)}),
    }
    exit("the stack overflow started in {s} didn't end sop", .{name});
}

fn overflowStack(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    _ = arg;
    _ = recurse(0);
    exit("the stack never overflowed", .{});
}

/// Small frames, so the recursion is deeper than std's 10,000-frame trace
/// limit.
fn recurse(depth: usize) usize {
    var frame: [256]u8 = undefined;
    const kept: *volatile [256]u8 = &frame;
    kept[depth % frame.len] = @truncate(depth);
    return @call(.never_inline, recurse, .{depth + 1}) + kept[0];
}

fn hang(name: []const u8, block_signals: bool) void {
    if (block_signals) {
        const all = std.os.linux.sigfillset();
        switch (std.os.linux.errno(std.os.linux.sigprocmask(std.os.linux.SIG.BLOCK, &all, null))) {
            .SUCCESS => {},
            else => |e| exit("sigprocmask failed, errno {d}", .{@backingInt(e)}),
        }
    }
    answer(.hung, name);
    while (hanging.load(.monotonic) == 1) {
        const wait: std.os.linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
        const rc = std.os.linux.futex_4arg(&hanging.raw, wait, 1, null);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS, .AGAIN, .INTR => {},
            else => |e| exit("futex wait failed, errno {d}", .{@backingInt(e)}),
        }
    }
}

fn hangInRead(name: []const u8, path: *const [layer_control.path_size]u8) noreturn {
    const path_z: [*:0]const u8 = @ptrCast(path);
    const fd = openPath(path_z);
    answer(.hung, name);
    var byte: [1]u8 = undefined;
    _ = std.os.linux.read(fd, &byte, byte.len);
    exit("the read of {s} returned, though the test answers it only once sop is killed", .{
        path_z,
    });
}

fn hangPointingInto(name: []const u8, path: *const [layer_control.path_size]u8) noreturn {
    const path_z: [*:0]const u8 = @ptrCast(path);
    const fd = openPath(path_z);
    const rc = std.os.linux.mmap(
        null,
        std.heap.page_size_min,
        .{ .READ = true, .EXEC = true },
        .{ .TYPE = .PRIVATE },
        fd,
        0,
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| exit("mmap of {s} failed, errno {d}", .{ path_z, @backingInt(e) }),
    }
    // past the 8 bytes before it that the scan reads to find a call
    var pointer: [1]usize = .{rc + 16};
    hang(name, true);
    std.mem.doNotOptimizeAway(&pointer);
    exit("the test ended a hang that points into {s}", .{path_z});
}

fn openPath(path: [*:0]const u8) std.os.linux.fd_t {
    const rc = std.os.linux.open(path, .{ .CLOEXEC = true }, 0);
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |e| exit("open of {s} failed, errno {d}", .{ path, @backingInt(e) }),
    };
}

/// Ends the hang, and the GPU's wait on every stall. With lock.
fn unstall() void {
    var any = hanging.swap(0, .monotonic) == 1;
    if (any) {
        const rc = std.os.linux.futex_3arg(&hanging.raw, .{ .cmd = .WAKE, .private = true }, 1);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            else => |e| exit("futex wake failed, errno {d}", .{@backingInt(e)}),
        }
    }
    for (stalls[0..stall_count]) |*stall| {
        if (stall.signaled) continue;
        any = true;
        const device = created_device.?;
        const signal: vk.PfnSignalSemaphore = @ptrCast(next_get_device_proc_addr.?(
            device,
            "vkSignalSemaphore",
        ).?);
        switch (signal(device, &.{ .semaphore = stall.semaphore, .value = 1 })) {
            .success => {},
            else => |result| exit("vkSignalSemaphore of a stall failed with {d}", .{
                @backingInt(result),
            }),
        }
        stall.signaled = true;
    }
    if (!any) exit("the test unstalled with nothing hung or stalled", .{});
}

fn answer(kind: layer_control.Answer.Kind, name: []const u8) void {
    var message: layer_control.Answer = .{ .kind = kind, .function = @splat(0) };
    @memcpy(message.function[0..name.len], name);
    const rc = std.os.linux.sendto(
        control.?,
        @ptrCast(&message),
        @sizeOf(layer_control.Answer),
        0,
        null,
        0,
    );
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| exit("send to the test failed, errno {d}", .{@backingInt(e)}),
    }
}

/// Reads the test's commands that are there into pending. With lock.
fn takeCommands() void {
    while (!closed) {
        if (pending_count == pending.len) exit("the test sent over {d} commands", .{pending.len});
        const rc = std.os.linux.recvfrom(
            control.?,
            @ptrCast(&pending[pending_count]),
            @sizeOf(layer_control.Command),
            std.os.linux.MSG.DONTWAIT,
            null,
            null,
        );
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN => return,
            .INTR => continue,
            else => |e| exit("recv from the test failed, errno {d}", .{@backingInt(e)}),
        }
        if (rc == 0) {
            closed = true;
            return;
        }
        if (rc != @sizeOf(layer_control.Command)) {
            exit("the test sent {d} bytes, not a command", .{rc});
        }
        const bytes = std.mem.asBytes(&pending[pending_count]);
        const kind = bytes[@offsetOf(layer_control.Command, "kind")];
        if (std.enums.fromInt(layer_control.Command.Kind, kind) == null) {
            exit("the test sent command kind {d}", .{kind});
        }
        if (pending[pending_count].kind == .unstall) unstall() else pending_count += 1;
    }
}

fn readCommands(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    while (true) {
        var fds = [_]std.os.linux.pollfd{
            .{ .fd = control.?, .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        const rc = std.os.linux.poll(&fds, fds.len, -1);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| exit("poll of the test's socket failed, errno {d}", .{@backingInt(e)}),
        }
        acquire();
        takeCommands();
        const done = closed;
        release();
        if (done) return null;
    }
}

fn losesDevice(comptime name: []const u8) bool {
    for (lost_device_calls) |call| if (std.mem.eql(u8, call, name)) return true;
    return false;
}

fn deviceLost() bool {
    acquire();
    defer release();
    return device_lost;
}

/// result, from the test's fail command.
/// What a failed create leaves in its handle, which Vulkan leaves undefined,
/// as a driver can: sop must not destroy it.
const stale_handle = 0xdead_0000;

/// The index of a vkCreate command's handle among its arguments.
fn createdHandle(comptime name: []const u8, comptime Args: type) ?usize {
    if (!std.mem.startsWith(u8, name, "vkCreate")) return null;
    const types = @typeInfo(Args).@"struct".field_types;
    const last = types[types.len - 1];
    const pointer = switch (@typeInfo(last)) {
        .pointer => |pointer| pointer,
        else => return null,
    };
    if (pointer.size != .one or pointer.attrs.@"const") return null;
    return switch (@typeInfo(pointer.child)) {
        .@"enum" => |e| if (e.mode == .exhaustive) null else types.len - 1,
        else => null,
    };
}

fn failed(result: vk.Result) vk.Result {
    if (result != .error_device_lost) return result;
    acquire();
    const device = created_device;
    if (device != null) device_lost = true;
    release();
    return if (device != null) lost() else result;
}

fn lost() vk.Result {
    acquire();
    const device = created_device.?;
    release();
    const wait: vk.PfnDeviceWaitIdle = @ptrCast(next_device_commands[
        @backingInt(DeviceCommand.vkDeviceWaitIdle)
    ].?);
    switch (wait(device)) {
        .success => {},
        else => |result| exit("vkDeviceWaitIdle of a lost device failed with {d}", .{
            @backingInt(result),
        }),
    }
    return .error_device_lost;
}

fn acquire() void {
    while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn release() void {
    lock.store(false, .release);
}

fn connect() void {
    var environ_buffer: [64 * 1024]u8 = undefined;
    const environ = readEnviron(&environ_buffer);
    const prefix = layer_control.socket_variable ++ "=";
    var entries = std.mem.splitScalar(u8, environ, 0);
    const name = while (entries.next()) |entry| {
        if (std.mem.startsWith(u8, entry, prefix)) break entry[prefix.len..];
    } else exit("{s} isn't set", .{layer_control.socket_variable});
    const flags = std.os.linux.SOCK.SEQPACKET | std.os.linux.SOCK.CLOEXEC;
    const rc = std.os.linux.socket(std.os.linux.AF.UNIX, flags, 0);
    const fd: std.os.linux.fd_t = switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |e| exit("socket failed, errno {d}", .{@backingInt(e)}),
    };
    var address = layer_control.abstractAddress(name);
    switch (std.os.linux.errno(std.os.linux.connect(
        fd,
        @ptrCast(&address),
        layer_control.addressSize(name),
    ))) {
        .SUCCESS => {},
        else => |e| exit("connect to @{s} failed, errno {d}", .{ name, @backingInt(e) }),
    }
    control = fd;
    startThread(&readCommands, null);
}

fn startThread(
    function: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    arg: ?*anyopaque,
) void {
    // so sop's signals, like the one vow sends for its stack, go to sop's
    // threads
    // glibc leaves out the signals it reserves
    const all: std.c.sigset_t = @splat(~@as(c_ulong, 0));
    var mask: std.c.sigset_t = undefined;
    switch (std.c.pthread_sigmask(std.os.linux.SIG.BLOCK, &all, &mask)) {
        0 => {},
        else => |e| exit("pthread_sigmask failed, errno {d}", .{e}),
    }
    var thread: std.c.pthread_t = undefined;
    switch (std.c.pthread_create(&thread, null, function, arg)) {
        .SUCCESS => {},
        else => |e| exit("pthread_create failed, errno {d}", .{@backingInt(e)}),
    }
    switch (std.c.pthread_detach(thread)) {
        .SUCCESS => {},
        else => |e| exit("pthread_detach failed, errno {d}", .{@backingInt(e)}),
    }
    switch (std.c.pthread_sigmask(std.os.linux.SIG.SETMASK, &mask, &mask)) {
        0 => {},
        else => |e| exit("pthread_sigmask failed, errno {d}", .{e}),
    }
}

fn readEnviron(buffer: []u8) []const u8 {
    const open_rc = std.os.linux.open("/proc/self/environ", .{ .CLOEXEC = true }, 0);
    const fd: std.os.linux.fd_t = switch (std.os.linux.errno(open_rc)) {
        .SUCCESS => @intCast(open_rc),
        else => |e| exit("open of /proc/self/environ failed, errno {d}", .{@backingInt(e)}),
    };
    defer switch (std.os.linux.errno(std.os.linux.close(fd))) {
        .SUCCESS => {},
        else => |e| exit("close of /proc/self/environ failed, errno {d}", .{@backingInt(e)}),
    };
    var size: usize = 0;
    while (true) {
        if (size == buffer.len) exit("sop's environment is over {d} bytes", .{buffer.len});
        const rc = std.os.linux.read(fd, buffer[size..].ptr, buffer.len - size);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| exit("read of /proc/self/environ failed, errno {d}", .{@backingInt(e)}),
        }
        if (rc == 0) return buffer[0..size];
        size += rc;
    }
}

fn exit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "vow test layer: " ++ format ++ "\n", args) catch
        "vow test layer: an error too long to print\n";
    _ = std.os.linux.write(2, message.ptr, message.len);
    std.os.linux.exit_group(1);
}

const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");
const layer_control = @import("layer_control");
