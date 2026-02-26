# vow: Vulkan Over the Wire

A static Linux binary can't load GPU drivers: the Vulkan loader and the
drivers it loads are shared libraries that need the system's dynamic linker
and libc. vow gives a static app the GPU through a helper process: a
dynamically linked program, embedded in the app, that owns the Vulkan
device.

## Launching the helper

The helper is embedded in the app. vow fills in its `PT_INTERP` (the
dynamic linker the kernel starts) and its libc `DT_NEEDED` with
`/usr/bin/env`'s, since those differ between systems (glibc, musl, NixOS),
and runs it from a memfd with `execveat`.

## Modules

Code in the app can't call Vulkan: there's no driver in its process. So
everything that calls Vulkan runs in the helper, as modules.

- **The helper is built from modules the app picks**, at build time. No
  code is sent at runtime. An app pays only for the modules it includes.
- **A module has two halves**, like a shader and the code that feeds it:
  the host half (in the app) writes data and commands; the helper half
  reads them and records Vulkan commands.
- **A library is a module too.** A UI library ships a module
  with its renderer; an app adds its own for its own GPU work (video, a 3D
  view). An app that doesn't want to write helper code uses a generic
  module that takes draw commands.

What vow provides between the halves:

- **Shared memory regions:** The host allocates and writes them; the helper
  half reads them, also directly as Vulkan buffers (host memory import), so
  host data is GPU-readable without a copy.
- **A command channel per module:** Small typed commands (extern structs
  both halves import) in a shared-memory ring.
- **fd passing:** dma-bufs, memfds, sync fds: a camera's or decoder's
  frames.
- **The frame:** vow begins it, calls each module's helper half to record
  into it in the order the host asked for, submits it and presents it.
- **Frame done:** Tells the host when the GPU has finished reading a
  frame's regions, so it can write them again.
- **Helper to host:** A channel for what comes back, and the helper's exit
  or crash.

## Presenting

The app owns the window and reads every event from its own connection.
The helper presents, so a frame's only hop between the processes is the
app waking the helper. The app paces frames by presentation feedback, so
the helper never wakes it.

- **Wayland: a shared socket.** The app speaks the wire protocol itself and
  makes every protocol object, the buffers included. The helper gets a dup
  of the socket, which it only writes: `attach`, `damage` and `commit` in
  one `sendto`. Only the app makes objects (libwayland servers require new
  ids in order), each process writes whole messages in a single
  `sendmsg`, and the app sends a frame's `wp_presentation.feedback` before
  waking the helper. Wayland objects belong to one connection, which is
  why the socket is shared.
- **X11: the helper's own connection.** It makes a pixmap of each image
  once with DRI3 `PixmapFromBuffers` and shows a frame with
  `PresentPixmap`, reading `IdleNotify` to know when a pixmap is free. The
  app selects Present's `CompleteNotify` on its window, which the server
  sends for every present into it, whichever client made it. X11 ids are
  global, so no sharing is needed.
- **Images are dma-bufs** the helper exports, with a modifier both the
  display server and the driver support. The app takes its own copies of
  the fds with `pidfd_getfd`.

The transport is shared memory plus one eventfd wake per frame, the
cheapest measured; an eventfd can sit in a poll set with the display
socket.

Measured on a Ryzen 5950X with a GTX 1650 (NVIDIA driver), per frame, main
threads, against the same app with the driver in process:

| | In process | Split |
|---|---|---|
| Wayland (headless labwc) | 122k instructions | 127k, one hop of about 14 µs |
| X11 (through Xwayland) | 112k instructions | 125k, one hop of about 15 µs |

Event to screen was one refresh in every case.

Not chosen:

- **The helper owning the window**, forwarding input to the app: two hops
  per frame, and its libwayland and Vulkan WSI cost twice the
  instructions.
- **Vulkan's WSI in the helper** on X11: NVIDIA's busy-waits for the whole
  present call by default (about 2.7M instructions a frame).
- **wl_shm buffers**: the GPU copies each frame into shared memory, about
  290 µs a frame on a real GPU. They remain the fallback for a compositor
  without `zwp_linux_dmabuf_v1`.
- **Forwarding the Vulkan API** to the helper: every handle is remote,
  mapped memory and `pNext` chains have to be serialized, and every call
  that returns something is a round trip.

## Open

- How a module declares its commands and regions, as types both halves
  share.
- How the host orders modules in a frame, and whether modules can share
  images (video drawn into a texture a UI samples).
- The generic module's API (see TODO: "No Graphics API").
- An in-process mode, for dynamically linked builds and other platforms,
  where the same helper half runs in the app.
- Explicit sync, needed on NVIDIA (`linux-drm-syncobj` on Wayland,
  `PresentPixmapSynced` on X11): the experiments wait for the GPU before
  presenting.
- Resource lifetimes across modules.
- What the app does when the helper dies: fall back to the CPU.
- X11 on a native Xorg; the pixmap depth (the experiments assume 24).
