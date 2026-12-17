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
uses, and runs it. sop then loads the Vulkan loader, `libvulkan.so.1`, with
`dlopen`.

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

What vow doesn't render
--------------------------------------------------------------------------------
Vow renders with part of Vulkan. It leaves out the following:

- Depth and stencil buffers.
- Multisampling (MSAA).
- Rendering into a texture. A draw targets a window or an image, and only the
  app reads an image back.
- Mipmaps.
- Compute pipelines.
- Texture formats other than BGRA8, RGBA8, RG8 and R8 UNORM, and BGRA8 and
  RGBA8 sRGB.
- Samplers that clamp to a border color.
- Sizes chosen at run time. Your configuration fixes each texture's size, each
  buffer's size, and each frame's limits at build time.
- Blending in linear light. Frames are BGRA8 UNORM, so blending works on the
  stored values, as they're encoded.

What a shader can use
--------------------------------------------------------------------------------
Vow creates its Vulkan device with only these features that shaders depend on:

- `runtimeDescriptorArray` and `shaderSampledImageArrayDynamicIndexing`, so a
  shader can index the texture and sampler arrays with a value from its push
  constants.
- `bufferDeviceAddress`, so a shader can read a buffer through the address in
  its push constants.

A shader that needs any other feature is invalid on vow's device, and nothing
reports it. Examples are 64-bit integers (`shaderInt64`) and an index into the
texture array that differs within a draw (`nonuniformEXT`).

A window's first pass that uses `load` starts with undefined contents. Depending
on how sop presents the window, those contents are a buffer's older frame or the
last frame. Draw every pixel, or clear it.

Getting started
--------------------------------------------------------------------------------
The `examples` directory holds complete apps that draw into a window on X11 or
Wayland:

- `triangle` draws a spinning triangle.
- `video` plays generated video, which it uploads into textures each frame.
- `modules` draws the triangle over a backdrop from a library, which brings
  its own pipelines.
- `c_triangle` is the triangle example in C.

To run an example, run `zig build <name>` in the `examples` directory, such as
`zig build triangle`.

To use vow in a Zig app:

