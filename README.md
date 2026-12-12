vow (Vulkan Over the Wire)
================================================================================
Vow runs the Vulkan driver in a separate process for your Linux app. The
separate process lets a statically linked executable use the GPU. It also keeps
driver crashes and hangs out of your app's process, which helps any app, static
or dynamic.

GPU drivers ship as shared libraries (`.so` files), which a static executable
typically can't load. Vow embeds a small dynamically linked executable in your
app. At run time, vow starts that executable as a second process, which loads
the Vulkan driver and renders for your app. The two processes coordinate through
shared memory and a socket, and the second process costs little (see
[Performance](#performance)).

Why use vow
--------------------------------------------------------------------------------
A static executable runs on any Linux distribution, and a dynamic one doesn't.
A dynamic executable hardcodes the path of a dynamic linker and depends on a set
of shared libraries, and both differ between distributions. With vow, your app
stays static. Only the embedded executable is dynamic, and vow fills in the
system's dynamic linker and libc each time it starts the embedded executable.

Shared libraries are also the interface GPU drivers officially support, and vow
loads them in their own process. If the driver fails to load, crashes, or
misbehaves, your app keeps running. It can detect the problem and report it,
fall back, restart, or exit gracefully.

Applications like Chrome already keep GPU access in a separate process to handle
problems such as driver hangs. A call into a Vulkan driver can hang for seconds
or forever. A thread stuck in a driver can't be killed, but its process can.
With vow, your app can kill the stuck process and start a new one.

How it works
--------------------------------------------------------------------------------
The second process is called sop, the "shared object process". Vow copies sop
into an in-memory file, fills in the dynamic linker and libc that `/usr/bin/env`
uses, and runs it. The dynamic linker takes care of loading `libvulkan.so.1`.

For each frame, your app describes what to draw in memory it shares with sop.
sop renders the frame, then presents it to your window on X11 or Wayland, or
draws it into an image that your app reads back.

Performance
--------------------------------------------------------------------------------
The second process adds little overhead. For each frame, your app wakes sop once
through shared memory and an eventfd, which takes a few microseconds. sop then
presents the frame to the display server directly, without a trip back through
your app.

On most current desktops, sop hands frames to the display server as dma-bufs.
In that case, vow is within a few percent of a single process that uses Vulkan
directly, with the same latency from input to screen. When sop can't render
into the display server's dma-bufs, the GPU copies each frame instead:

- On an X server with DRI3 1.0, such as Xorg with NVIDIA's driver, the GPU
  copies each frame into linear dma-bufs. In measurements, the copy cost about
  0.1 ms per frame at 1920x1080.
- Otherwise, the GPU copies each frame into shared memory. In measurements,
  the copy cost from under a millisecond to a few milliseconds per frame,
  growing with the window's size.

sop's log says which path each window uses, and why.

Getting started
--------------------------------------------------------------------------------
See examples in `examples/triangle`, `examples/video` and `examples/modules`
which adds a library with its own pipelines. To use vow in a Zig app:

1. Add vow as a dependency in your `build.zig.zon`.
2. In your `build.zig`, import vow's `vow_template` module:

   ```zig
   const vow_dep = b.dependency("vow", .{});
   const variant = b.fmt("vow_template-{t}-{t}-unstripped", .{
       target.result.cpu.arch,
       optimize,
   });
   const vow_template = vow_dep.module(variant);
   exe.root_module.addImport("vow_template", vow_template);
   ```

   The `vow_template` module embeds sop, which reads your configuration when it
   starts. Each variant's name gives sop's architecture, build mode, and
   whether its debug information is stripped. The architecture must match
   your app's, and the build mode can differ from it. The architectures are
   `x86_64` and `aarch64`.

   An `unstripped` sop keeps its debug information, so its crash and hang
   reports name the source line in sop. A `stripped` sop leaves it out, and
   those reports give only addresses.
3. In your app, call `configure` to get your vow. Its first argument names your
   windows, images, and modules with enums. Its second gives each of them its
   configuration. All of it is fixed at build time.

   ```zig
   const vow = @import("vow_template").configure(.{
       .WindowId = enum { main },
       .ModuleId = enum { app },
   }, .{
       .application_name = "triangle",
       .application_version = 0,
       .windows = .{ .main = .{ .max_passes = 1, .max_draws = 1 } },
       .modules = .{ .app = .{ .pipelines = &.{...} } },
   });
   ```

   A module holds pipelines, textures, samplers, and buffers. A library that
   draws with vow writes its module with the types in the `vow_config` module,
   which `vow_dep.module("vow_config")` gives your `build.zig`. Your app adds
   the library's module to its configuration, and gives the library
   `vow.module(.id)`, which names the module's pipelines, textures, samplers,
   and buffers.
4. Connect to the display server from your app. Vow doesn't connect to it
   itself. Your app passes vow what sop needs. The `display` package,
   https://github.com/marler8997/display, is an X11 and Wayland client built
   for this, and the examples use it.

Using the API
--------------------------------------------------------------------------------
The API is the `Gpu` that `configure` returns, in `vow_template/vow_template.zig`.
Each function's doc comment says when to call it and what its errors mean. A
typical app makes these calls, in this order:

1. `Gpu.init` starts sop.
2. `loadVulkan` has sop load the Vulkan driver.
3. `allocDeviceList`, `readDevice`, and `deallocDeviceList` list the GPUs, so
   your app can pick one.
4. `createDevice` creates a Vulkan device on the GPU your app picked.
5. `attachWindow` gives sop a window to present into.
6. For each frame, `windowReady`, `beginFrame`, and `submit` describe the frame
   and hand it to sop. The `Frame` that `beginFrame` returns takes the frame's
   uploads, passes, clips, and draws in order. Each pass draws the draws after it.
7. `deinit` ends sop, which first destroys its device.

To draw without a window, name images with `ImageId` and configure them in
`images`, as with windows. Then make these calls in place of steps 5 and 6:

1. `createImage` has sop create an image of the size your app gives.
2. `beginImageFrame` returns the image's `Frame`, and `drawImage` has sop draw it.
3. When `imageDrawn` returns true, `imagePixels` returns the image's pixels.

The following rules apply to every call:

- Call `Gpu.init` from a thread that outlives the `Gpu`. The kernel kills sop
  when that thread exits, so sop can't outlive your app, even when it's stuck
  in the driver.
- Poll `Gpu.fd()` along with the display server's socket. When `Gpu.fd()` is
  readable, call `dispatch`.
- Each call that talks to sop takes an error out-parameter. The error's `kind`
  says how to respond, and the error formats with `{f}`.
- Calling the API incorrectly is a bug in your app. With runtime safety, vow
  panics, and the stack trace shows where. Without runtime safety, misuse is
  undefined behavior, like Zig's own safety checks.

Using vow from C
--------------------------------------------------------------------------------
vow's C API is `include/vow.h`, which the static library libvow implements.
libvow embeds sop as `vow_template` does, and doesn't depend on libc, so it
links into any C program, static or dynamic. `examples/c_triangle` is a
complete app in C.

To build libvow, run `zig build` in vow's directory. It installs these files:

- `zig-out/lib/libvow-<arch>-<mode>-<strip>.a`, one library for each
  architecture, build mode, and choice of stripped or unstripped, as for
  `vow_template`. An example is `libvow-x86_64-safe-unstripped.a`.
- `zig-out/include/vow.h`.

A Zig build can link one of them with
`vow_dep.artifact("vow-x86_64-safe-unstripped")`, which also adds `vow.h` to
the include path.

The C API makes the same calls as the Zig API, in the same order, with these
differences:

- Each `Gpu` function is a `vow_` function, such as `vow_create_device` for
  `createDevice`.
- The app passes its configuration to `vow_init` as C arrays, and names each
  window, image, pipeline, texture, sampler, and buffer by its index.
  `vow_init` checks the configuration, so a mistake in it is an error from
  `vow_init` instead of a compile error.
- Each call that can fail returns `false` and fills its error, which holds a
  kind and a message.

Handling driver hangs
--------------------------------------------------------------------------------
A driver can hang in any call, and sop does one thing at a time. So every call
that gives sop work takes a `timeout` in its options, 5 seconds by default.
The timeout bounds that work, whenever sop does it:

- A call with a reply waits up to `timeout` for the reply, from when sop
  starts the request.
- The work a call leaves sop, such as a frame from `submit` or a draw from
  `drawImage`, gets the call's `timeout` too. A later call that has to wait
  for sop to finish that work waits only that long.

When a timeout passes, sop prints the stack where it's stuck, and the call
fails with the kind `timed_out`. Your app can then only call `deinit`, which
logs what sop was doing and kills sop. A timeout of `.infinite` waits forever,
so a hang there blocks the call and nothing is logged.

Creating and destroying a device are the exceptions, because some drivers
take many seconds to finish them. If your app's loop must keep running while
it waits, call `startCreateDevice` or `startDestroyDevice`, which return at
once, and check `timedOut`. After a timeout, the request is still pending. Your
app can call `extendTimeout` and keep waiting, as after `startCreateDevice` or
`startDestroyDevice`, or call `deinit`.

A frame can also hang on the GPU, which no timeout bounds. `frameRendered`
reports whether a frame has finished. Your app decides how long to wait for
it, and gives up with `deinit`.

`deinit` takes a timeout too. Before sop exits, it waits for the GPU to finish
its work and destroys its device, because some drivers can leave the GPU
misbehaving after a process exits with work still on it. If sop takes longer
than `DeinitOptions.timeout`, `deinit` records where sop is stuck and kills
it. Recording the stack takes up to 2 seconds (see
[Troubleshooting](#troubleshooting)).

Your app doesn't need to destroy its device before it exits. `deinit` has sop
destroy it.

Recovering when sop exits
--------------------------------------------------------------------------------
An error of kind `sop_exited` means that sop is gone. The error's message says
how sop exited. To recover:

1. For each window, call the `display` package's `forgetRenderer`. This keeps an
   answer to the dead sop's last frame from being taken for the new sop's.
2. Call `deinit` on the `Gpu`.
3. Start a new `Gpu`.

If sop keeps exiting, give up after a few restarts in a row with no frame shown,
since whatever killed sop will likely kill the next one too. The examples give
up after 3 restarts. On Wayland, `forgetRenderer` fails after
`display.max_forgotten_feedbacks` restarts in a row with no frame shown.

Troubleshooting
--------------------------------------------------------------------------------
sop writes its log to your app's stderr, or to the file descriptor in
`Options.sop_stderr`. `Options.sop_log_level` sets the least severe level that
sop logs, `.info` by default. At `.info`, sop's log includes the following:

- The GPU your app picked.
- How each window's frames reach the display server: dma-bufs, linear
  dma-bufs, MIT-SHM, or wl_shm.
- Why sop exited, if it did.

If sop crashes, it prints its stack trace, even for a stack overflow in one of
the driver's threads. If a call times out, sop prints the stack where it's
stuck, as described in [Handling driver hangs](#handling-driver-hangs).

If `deinit` kills sop while the driver creates or destroys a device, vow logs
which step sop was at, through `std.log` with the scope `.vow`. sop then prints
the stack where the driver is stuck. If the driver is stuck in the kernel, sop
can't print its stack, and vow logs what the kernel shows about sop instead.

When you report a problem, include sop's log at the `.info` level, and vow's
log.

Driver failures to handle
--------------------------------------------------------------------------------
Drivers sometimes fail a process's first GPU work, which plain Vulkan programs
hit too. The failure shows up in your app as one of the following:

- `createDevice` fails with the kind `device_lost`. Create the device again.
- `createDevice` fails with the kind `timed_out`, because the driver never
  finishes creating the device. Call `deinit`, and start a new `Gpu`.
- The first frame never finishes, so `frameRendered` stays false. Give up with
  `deinit`, and start a new `Gpu`.
- sop crashes in a thread of the driver's, and the next call fails with the
  kind `sop_exited`. Start a new `Gpu`.
