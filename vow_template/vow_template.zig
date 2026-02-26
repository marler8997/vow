//! vow for a Zig app: configure returns the app's vow, built for its
//! windows, images and modules.  Everything else is in that vow, and the
//! types a configuration is written with are in vow_config.  The vow types
//! impl's concrete code with the app's ids and holds the state sized by
//! its configuration.

pub fn configure(comptime ids: vow_config.Ids, comptime config: vow_config.Config(ids)) type {
    return struct {
        pub const WindowId = ids.WindowId;
        pub const ImageId = ids.ImageId;
        pub const ModuleId = ids.ModuleId;
        pub const Clip = impl.Clip;

        /// A module's own ids, for the component that wrote the module: its names
        /// for its pipelines, textures, samplers and buffers, and the vow types it
        /// draws with.
        pub fn module(comptime id: ids.ModuleId) type {
            return struct {
                pub const Frame = vow.Frame;
                pub const Gpu = vow.Gpu;
                pub const textureIndex = vow.textureIndex;
                pub const samplerIndex = vow.samplerIndex;

                pub fn pipeline(comptime name: Slot(PipelineId)) PipelineId {
                    return @unionInit(PipelineId, @tagName(id), name);
                }

                pub fn texture(comptime name: Slot(TextureId)) TextureId {
                    return @unionInit(TextureId, @tagName(id), name);
                }

                pub fn sampler(comptime name: Slot(SamplerId)) SamplerId {
                    return @unionInit(SamplerId, @tagName(id), name);
                }

                pub fn buffer(comptime name: Slot(BufferId)) BufferId {
                    return @unionInit(BufferId, @tagName(id), name);
                }

                /// The module's names for its slots of one kind, none if it has none.
                fn Slot(comptime Id: type) type {
                    if (!@hasField(Id, @tagName(id))) return enum {};
                    return @FieldType(Id, @tagName(id));
                }
            };
        }

        const vow = @This();

        /// A window's or image's frame in the shared memory, which the app writes
        /// while the frame isn't in flight.  Its uploads run first, then its passes,
        /// each drawing the draws added after it.  Gpu.beginFrame and
        /// Gpu.beginImageFrame return it empty.
        pub const Frame = struct {
            impl: impl.Frame,

            pub fn upload(frame: *const Frame, u: Upload) void {
                frame.impl.upload(bufferIndex(u.buffer), textureIndex(u.texture), u.offset);
            }

            /// Starts a pass that clears to clear, or keeps the contents if clear is
            /// null.
            pub fn pass(frame: *const Frame, clear: ?[4]f32) void {
                frame.impl.pass(clear);
            }

            /// A clip for draws in this frame.
            pub fn clip(frame: *const Frame, c: Clip) Clip.Index {
                return frame.impl.clip(c);
            }

            /// Adds a draw to the last pass.
            pub fn draw(frame: *const Frame, comptime pipeline: PipelineId, d: Draw(pipeline)) void {
                frame.impl.draw(
                    pipelineIndex(pipeline),
                    std.mem.asBytes(&d.push),
                    d.vertex_count,
                    d.instance_count,
                    d.clip,
                );
            }
        };

        pub const Display = impl.Display;
        pub const Window = impl.Window;
        pub const WindowImages = impl.WindowImages;
        pub const WindowBuffers = impl.WindowBuffers;
        pub const InitError = impl.InitError;
        pub const SopExit = impl.SopExit;
        pub const Device = impl.Device;
        pub const Presenting = impl.Presenting;
        pub const DispatchError = impl.DispatchError;
        pub const LoadVulkanError = impl.LoadVulkanError;
        pub const AllocDeviceListError = impl.AllocDeviceListError;
        pub const DeallocDeviceListError = impl.DeallocDeviceListError;
        pub const ReadDeviceError = impl.ReadDeviceError;
        pub const CreateDeviceError = impl.CreateDeviceError;
        pub const CreateDeviceOptions = impl.CreateDeviceOptions;
        pub const DestroyDeviceOptions = impl.DestroyDeviceOptions;
        pub const DeinitOptions = impl.DeinitOptions;
        pub const Pending = impl.Pending;
        pub const RequestOptions = impl.RequestOptions;
        pub const SendOptions = impl.SendOptions;
        pub const SubmitOptions = impl.SubmitOptions;
        pub const ReadOptions = impl.ReadOptions;
        pub const Timeout = impl.Timeout;
        pub const DestroyDeviceError = impl.DestroyDeviceError;
        pub const AttachWindowError = impl.AttachWindowError;
        pub const DetachWindowError = impl.DetachWindowError;
        pub const ResizeWindowError = impl.ResizeWindowError;
        pub const NewWindowImagesError = impl.NewWindowImagesError;
        pub const SetWindowBuffersError = impl.SetWindowBuffersError;
        pub const FrameError = impl.FrameError;
        pub const CreateImageError = impl.CreateImageError;
        pub const DestroyImageError = impl.DestroyImageError;
        pub const DrawImageError = impl.DrawImageError;

        pub const Gpu = struct {
            impl: impl.Gpu,
            frames: [window_count + image_count]proto.Frame,
            window_memfds: [window_count]std.os.linux.fd_t,
            windows: [window_count]?impl.Gpu.AttachedWindow,
            wayland_windows: ?[window_count]impl.Gpu.WaylandWindow,
            window_retire_timeouts: [window_count]Timeout,
            images: [image_count]?impl.Gpu.Image,
            image_memfds: [image_count]impl.Gpu.ImageMemfd,
            draw_timeouts: [image_count]Timeout,
            image_retire_timeouts: [image_count]Timeout,

            pub const sop_read_buffer_size = impl.Gpu.sop_read_buffer_size;
            pub const sop_write_buffer_size = impl.Gpu.sop_write_buffer_size;
            pub const Options = impl.Gpu.Options;
            pub const DetachOptions = impl.Gpu.DetachOptions;
            pub const stack_wait_ms = impl.Gpu.stack_wait_ms;
            pub const exit_wait_ms = impl.Gpu.exit_wait_ms;

            fn constStorage(gpu: *const Gpu) impl.ConstStorage {
                return .{
                    .windows = &gpu.windows,
                    .wayland_windows = if (gpu.wayland_windows) |*windows| windows else null,
                    .images = &gpu.images,
                    .image_memfds = &gpu.image_memfds,
                };
            }

            fn storage(gpu: *Gpu) impl.Storage {
                return .{
                    .frames = &gpu.frames,
                    .window_memfds = &gpu.window_memfds,
                    .windows = &gpu.windows,
                    .wayland_windows = if (gpu.wayland_windows) |*windows| windows else null,
                    .window_retire_timeouts = &gpu.window_retire_timeouts,
                    .images = &gpu.images,
                    .image_memfds = &gpu.image_memfds,
                    .draw_timeouts = &gpu.draw_timeouts,
                    .image_retire_timeouts = &gpu.image_retire_timeouts,
                };
            }

            /// Starts sop from the copy embedded in the app.
            ///
            /// The kernel kills sop when the thread that called init exits, so sop can't
            /// outlive the app, even when it's stuck in the GPU's driver. The thread that
            /// calls init must therefore outlive the Gpu.
            ///
            /// Until deinit, nothing else in the app may reap sop. Don't call waitpid(-1),
            /// and don't set SIGCHLD to SIG_IGN.
            pub fn init(err: *InitError, options: Options) error{InitError}!Gpu {
                var gpu: Gpu = .{
                    .impl = undefined,
                    .frames = undefined,
                    .window_memfds = undefined,
                    .windows = undefined,
                    .wayland_windows = if (options.display == .wayland)
                        @as([window_count]impl.Gpu.WaylandWindow, undefined)
                    else
                        null,
                    .window_retire_timeouts = undefined,
                    .images = undefined,
                    .image_memfds = undefined,
                    .draw_timeouts = undefined,
                    .image_retire_timeouts = undefined,
                };
                gpu.impl = try .init(gpu.storage(), &impl_config, err, options);
                return gpu;
            }

            /// The buffer, for the app to write while no frame that reads it is in
            /// flight. The buffer belongs to the device. It's valid only while a device
            /// exists, and each createDevice starts it over.
            pub fn buffer(gpu: *Gpu, comptime id: BufferId) *[bufferSize(id)]u8 {
                const bytes = gpu.impl.buffer(bufferOffset(id), bufferSize(id));
                return bytes[0..comptime bufferSize(id)];
            }

            /// The buffer's device address, a multiple of 16, for shaders to read the
            /// buffer through push constants. Each createDevice gives a new address.
            pub fn bufferAddress(gpu: *Gpu, comptime id: BufferId) u64 {
                return gpu.impl.bufferAddress(bufferOffset(id));
            }

            /// Empties the window's frame, and returns it for the app to write before
            /// submit. The window must have no frame in flight, and the Frame takes
            /// no writes from submit until the frame is shown.
            pub fn beginFrame(gpu: *Gpu, id: WindowId) Frame {
                return .{ .impl = gpu.impl.beginFrame(gpu.storage(), @backingInt(id)) };
            }

            /// Empties the image's frame, and returns it for the app to write before
            /// drawImage. The image must not be drawing, and the Frame takes no writes
            /// from drawImage until the draw finishes.
            pub fn beginImageFrame(gpu: *Gpu, id: ImageId) Frame {
                return .{ .impl = gpu.impl.beginImageFrame(gpu.storage(), @backingInt(id)) };
            }

            /// Ends sop. sop first waits for the GPU to finish the device's work and
            /// destroys the device, which can take up to options.timeout, including
            /// the rest of a pending startCreateDevice or startDestroyDevice. This works
            /// around drivers that can leave the GPU misbehaving after a process exits
            /// with its work still on the GPU; DESIGN.md says more. vow kills sop when
            /// it takes longer, when a pending request is past its own timeout, or after
            /// a call timed out waiting for sop. Before the kill, it logs the step sop is at,
            /// or after a timeout, the request and what sop is doing. Then it has sop
            /// print the stack it's stuck on to sop's log, which takes up to
            /// stack_wait_ms. After the kill, it waits up to exit_wait_ms for sop to
            /// exit.
            pub fn deinit(
                gpu: *Gpu,
                options: DeinitOptions,
            ) void {
                gpu.impl.deinit(gpu.storage(), options);
                gpu.* = undefined;
            }

            /// The fd to poll along with the display server's socket. It's readable when
            /// dispatch has something to do: a frame failed, an image's draw finished,
            /// the result of startCreateDevice or startDestroyDevice came, or sop exited.
            pub fn fd(
                gpu: *const Gpu,
            ) std.os.linux.fd_t {
                return gpu.impl.fd();
            }

            /// Takes what sop sent, once fd is readable. If another call already took
            /// it since the app's poll, dispatch returns at once. It waits up to the
            /// timeout only for the rest of a message sop is sending.
            pub fn dispatch(
                gpu: *Gpu,
                err: *DispatchError,
                options: ReadOptions,
            ) error{DispatchError}!void {
                return gpu.impl.dispatch(gpu.storage(), err, options);
            }

            /// The timeout for the app's poll of fd, in milliseconds, or null if nothing
            /// can time out. Once it passes, timedOut says which request timed out.
            pub fn nextTimeoutMs(
                gpu: *const Gpu,
            ) ?u31 {
                return gpu.impl.nextTimeoutMs();
            }

            /// The pending request that's past its timeout, or null. Only
            /// startCreateDevice and startDestroyDevice leave a request pending. The GPU or
            /// the driver can take long on either, and might never finish. To wait longer,
            /// call extendTimeout. To give up, call deinit, which kills sop.
            pub fn timedOut(
                gpu: *const Gpu,
            ) ?Pending {
                return gpu.impl.timedOut();
            }

            /// Resets the pending request's timeout to timeout from now.
            pub fn extendTimeout(
                gpu: *Gpu,
                timeout: Timeout,
            ) void {
                return gpu.impl.extendTimeout(timeout);
            }

            /// Has sop load Vulkan. Call it before any other request. After a failure,
            /// the app can call it again.
            pub fn loadVulkan(
                gpu: *Gpu,
                err: *LoadVulkanError,
                options: RequestOptions,
            ) error{LoadVulkanError}!void {
                return gpu.impl.loadVulkan(gpu.storage(), err, options);
            }

            /// Has sop list Vulkan's devices, and returns how many there are. sop keeps
            /// the list until deallocDeviceList, and holds one list at a time. Read each
            /// device with readDevice before making another request.
            pub fn allocDeviceList(
                gpu: *Gpu,
                err: *AllocDeviceListError,
                options: RequestOptions,
            ) error{AllocDeviceListError}!u32 {
                return gpu.impl.allocDeviceList(gpu.storage(), err, options);
            }

            pub fn deallocDeviceList(
                gpu: *Gpu,
                err: *DeallocDeviceListError,
                options: SendOptions,
            ) error{DeallocDeviceListError}!void {
                return gpu.impl.deallocDeviceList(gpu.storage(), err, options);
            }

            pub fn readDevice(
                gpu: *Gpu,
                err: *ReadDeviceError,
                options: ReadOptions,
            ) error{ReadDeviceError}!Device {
                return gpu.impl.readDevice(gpu.storage(), err, options);
            }

            /// Has sop create the device at index in the list from allocDeviceList,
            /// and waits for the driver. The device must be missing nothing. If the
            /// driver takes longer than options.timeout, createDevice fails with the
            /// kind timed_out.
            ///
            /// On Wayland, dmabuf_modifiers are the modifiers the compositor takes for
            /// XRGB8888 dma-bufs, at most 65535. On X11, pass none, because sop asks the
            /// X server.
            pub fn createDevice(
                gpu: *Gpu,
                err: *CreateDeviceError,
                index: u32,
                dmabuf_modifiers: []const u64,
                options: CreateDeviceOptions,
            ) error{CreateDeviceError}!void {
                return gpu.impl.createDevice(gpu.storage(), err, index, dmabuf_modifiers, options);
            }

            /// Like createDevice, but returns once sop has the request, before the
            /// driver finishes, so the app's loop keeps running. dispatch takes the
            /// result, and createdDevice returns it. timedOut reports when the driver
            /// takes longer than options.timeout. Until the result, every call that
            /// sends sop a request panics.
            pub fn startCreateDevice(
                gpu: *Gpu,
                err: *CreateDeviceError,
                index: u32,
                dmabuf_modifiers: []const u64,
                options: CreateDeviceOptions,
            ) error{CreateDeviceError}!void {
                return gpu.impl.startCreateDevice(
                    gpu.storage(),
                    err,
                    index,
                    dmabuf_modifiers,
                    options,
                );
            }

            /// The result of startCreateDevice, once dispatch has taken it. Returns true
            /// once the device is created, and false while the driver is still creating
            /// it.
            pub fn createdDevice(
                gpu: *Gpu,
                err: *CreateDeviceError,
            ) error{CreateDeviceError}!bool {
                return gpu.impl.createdDevice(err);
            }

            /// Has sop destroy the device once the GPU finishes with it, and waits. If
            /// that takes longer than options.timeout, destroyDevice fails with the
            /// kind timed_out. Detach every window and destroy every image first.
            ///
            /// An app doesn't need to destroy its device, because deinit kills sop and
            /// the device with it. destroyDevice is for creating another device with the
            /// same sop.
            pub fn destroyDevice(
                gpu: *Gpu,
                err: *DestroyDeviceError,
                options: DestroyDeviceOptions,
            ) error{DestroyDeviceError}!void {
                return gpu.impl.destroyDevice(gpu.storage(), err, options);
            }

            /// Like destroyDevice, but returns once sop has the request, before the
            /// device is gone, so the app's loop keeps running. dispatch takes the
            /// result, and destroyedDevice returns it. timedOut reports when destroying
            /// takes longer than options.timeout. Until the result, every call that
            /// sends sop a request panics.
            pub fn startDestroyDevice(
                gpu: *Gpu,
                err: *DestroyDeviceError,
                options: DestroyDeviceOptions,
            ) error{DestroyDeviceError}!void {
                return gpu.impl.startDestroyDevice(gpu.storage(), err, options);
            }

            /// The result of startDestroyDevice, once dispatch has taken it: whether the
            /// device is gone.
            pub fn destroyedDevice(
                gpu: *const Gpu,
            ) bool {
                return gpu.impl.destroyedDevice();
            }

            /// Has sop present into the window. On Wayland, give the window its images
            /// right after, with newWindowImages and then setWindowBuffers.
            pub fn attachWindow(
                gpu: *Gpu,
                err: *AttachWindowError,
                id: WindowId,
                window: Window,
                options: RequestOptions,
            ) error{AttachWindowError}!void {
                return gpu.impl.attachWindow(gpu.storage(), err, @backingInt(id), window, options);
            }

            /// Has sop stop presenting into the window, and free what it holds for it.
            /// The window must have no frame in flight, unless it was destroyed. Once
            /// detachWindow returns, the display server has all of sop's requests about
            /// the window. The app can then destroy the window, or create a destroyed
            /// one again.
            pub fn detachWindow(
                gpu: *Gpu,
                err: *DetachWindowError,
                id: WindowId,
                options: DetachOptions,
            ) error{DetachWindowError}!void {
                return gpu.impl.detachWindow(gpu.storage(), err, @backingInt(id), options);
            }

            /// Tells sop the window's new size. On Wayland, give the window its new
            /// images right after, as for attachWindow, without waiting for a frame in
            /// flight. sop draws a pending frame into the new images. Once resizeWindow
            /// returns, sop commits none of the old buffers, so the app can destroy them.
            /// A frame in flight stays in flight, and if the GPU hasn't finished it, sop
            /// draws it again at the new size.
            pub fn resizeWindow(
                gpu: *Gpu,
                err: *ResizeWindowError,
                id: WindowId,
                width: u16,
                height: u16,
                options: RequestOptions,
            ) error{ResizeWindowError}!void {
                return gpu.impl.resizeWindow(
                    gpu.storage(),
                    err,
                    @backingInt(id),
                    width,
                    height,
                    options,
                );
            }

            /// Wayland only: the images for the window's buffers, after attachWindow or
            /// resizeWindow. Pass their wl_buffer ids to setWindowBuffers.
            pub fn newWindowImages(
                gpu: *Gpu,
                err: *NewWindowImagesError,
                id: WindowId,
                options: RequestOptions,
            ) error{NewWindowImagesError}!?WindowImages {
                return gpu.impl.newWindowImages(gpu.storage(), err, @backingInt(id), options);
            }

            /// Wayland only: gives sop the wl_buffers for the images that
            /// newWindowImages returned, and with their timelines the objects
            /// for explicit sync.
            pub fn setWindowBuffers(
                gpu: *Gpu,
                err: *SetWindowBuffersError,
                id: WindowId,
                buffers: WindowBuffers,
                options: SendOptions,
            ) error{SetWindowBuffersError}!void {
                return gpu.impl.setWindowBuffers(
                    gpu.storage(),
                    err,
                    @backingInt(id),
                    buffers,
                    options,
                );
            }

            /// Wayland only: tells sop that the compositor released one of the attached
            /// window's buffers. It wakes sop only if sop has a frame waiting for a
            /// buffer. Not with explicit sync, whose release points sop waits on.
            pub fn releaseWindowBuffer(
                gpu: *Gpu,
                id: WindowId,
                index: u32,
            ) void {
                return gpu.impl.releaseWindowBuffer(gpu.storage(), @backingInt(id), index);
            }

            /// How sop presents the attached window's frames.
            pub fn presenting(
                gpu: *const Gpu,
                id: WindowId,
            ) Presenting {
                return gpu.impl.presenting(gpu.constStorage(), @backingInt(id));
            }

            /// Whether a frame can be presented into the window.
            pub fn windowReady(
                gpu: *Gpu,
                id: WindowId,
            ) bool {
                return gpu.impl.windowReady(gpu.constStorage(), @backingInt(id));
            }

            /// Has sop draw and present the window's frame. The frame stays in flight
            /// until the display server reports it shown and the app calls frameShown,
            /// or until frameFailure returns its failure.
            pub fn submit(
                gpu: *Gpu,
                id: WindowId,
                options: SubmitOptions,
            ) void {
                return gpu.impl.submit(gpu.storage(), @backingInt(id), options);
            }

            /// Whether the GPU finished the window's frame in flight. If the GPU never
            /// finishes it, the GPU or its driver hung. The app decides how long to
            /// wait, then gives up with deinit.
            pub fn frameRendered(
                gpu: *const Gpu,
                id: WindowId,
            ) bool {
                return gpu.impl.frameRendered(gpu.constStorage(), @backingInt(id));
            }

            /// Tells vow that the display server showed the window's frame in flight,
            /// so sop is done with it.
            pub fn frameShown(
                gpu: *Gpu,
                id: WindowId,
            ) void {
                return gpu.impl.frameShown(gpu.storage(), @backingInt(id));
            }

            /// The failure of the window's last frame, which is never shown. Any call
            /// that reads from sop can take a failure, so check frameFailure before
            /// waiting on fd. The window takes no frame until resizeWindow.
            pub fn frameFailure(
                gpu: *const Gpu,
                id: WindowId,
            ) ?*const FrameError {
                return gpu.impl.frameFailure(gpu.constStorage(), @backingInt(id));
            }

            /// Has sop create an image of width by height, for frames that aren't
            /// shown. Call it after createDevice. If the image already exists, destroy
            /// it first.
            pub fn createImage(
                gpu: *Gpu,
                err: *CreateImageError,
                id: ImageId,
                width: u16,
                height: u16,
                options: RequestOptions,
            ) error{CreateImageError}!void {
                return gpu.impl.createImage(
                    gpu.storage(),
                    err,
                    @backingInt(id),
                    width,
                    height,
                    options,
                );
            }

            pub fn destroyImage(
                gpu: *Gpu,
                err: *DestroyImageError,
                id: ImageId,
                options: RequestOptions,
            ) error{DestroyImageError}!void {
                return gpu.impl.destroyImage(gpu.storage(), err, @backingInt(id), options);
            }

            /// Has sop draw the image's frame, without waiting for the GPU. imageDrawn
            /// or imageFailure reports when the draw is done. Any call that reads from
            /// sop can take that result, so check them before waiting on fd. Until the
            /// draw is done, leave the frame and the buffers it draws from unchanged.
            pub fn drawImage(
                gpu: *Gpu,
                err: *DrawImageError,
                id: ImageId,
                options: SendOptions,
            ) error{DrawImageError}!void {
                return gpu.impl.drawImage(gpu.storage(), err, @backingInt(id), options);
            }

            /// Whether the image's last draw succeeded, so that imagePixels returns its
            /// pixels.
            pub fn imageDrawn(
                gpu: *const Gpu,
                id: ImageId,
            ) bool {
                return gpu.impl.imageDrawn(gpu.constStorage(), @backingInt(id));
            }

            /// The failure of the image's last draw. The image takes no draw until
            /// it's destroyed and created again.
            pub fn imageFailure(
                gpu: *const Gpu,
                id: ImageId,
            ) ?*const FrameError {
                return gpu.impl.imageFailure(gpu.constStorage(), @backingInt(id));
            }

            /// The pixels of the image's last draw, once imageDrawn returns true. They
            /// are BGRA rows packed at the image's width, width * height * 4 bytes. They
            /// stay valid until the image's next drawImage or createImage, or until
            /// Gpu.deinit.
            pub fn imagePixels(
                gpu: *const Gpu,
                id: ImageId,
            ) []const u8 {
                return gpu.impl.imagePixels(gpu.constStorage(), @backingInt(id));
            }
        };

        const window_count = @typeInfo(ids.WindowId).@"enum".field_names.len;
        const image_count = @typeInfo(ids.ImageId).@"enum".field_names.len;

        const NamedModule = struct { name: []const u8, config: vow_config.Module };

        const modules = blk: {
            const module_ids = std.meta.tags(ids.ModuleId);
            var result: [module_ids.len]NamedModule = undefined;
            for (module_ids, &result) |id, *named| {
                named.* = .{ .name = @tagName(id), .config = @field(config.modules, @tagName(id)) };
            }
            break :blk result;
        };

        /// Every module's of one kind ("pipelines", "textures", "samplers" or
        /// "buffers"), in order.
        fn all(comptime kind: []const u8) []const Item(kind) {
            var items: []const Item(kind) = &.{};
            for (modules) |named| items = items ++ @field(named.config, kind);
            return items;
        }

        fn Item(comptime kind: []const u8) type {
            return @typeInfo(@FieldType(vow_config.Module, kind)).pointer.child;
        }

        const pipeline_configs = all("pipelines");
        const texture_configs = all("textures");
        const sampler_configs = all("samplers");
        const buffer_configs = all("buffers");

        /// The configuration's names, for vow's messages.
        const names: proto.ErrorMessage.Names = .{
            .pipelines = &configNames(vow_config.PipelineConfig, pipeline_configs),
            .textures = &configNames(vow_config.TextureConfig, texture_configs),
            .samplers = &configNames(vow_config.SamplerConfig, sampler_configs),
        };

        /// One of sop's numeric arguments.
        fn configNames(
            comptime Config: type,
            comptime configs: []const Config,
        ) [configs.len][]const u8 {
            var result: [configs.len][]const u8 = undefined;
            for (configs, &result) |item, *name| name.* = item.name;
            return result;
        }

        fn frameLimits(comptime limits: vow_config.FrameLimits) proto.Config.FrameLimits {
            if (limits.max_clips > proto.max_clip_count) @compileError(std.fmt.comptimePrint(
                "max_clips is {d}, more than {d}",
                .{ limits.max_clips, proto.max_clip_count },
            ));
            return .{
                .max_uploads = limits.max_uploads,
                .max_passes = limits.max_passes,
                .max_draws = limits.max_draws,
                .max_clips = limits.max_clips,
            };
        }

        const window_limits = blk: {
            var result: [window_count]proto.Config.FrameLimits = undefined;
            for (std.meta.tags(ids.WindowId), &result) |id, *limits| {
                limits.* = frameLimits(@field(config.windows, @tagName(id)));
            }
            break :blk result;
        };

        const image_limits = blk: {
            var result: [image_count]proto.Config.FrameLimits = undefined;
            for (std.meta.tags(ids.ImageId), &result) |id, *limits| {
                limits.* = frameLimits(@field(config.images, @tagName(id)));
            }
            break :blk result;
        };

        const impl_config: impl.Config = .{
            .memory = &config_memory,
            .view = view,
            .names = names,
            .window_names = std.meta.fieldNames(ids.WindowId),
            .image_names = std.meta.fieldNames(ids.ImageId),
        };

        /// The configuration memfd's bytes, which vow copies into it at Gpu.init.
        const config_memory align(@alignOf(proto.Config)) = blk: {
            @setEvalBranchQuota(1_000_000);
            var pipelines: [pipeline_configs.len]impl.ConfigSource.Pipeline = undefined;
            for (pipeline_configs, &pipelines) |pipeline, *source| {
                if (@typeInfo(pipeline.Push) != .@"struct" or
                    @typeInfo(pipeline.Push).@"struct".layout != .@"extern")
                {
                    @compileError("pipeline " ++ pipeline.name ++ "'s Push isn't an extern struct");
                }
                const push_size = @sizeOf(pipeline.Push);
                if (push_size % 4 != 0 or push_size > proto.max_push_size) {
                    @compileError(std.fmt.comptimePrint(
                        "pipeline {s}'s Push is {d} bytes, which isn't a multiple of 4 up to {d}",
                        .{ pipeline.name, push_size, proto.max_push_size },
                    ));
                }
                source.* = .{
                    .vertex_spirv = pipeline.vertex_spirv,
                    .fragment_spirv = pipeline.fragment_spirv,
                    .push_size = push_size,
                    .topology = @field(proto.Config.Topology, @tagName(pipeline.topology)),
                    .blend = if (pipeline.blend) |b| .{
                        .enabled = .yes,
                        .color_src = @field(proto.Config.BlendFactor, @tagName(b.color.src)),
                        .color_dst = @field(proto.Config.BlendFactor, @tagName(b.color.dst)),
                        .color_op = @field(proto.Config.BlendOp, @tagName(b.color.op)),
                        .alpha_src = @field(proto.Config.BlendFactor, @tagName(b.alpha.src)),
                        .alpha_dst = @field(proto.Config.BlendFactor, @tagName(b.alpha.dst)),
                        .alpha_op = @field(proto.Config.BlendOp, @tagName(b.alpha.op)),
                    } else impl.ConfigSource.no_blend,
                };
            }
            var textures: [texture_configs.len]proto.Config.Texture = undefined;
            for (texture_configs, &textures) |texture, *wire| {
                if (texture.width == 0 or texture.height == 0) {
                    @compileError("texture " ++ texture.name ++ " has no pixels");
                }
                wire.* = .{
                    .width = texture.width,
                    .height = texture.height,
                    .format = @field(proto.Config.Format, @tagName(texture.format)),
                };
            }
            var samplers: [sampler_configs.len]proto.Config.Sampler = undefined;
            for (sampler_configs, &samplers) |sampler, *wire| {
                wire.* = .{ .filter = @field(proto.Config.Filter, @tagName(sampler.filter)) };
            }
            var buffers: [buffer_configs.len]proto.Config.Buffer = undefined;
            for (buffer_configs, &buffers) |buffer, *wire| wire.* = .{ .size = buffer.size };
            const source: impl.ConfigSource = .{
                .application_name = config.application_name,
                .application_version = config.application_version,
                .windows = &window_limits,
                .images = &image_limits,
                .pipelines = &pipelines,
                .textures = &textures,
                .samplers = &samplers,
                .buffers = &buffers,
            };
            if (source.misalignedShader()) |index| {
                @compileError("pipeline " ++ pipeline_configs[index].name ++
                    "'s SPIR-V isn't whole words");
            }
            var bytes: [source.size()]u8 align(@alignOf(proto.Config)) = undefined;
            source.serialize(&bytes);
            const result = bytes;
            break :blk result;
        };

        /// The configuration as sop sees it, checked as sop checks it, so vow lays
        /// out the shared memory as sop does.
        const view: proto.ConfigView = blk: {
            // ConfigView.init takes a few branches per slot, past the default quota
            @setEvalBranchQuota(1000 + 100 * (window_count + image_count + pipeline_configs.len +
                texture_configs.len + sampler_configs.len + buffer_configs.len));
            var err: proto.ConfigError = undefined;
            break :blk proto.ConfigView.init(&config_memory, &err) catch
                @compileError(std.fmt.comptimePrint("vow configuration: {f}", .{err}));
        };

        /// The id of a slot of one kind ("pipelines", "textures", "samplers" or
        /// "buffers"): a union by module of the module's names for its slots.
        fn SlotId(comptime kind: []const u8) type {
            var count: usize = 0;
            for (modules) |named| {
                if (@field(named.config, kind).len != 0) count += 1;
            }
            var module_names: [count][]const u8 = undefined;
            var field_types: [count]type = undefined;
            var i: usize = 0;
            for (modules) |named| {
                const slots = @field(named.config, kind);
                if (slots.len == 0) continue;
                var slot_names: [slots.len][]const u8 = undefined;
                for (slots, &slot_names) |slot, *name| name.* = slot.name;
                module_names[i] = named.name;
                field_types[i] = NameEnum(&slot_names);
                i += 1;
            }
            return @Union(
                .auto,
                NameEnum(&module_names),
                &module_names,
                &field_types,
                &@splat(.{}),
            );
        }

        pub const PipelineId = SlotId("pipelines");
        pub const TextureId = SlotId("textures");
        pub const SamplerId = SlotId("samplers");
        pub const BufferId = SlotId("buffers");

        /// A slot's position among all slots of its kind, in configuration order.
        fn flatIndex(comptime kind: []const u8, comptime Id: type, id: Id) u32 {
            switch (id) {
                inline else => |slot, module_id| {
                    comptime var index: u32 = 0;
                    inline for (modules) |named| {
                        if (comptime std.mem.eql(u8, named.name, @tagName(module_id))) {
                            return index + @backingInt(slot);
                        }
                        index += @field(named.config, kind).len;
                    }
                    unreachable;
                },
            }
        }

        /// A texture's index in the bindless texture array shaders read.
        pub fn textureIndex(id: TextureId) u32 {
            return flatIndex("textures", TextureId, id);
        }

        /// A sampler's index in the bindless sampler array shaders read.
        pub fn samplerIndex(id: SamplerId) u32 {
            return flatIndex("samplers", SamplerId, id);
        }

        fn bufferIndex(id: BufferId) u32 {
            return flatIndex("buffers", BufferId, id);
        }

        fn pipelineIndex(comptime id: PipelineId) u16 {
            return comptime flatIndex("pipelines", PipelineId, id);
        }

        fn bufferSize(comptime id: BufferId) usize {
            return buffer_configs[comptime bufferIndex(id)].size;
        }

        /// The buffer's offset in the buffer memory, a multiple of 16.
        fn bufferOffset(comptime id: BufferId) usize {
            return comptime view.bufferOffset(bufferIndex(id));
        }

        fn pipelineConfig(comptime id: PipelineId) vow_config.PipelineConfig {
            return pipeline_configs[pipelineIndex(id)];
        }

        /// The Push of the pipeline.
        pub fn Push(comptime id: PipelineId) type {
            return pipelineConfig(id).Push;
        }

        /// A draw with the pipeline, of instance_count instances of vertex_count
        /// vertices, within clip unless it's none. Shaders read per-instance data
        /// from the app's buffers, at the address that Gpu.bufferAddress returns.
        pub fn Draw(comptime id: PipelineId) type {
            return struct {
                push: Push(id),
                vertex_count: u32,
                instance_count: u32 = 1,
                clip: proto.Clip.Index = .none,
            };
        }

        /// Copies a texture's contents from a buffer. The rows are packed at the
        /// texture's width, starting at an offset in the buffer that's a multiple of
        /// the texel size.
        pub const Upload = struct { buffer: BufferId, offset: u32, texture: TextureId };

        fn NameEnum(comptime enum_names: []const []const u8) type {
            // an empty exhaustive enum has to be backed by noreturn
            if (enum_names.len == 0) return @Enum(noreturn, .exhaustive, &.{}, &.{});
            var values: [enum_names.len]u16 = undefined;
            for (&values, 0..) |*v, i| v.* = i;
            return @Enum(u16, .exhaustive, enum_names, &values);
        }
    };
}

const std = @import("std");
const impl = @import("impl");
const proto = @import("proto");
const vow_config = @import("vow_config");