1. Add vow as a dependency in your `build.zig.zon`.
2. In your `build.zig`, import a `vow_template` module from vow:

   ```zig
   const vow_dep = b.dependency("vow", .{});
   const vow_template = vow_dep.module(b.fmt("vow_template-{t}-safe-unstripped", .{
       target.result.cpu.arch,
   }));
   exe.root_module.addImport("vow_template", vow_template);
   ```

   The `vow_template` module embeds sop, which reads your configuration when it
   starts. vow has no build options. Instead, the name you import,
   `vow_template-<arch>-<mode>-<strip>`, sets how sop is built:

   - `<arch>` is `x86_64` or `aarch64`.
   - `<mode>` is `safe` for ReleaseSafe or `small` for ReleaseSmall. It doesn't
     need to match your app's mode.
   - `<strip>` is `unstripped` or `stripped`. A stripped sop leaves out its
     debug information, so its crash and hang reports give only addresses.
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
       .window_buffering = .double_buffered,
       .modules = .{ .app = .{ .pipelines = &.{...} } },
   });
   ```

   `window_buffering` sets how many images each window has, which it shows
   its frames from in turn: `.double_buffered` or `.triple_buffered`.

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
3. `allocDeviceList` and `readDevice` list the GPUs, so your app can pick one.
4. `createDevice` creates a Vulkan device on the GPU your app picked, from that
   list. `deallocDeviceList` then frees the list.
5. `attachWindow` gives sop a window to present into. On Wayland,
   `newWindowImages` then returns the window's images. Your app creates a
   `wl_buffer` for each image, and passes them to `setWindowBuffers`.
6. For each frame, your app makes these calls:
   1. `windowReady` says whether the window can take a frame. It returns
      false while the window's last frame is in flight.
   2. `beginFrame` returns the window's `Frame`, which takes the frame's
      uploads, passes, clips, and draws in order. Each pass draws the draws
      after it.
   3. `submit` hands the frame to sop.
   4. `frameShown` tells vow that the display server showed the frame. Call it
      at Present's `CompleteNotify` event on X11, or at the frame's
      presentation feedback on Wayland.

   Check `frameFailure` before each wait on `Gpu.fd()`, because any call that
   reads from sop can take a failed frame. See
   [Recovering when a frame fails](#recovering-when-a-frame-fails).
7. `deinit` ends sop, which first destroys its device.

To draw without a window, name images with `ImageId` and configure them in
`images`, as with windows. If your app has no display server, pass `.headless`
as `Options.display`. Then make these calls in place of steps 5 and 6:

1. `createImage` has sop create an image of the size your app gives.
2. `beginImageFrame` returns the image's `Frame`, and `drawImage` has sop draw it.
3. When `imageDrawn` returns true, `imagePixels` returns the image's pixels.

The following rules apply to every call:

- Make one call at a time. A `Gpu` isn't safe to use from two threads at once.
- Call `Gpu.init` from a thread that outlives the `Gpu`. The kernel kills sop
  when that thread exits, so sop can't outlive your app, even when it's stuck
  in the driver.
- Until `deinit`, don't let anything else in your app reap sop, which is your
  app's child process. Don't call `waitpid(-1)`, and don't set SIGCHLD to
  `SIG_IGN`. Vow reads how sop exited from its exit status.
- Poll `Gpu.fd()` along with the display server's socket. When `Gpu.fd()` is
  readable, call `dispatch`. If a call timed out, call its resume variant
  instead. See [Handling driver hangs](#handling-driver-hangs).
- Each call that talks to sop takes an error out-parameter. The error's `kind`
  says how to respond, and the error formats with `{f}`.
- Calling the API incorrectly is a bug in your app. With runtime safety, vow
  panics, and the stack trace shows where. Without runtime safety, misuse is
  undefined behavior, like Zig's own safety checks.

Using vow from C
--------------------------------------------------------------------------------
vow's C API is `include/vow.h`, which the static library libvow implements.
libvow embeds sop, as `vow_template` does. libvow calls the C program's libc
for functions such as `memcpy`. It calls the compiler's runtime library for
128-bit integer arithmetic. Every symbol that libvow defines starts with
`vow_`, so the program keeps its own libc functions.

The program must define `vow_on_panic`. libvow calls it for every panic, which
only a bug in the app or in vow causes. `vow.h` describes when libvow panics,
and the function's arguments.
`examples/c_triangle` is a complete app in C.

To build libvow, run `zig build` in vow's directory. It installs these files:

- `zig-out/lib/libvow-<arch>-<mode>-<strip>.a`, one library for each variant
  of sop. The parts of the name mean the same as in the module names above. An
  example is `libvow-x86_64-safe-unstripped.a`.
- `zig-out/include/vow.h`.

A Zig build links libvow with `vow_dep.artifact("vow-<arch>-<mode>-<strip>")`.
The artifact also adds `vow.h` to the include path.

The C API makes the same calls as the Zig API, in the same order, with these
differences:

- Each `Gpu` function is a `vow_` function, such as `vow_create_device` for
  `createDevice`.
- The app passes its configuration to `vow_init` as C arrays, and names each
  window, image, pipeline, texture, sampler, and buffer by its index.
  `vow_init` checks the configuration at run time, where Zig checks it at
  compile time. A mistake in the configuration is API misuse, so with runtime
  safety, `vow_init` panics on the first run.
- Each call that can fail returns `false` and fills its error, which holds a
  kind and a message.

Handling driver hangs
--------------------------------------------------------------------------------
A driver can hang in any call, and sop does one thing at a time. So every call
that can block takes a timeout as its last argument. Pass `.default` for 5
seconds. The timeout bounds how long that call blocks, and nothing after it:

```zig
try gpu.createDevice(&err, index, modifiers, .{ .explicit_sync = true }, .default);
```

A timeout of 0 never blocks. The call takes only what sop has already sent,
and fails with `timed_out` if that isn't its reply. A timeout of `.infinite`
never ends the call's own wait, so a hang there blocks the call and nothing is
logged. A call that waits for earlier work still fails at that work's timeout,
which the next paragraphs describe.

Some calls leave sop work to do after they return. Each of these calls takes
that work's own timeout in its options:

| Call | Option | Bounds sop |
|---|---|---|
| `submit` | `frame_timeout` | taking the frame, and finishing it once the GPU is done |
| `drawImage` | `draw_timeout` | drawing, and finishing once the GPU is done |
| `detachWindow`, `resizeWindow` | `retire_timeout` | freeing the window's renderer once the GPU is done |
| `destroyImage` | `retire_timeout` | freeing the image's renderer once the GPU is done |

A later call that waits for sop to finish such work fails at its own timeout or
at the work's, whichever comes first.

When a timeout passes, the call fails with the kind `timed_out`, and its
request is still out. Your app then has two choices:

- To wait longer, call the function's resume variant, such as
  `createDeviceResume` after `createDevice`. It takes only a timeout, and waits
  up to that long more. Meanwhile your app can do other work, such as drawing on
  the CPU. The `Gpu`'s `fd` turns readable once sop sends what the call waits
  for, so a resume made then doesn't block.
- To give up, call `deinit`. It has sop print the stack where it's stuck, logs
  what sop was doing, and kills sop.

Until your app resumes the call or calls `deinit`, calling `dispatch` or any
function that has a resume variant is API misuse. Calls that have no resume
variant, such as `frameRendered`, are still allowed. Your app sees no news
from sop until then. `imageDrawn`, `imageFailure` and `frameFailure` keep
their values until the call resumes. `frameRendered` still changes.

`readDevice` has no resume variant. To wait longer after it times out, call
`readDevice` again.

Some drivers take many seconds to create or destroy a device. If your app's
loop must keep running while it waits, call `createDevice` or `destroyDevice`
with a timeout of 0. The call sends the request and returns `timed_out` at
once. Poll `fd` with your app's other fds, and when it's readable, call
`createDeviceResume` or `destroyDeviceResume`, until it doesn't time out.

A frame can also hang on the GPU, which no timeout bounds. `frameRendered`
reports whether a frame has finished. Your app decides how long to wait for
it, and gives up with `deinit`.

`deinit` takes a timeout too. Before sop exits, it waits for the GPU to finish
its work and destroys its device, because some drivers can leave the GPU
misbehaving after a process exits with work still on it. If sop takes longer
than the timeout, `deinit` records where sop is stuck and kills it. Recording
the stack takes up to 2 seconds (see [Troubleshooting](#troubleshooting)).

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
since whatever killed sop will likely kill the next one too. The examples
restart sop after any vow error, not only `sop_exited`, and give up after 3
restarts in a row. On Wayland, `forgetRenderer` fails after
`display.max_forgotten_feedbacks` restarts in a row with no frame shown.

Recovering when the compositor refuses dma-bufs
--------------------------------------------------------------------------------
A Wayland compositor can advertise dma-buf modifiers and then fail the buffers
of images that use them. KWin's QPainter renderer does this. The `display`
package then reports the `.window_buffers_refused` event instead of
`.window_buffers`, and the window has no buffers. To recover:

1. Restart sop, as in [Recovering when sop exits](#recovering-when-sop-exits).
2. Pass `createDevice` no modifiers. Sop then presents every window through
   shared memory.

Recovering when a frame fails
--------------------------------------------------------------------------------
A window's frame fails when `frameFailure` returns an error for the window.
The failed frame is never shown, and the window takes no frame until
`resizeWindow`. The error's kind says how to respond:

- `device_lost` means that the device is gone. Detach every window, destroy
  every image, and destroy the device. Then create the device, attach the
  windows, and create the images again. Or call `deinit`, and start a new
  `Gpu`.
- `other` means that nothing can recover the frame. Report the error's
  message.

An image's draw fails the same way, through `imageFailure`, with the same
kinds. The image takes no draw until your app destroys it and creates it again.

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
- `createDevice` fails with the kind `timed_out`, because the driver is slow
  or never finishes creating the device. Call `createDeviceResume` to wait
  longer, or give up: call `deinit`, and start a new `Gpu`.
- The first frame never finishes, so `frameRendered` stays false. Give up with
  `deinit`, and start a new `Gpu`.
- sop crashes in a thread of the driver's, and the next call fails with the
  kind `sop_exited`. Start a new `Gpu`.
