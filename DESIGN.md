Design and decisions
================================================================================
This file describes what vow is built to do, and why. It's for anyone who
changes vow. Code that departs from it is a bug, unless this file changes
first, with the decision and its reason. Where a property can be checked, its
section says how: a test, or a check by hand where no test can.

The driver runs in its own process
--------------------------------------------------------------------------------
The Vulkan driver never loads in the app's process. It loads in sop, the shared
object process, which is a dynamically linked program embedded in the app. If
the driver crashes or hangs, only sop is affected. The app notices, and decides
what to do.

sop is built with the app's vow, from the same source, so the two always
match. The protocol between them and the layout of their shared memory carry
no version, and any release can change them.

No build options
--------------------------------------------------------------------------------
Instead of using build options (i.e. arch/optimize_mode/stripped) to configure
vow, it puts all of its options into the name of the zig module and C library
it provides, of the form:

```
Zig Module: vow_template-<ARCH>-<MODE>-<STRIPPED>
C Library:           vow-<ARCH>-<MODE>-<STRIPPED>

ARCH: x86_64 or aarch64
MODE: safe or small
STRIPPED: stripped or unstripped
```

This is to work around a limitation of zig's build system. Zig makes a
separate instance of a package for each set of options that it's asked for.
A realistic case is an app that uses a library that also draws with vow. The
library depends on vow for `vow_config`, to declare its pipelines. The app
depends on vow for `vow_template`:

```
// The library's build.zig. It only needs vow_config, so it passes no options.
const vow_config = b.dependency("vow", .{}).module("vow_config");

// The app's build.zig. It picks sop's architecture.
const vow_template = b.dependency("vow", .{ .arch = .x86_64 }).module("vow_template");
```

The two packages asked for vow with different options, so the build has two
instances of vow. The app's `vow_template` imports `vow_config` from one
instance, and the library imports it from the other. The same file then
belongs to two modules, and zig fails the build with "file exists in modules
'vow_config' and 'vow_config0'". The same failure happens with any module that
vow exports.

We can avoid this discrepancy by having no build options.

sop never outlives the app
--------------------------------------------------------------------------------
sop asks the kernel, through `PR_SET_PDEATHSIG`, to kill it when the thread
that called `Gpu.init` exits. The kernel kills sop even when sop is stuck in the
driver. sop polling a pidfd of the app wouldn't cover that case, because a sop
stuck in the driver polls nothing.

Enforced by: `test/orphan`, whose app stops sop and exits without
`Gpu.deinit`. sop never sees its socket close, so the kernel has to kill it.

sop also ends only with the app. A terminal sends some signals to the app's
whole process group, which includes sop: `SIGINT` for Ctrl-C, `SIGQUIT`,
`SIGTSTP`, and `SIGHUP`. A shell's `kill %1` and a systemd stop send `SIGTERM`
to the group. sop ignores all five. To close cleanly on Ctrl-C, an app
handles `SIGINT` and calls `Gpu.deinit`, so sop destroys its device before it
exits.

Enforced by: `test/create`, which sends sop those signals, then has it create
a device and exit cleanly at `Gpu.deinit`.

sop destroys its device before it exits
--------------------------------------------------------------------------------
`Gpu.deinit` closes sop's socket instead of killing sop. sop then waits for the
GPU to finish the device's work, destroys the device, and exits. `Gpu.deinit`
kills sop only in two cases:

- sop takes longer than the app's timeout, 5 seconds by default.
- sop is stuck in a driver call that the app already gave up on.

This works around badly written drivers. When a process exits with its device
alive, the kernel driver tears the device down, possibly while the GPU still
runs the device's work. Drivers test that path far less than
`vkDestroyDevice`, and a driver that gets it wrong can leave the GPU
misbehaving for every process that uses it next. During vow's tests, which
kill sop with work on the GPU, NVIDIA's driver logged GPU faults: Xids 31, 32,
and 69. vow can't fix a driver, but it can keep to the cleanup path that
drivers are tested on.

A lost device is the exception at `Gpu.deinit`. Nothing of it is left on the
GPU, so exiting frees it safely. Freeing it would start with a wait, and
NVIDIA's driver has hung in a wait for a process's first submit. So sop exits
without destroying it.

When the app destroys a lost device itself, sop frees everything it made. The
Vulkan spec counts what a submit used as in use until a wait returns, even on
a lost device, and says that such waits return. So after a submit that loses
the device, sop waits for the device to go idle before it destroys anything
that the submit used.

When the app exits without `Gpu.deinit`, the kernel still kills sop, as the
section above describes. Drivers have to survive that too, but it isn't the
common path.

Enforced by: `test/create`, which hangs a driver call in each step of sop
destroying its device at `Gpu.deinit`. Each call has to be reached, so a sop
that exits without destroying its device fails the test. `Gpu.deinit` has to
wait out its timeout, log the step, and kill sop, whose log has the stack where
it's held. When a driver call there fails instead, vow's log has to say how
sop exited, and sop's log has to name the call. With the device lost, sop has
to exit without destroying it. `test/stall` leaves a frame on the GPU that
never finishes, and checks that `Gpu.deinit` logs sop waiting for the GPU. It
also loses the device in a frame, and recovers in the same sop, which
runtests runs under the validation layer. `test/create` loses the device in
the submits of `destroyImage` and `destroyDevice`.

Everything shared has a fixed slot
--------------------------------------------------------------------------------
Everything that crosses between the app and sop has a fixed slot, declared at
build time in the app's configuration. The configuration declares the windows,
images, pipelines, textures, buffers, and each frame's limits.

Every app that imports the same `vow_template` variant embeds the same sop.
At build time, vow turns the configuration into tables of fixed-size records
with no names or pointers, and checks them with sop's own check. At start it
writes them into a sealed memfd, and sop checks them once. The seals keep the
memfd as sop checked it. From the tables, both processes compute one layout
of their shared memory with the same code in `proto`. vow seals the shared
memfd's size, so the memory can't shrink under sop's mapping.

Each window and image has a frame in the shared memory: its counts, then its
uploads, passes, draws, clips and push constants, each array as long as its
limit. A pass runs from its first draw to the next pass's. A draw is 12 bytes:
its pipeline, its clip and its counts. Its push constants follow the previous
draw's, so sop finds them by summing push sizes as it records the draws. sop
reads each record once and checks it before using it. Every pipeline shares one
pipeline layout, so sop binds the descriptor set once per frame, and binds a
pipeline or sets a scissor only when it changes from the draw before.

Only a thin layer depends on the configuration
--------------------------------------------------------------------------------
`configure` returns the only code that the app's configuration shapes. That
code holds the enums that name the windows, images, and modules, the arrays
that those enums size, and wrappers that turn each enum into an index. The
rest of vow is in the `impl` module, which works in indices and slices.
It compiles the same way for every configuration.

The C API, libvow, wraps `impl` too. C has no comptime, so libvow
serializes the app's configuration at run time with the same code that
`configure` runs at compile time, and checks it the way sop does.

Creating a resource is a round trip
--------------------------------------------------------------------------------
The app waits for sop's reply when it creates or changes a resource. That
covers these calls:

- Attaching and resizing windows.
- Creating images.
- Creating the device.

The reply carries any error, so the error comes back from the call that caused
it. These calls are rare, so the wait costs little.

On X11, the server makes a window's pixmaps after sop replies. If the server
refuses one of those requests, the window's frame in flight fails with the kind
`other`. If no frame is in flight, the window's next frame fails. sop frees what
the refused requests may have made, and the next resize makes the pixmaps
again. sop tells the server's errors apart by the sequence numbers of each
window's requests.

The app picks its device from a list that sop keeps
--------------------------------------------------------------------------------
`allocDeviceList` has sop enumerate the GPUs once and keep the list. The app
reads each device with `readDevice`, and passes the index of the one it picks
to `createDevice`, which takes the GPU from the list. `deallocDeviceList` then
frees the list.

A single call that returns the list, such as `listDevices`, can't match this.
The list would be gone by the time the app calls `createDevice`, so sop would
have to enumerate the GPUs again. A GPU can appear, disappear, or move in the
order in between, so the app's index could name a different device. Because
sop keeps the list, `createDevice`'s index always names the device that the
app read.

sop enumerates the GPUs only once, and that list is its only allocation. sop
sends one device per `readDevice` reply, so the list can hold any number of
devices.

createDevice makes what the configuration declares
--------------------------------------------------------------------------------
`createDevice` compiles every pipeline, and makes every texture and sampler,
before it returns. So a frame never waits for a compile. Each compile is a step
of `createDevice`, which its timeout bounds, and which vow logs when sop gets
stuck in it. sop keeps no pipeline cache on disk, so every `createDevice`
compiles every pipeline.

A sampler takes the filter and the address mode that the configuration names.
The address mode applies in each direction.

Every wait for sop has a timeout
--------------------------------------------------------------------------------
Drivers have hung in `vkCreateDevice` and while destroying a device. Any other
driver call can reach the same stuck kernel driver. So vow bounds every wait for
sop with one of two kinds of timeout:

- Each call that can block takes its own timeout as its last argument, 5
  seconds with `.default`. It bounds only how long that call blocks. With 0, the
  call takes only what sop has already sent, and never blocks.
- Work that a call leaves sop after it returns has its own timeout, which the
  call takes in its options. Each one starts when sop starts the work.

This table lists the work that outlives its call:

| Work sop does               | Timeout                                                               |
| --------------------------- | --------------------------------------------------------------------- |
| Taking or finishing a frame | `submit`'s `frame_timeout`                                            |
| Drawing an image            | `drawImage`'s `draw_timeout`                                          |
| Freeing a retired renderer  | `retire_timeout` of `detachWindow`, `resizeWindow`, or `destroyImage` |

A request's work is separate from the call's wait, so an app can make one call
return at once without shortening the work's limit. A later call that waits for
sop to finish the work fails when the work's timeout or its own runs out,
whichever comes first. A Resume waits only its own timeout, because the app
asked to wait longer.

A call with a reply waits up to its timeout for the reply, from sop's ack. sop
acks the request as soon as it reads it, so the wait measures only the
request's own work. Once vow has the reply, whatever is left of the request,
such as sop returning to its main loop, counts against the next call's
timeout. The same holds for a request without a reply, from when vow sends it.
An image draw is the exception: sop can finish the draw while it serves the
request, under the draw's timeout.

An app that would rather hang than give up passes `.infinite`, which waits
forever. `Gpu.deinit` takes its own timeout, for how long sop can take to
destroy its device and exit.

The wait for the ack has no timeout. vow sends a request only after it claims
sop in sop's main loop, as the next section describes. Between the claim and the
ack, sop does no work. It wakes from poll, reads the request, and writes the
ack. So the ack takes only a round trip through the kernel. A timeout on the ack
could fire only on a bug in sop, or on a machine too loaded to schedule sop.

vow always tracks what sop is doing, as one of these states:

- sop is idle in its main loop.
- sop is out of its main loop, and vow waits for it to return before vow sends
  a request.
- vow waits for sop to ack a request.
- sop serves a request, and vow waits for the reply.

Each ack and reply names its request. vow checks each one against the request
it waits on, and panics on one it isn't waiting for.

When a timeout passes, the call fails with the kind `timed_out`, and its
request stays out. The error's message names what sop was doing. vow writes
each request to its buffer at the call and sends it once it claims sop, so it
never keeps the app's memory. The call's Resume, such as `createDeviceResume`,
picks up where the wait stopped. Until then, any other call that talks to sop,
the timed-out call included, is API misuse. Calls that only touch shared memory, such as
`submit`, stay valid. sop takes a frame submitted then as one submitted just
before the call, except for a window whose detach timed out, which takes none. `Gpu.deinit` instead has sop print
its stack, logs what sop was doing, and kills sop.

A timeout of 0 makes a call return at once, so an app can start a request and
poll sop's socket, calling the Resume each time it's readable. The first call
may not send the request: if sop is still serving the last one, the claim times
out first.

vow takes a message from sop only once all of it came. A wait that times out
partway leaves what came in vow's reader, so no bytes are lost when the call
resumes. vow receives from sop's socket only with `MSG_DONTWAIT`. Between
receives, vow polls the socket until the wait's deadline. One deadline
therefore bounds each wait, and a timeout of 0 never blocks. `dispatch` takes
no timeout. It receives once, and leaves part of a message in the reader for
a later call.

sop sends each reply that carries fds in one `sendmsg`. If that send is
short, sop exits. The fds arrive with the reply's first byte, and vow holds
them until the rest of the reply arrives. If sop exits first, vow closes the
fds.

Enforced by: `test/create`, whose test layer hangs a driver call in a request,
and in an image draw. The test checks the error, vow's log, and sop's stack. It
also calls `allocDeviceList`, `createDevice`, and `destroyDevice` again after
they time out, and checks that the second call gets the reply once the layer
lets sop go. `test/race` holds sop between a reply and its return to its main
loop. The next call then has to time out at its own timeout. The test also
cuts a reply short after its header. A Resume then has to time out at its own
timeout while it waits for the rest, and the next Resume has to take the whole
reply. Last, the test cuts short a reply that carries an fd. The call then has
to report `sop_exited` and leave no fd open.

vow says how sop exited
--------------------------------------------------------------------------------
vow notices that sop exited when sop's end of their socket hangs up. A child
that the driver forked can still hold sop's end, so the socket never hangs up.
When a wait for sop ends, vow therefore checks sop's exit status with `waitid`
and `WNOHANG`. If sop has exited, the call reports `sop_exited` with how sop
exited, instead of a timeout. A wait that has no timeout, for what sop does at
once, checks every second.

vow identifies sop by its pid. sop stays the app's unreaped child until
`Gpu.deinit` reaps it, so its pid names no other process.

Enforced by: `test/create`, whose test layer forks a child that holds sop's
socket, then exits sop. A `createDevice` then has to report sop's exit code at
its timeout. A second sop exits that way while it destroys its device at
`Gpu.deinit`, which has to log sop's exit code.

vow knows whenever sop is out of its main loop
--------------------------------------------------------------------------------
Whenever sop leaves its main loop, vow knows what sop is doing, and learns when
sop returns. So a request never waits behind work that vow doesn't know about,
and sop acks every request right away. A late ack can only be a bug in sop.

vow and sop record who has sop in their shared memory, in `Status.owner`. The
shared memory also holds what sop is doing, and when sop started it. Each
process changes `Status.owner` with compare-and-swap, so neither misses the
other's change. The owner changes as follows:

- Before sop leaves its main loop for work of its own, sop moves the owner from
  idle to operating. That work includes taking or finishing a frame, finishing
  an image draw, freeing a retired renderer, and reading the display server's
  messages.
- sop starts out operating, and stays operating until it first reaches its
  main loop.
- Before vow sends a request, vow claims sop by moving the owner from idle to
  request.
- If sop is operating or serving a request, vow can't claim sop. vow marks the
  owner instead, to ask sop to say when it's done.
- When sop returns to its main loop and finds the owner marked, sop tells vow.
  After a request, sop sends `released`, which names the request. After its
  own work, sop sends `returned`, which names its last operation. vow then
  claims sop again.

While vow waits for sop to return, the claiming call's timeout bounds the wait,
and so does the timeout of sop's current work, from when sop started it. While
sop serves a request, everything sop does counts as part of the request. That
includes frames that sop finishes while it waits for the X server's reply.

Both processes enforce the protocol. vow sends nothing to sop until its claim
succeeds. sop exits for API misuse if a request arrives without a claim.

sop stores when it starts an operation, then the operation. vow reads them in
the other order, so it can read the last operation with the next one's start.
When a wait runs out, vow reads both again, and keeps waiting if either
changed.

Enforced by: `test/create`, which hangs an image draw. The test checks that a
request, and a request without a reply, both time out behind the draw without
vow sending them. The test also writes a request to sop's socket without a
claim, and checks that sop exits for API misuse. `test/race` uses ptrace to
stop sop at two points and claims sop there. One is a wake of the frame
eventfd that finds no frame, where sop's `returned` has to name the wake. The
other is between sop's two stores, where vow's timeout has to name the next
operation, with that operation's timeout.

The app wakes sop once per frame
--------------------------------------------------------------------------------
The app owns its windows and reads every event. For each frame, the app writes
the frame into shared memory and wakes sop once, through an eventfd. sop renders
the frame and presents it straight to the display server. sop never wakes the
app for a frame. A frame is one window's, so an app that submits several
windows writes the eventfd once for each.

sop reaches the display server differently on each protocol:

- On Wayland, sop writes to the app's own connection, and never reads from it.
  The app makes every Wayland object, since a compositor takes a client's new
  ids only in order. sop attaches buffers to its windows' surfaces and
  commits them, and the app never does either.
- On X11, sop has its own connection. The app paces its frames by Present's
  `CompleteNotify` events on its window.

On Wayland, each process sends only whole messages, in sends small enough that
a unix stream socket queues each one whole. So neither process's message can land
in the middle of the other's, even when `Gpu.deinit` kills sop in a send. The
app requests a frame's presentation feedback, and flushes the connection,
before it submits the frame. The request then reaches the compositor before
sop's commit.

The wake is an eventfd rather than a message on the socket, for two reasons. In
measurements, the eventfd woke sop a few microseconds sooner. The eventfd also
coalesces, so several submits that sop hasn't read yet wake it once. Spinning
on shared memory was ruled out, because it burns a core, and it falls apart
when both processes share one core.

Pixels never cross between the processes
--------------------------------------------------------------------------------
Frame and buffer data is never copied between the app and sop. The GPU reads
the app's buffers where the app wrote them. The GPU writes each frame once,
straight into the memory that the display server or the app reads.

Checked by hand: follow each frame's and buffer's bytes from where they're
written to where they're read, in sop's renderer and presenters and in vow, and
count the copies.

Measuring would check it too. For each frame, record sop's CPU time and the time
from submit to present, across window sizes, on each path. sop's CPU time should
stay flat as the window grows, because the GPU moves every byte. A CPU copy
shows up as a cost that grows with the window's area. Without dma-bufs, a frame
should take longer than with them only by the GPU's copy. No test measures this
yet.

How frames reach the display server
--------------------------------------------------------------------------------
sop hands each window's frames to the display server in one of three ways. It
takes the first way that works:

1. Dma-bufs that sop renders into. This way needs all of the following:
   - sop renders with the GPU that the display server uses.
   - The driver exports dma-bufs.
   - The display server takes dma-bufs with modifiers, and says which GPU it
     uses. That takes DRI3 1.2 on X11, or linux-dmabuf 4 on Wayland.
2. Linear dma-bufs that the GPU copies each frame into. This way is for X
   servers with DRI3 1.0 or 1.1, such as Xorg with NVIDIA's own driver. sop
   has to render with the X server's GPU, and the driver has to copy into
   linear images and export them as dma-bufs.
3. Shared memory that the GPU copies each frame into. sop presents the frames
   through MIT-SHM on X11, or wl_shm on Wayland.

The second way exists because DRI3 before 1.2 takes a dma-buf without a
modifier. The X server's driver then decides how to read the buffer, and this
way needs it to read the buffer as linear. NVIDIA's Xorg driver does. NVIDIA's
Xwayland reads it as block-linear, but Xwayland has DRI3 1.2, so sop never
takes this way there.

NVIDIA's Vulkan driver can't render into a linear image, but it can copy into
one. On a GTX 1650 at 1920x1080, the copy took 0.11 ms per frame. The third way
took 1.9 ms, most of it in the X server's `ShmPutImage`.

The third way happens in cases like these:

- sop renders with the other GPU of a hybrid laptop.
- The display server renders in software.

In the second and third ways, the GPU does the copy, so the app never needs a
CPU renderer of its own. The alternative was for vow to report that it can't
present, and for the app to draw with the CPU. That would be slower, and every
app would need a second renderer.

On X11, vow requires MIT-SHM, even where every window would get dma-bufs. The
app connects to the X server before it can know which path its windows take. No
X server seen so far has DRI3 1.2 without MIT-SHM. If one turns up, MIT-SHM can
become optional.

Checked by hand: on Xorg with NVIDIA's driver, run `cycle <layer dir> inherit
linear_dmabuf`, which checks that each window presents through linear dma-bufs.
`zig build cycle` in `test` runs the cycle test on Xwayland, whose DRI3 is 1.2.
Adding `dri3-1.0` to its arguments forces the same path, except on NVIDIA's
Xwayland, which reads the dma-bufs as block-linear.

Explicit sync commits a frame once the GPU is done
--------------------------------------------------------------------------------
On Wayland, when the compositor takes linux-drm-syncobj-v1 timelines, each
dma-buf buffer gets a DRM syncobj timeline. For each frame, sop waits for the
frame's sync file to fire, which means the GPU is done. Then sop signals the
frame's acquire point and commits the buffer. The compositor signals the
buffer's release point once it's done with the buffer. sop waits for that point
before it renders into the buffer again.

sop could commit sooner, by importing the frame's sync file into the acquire
point when the app submits the frame. The compositor would then wait for the
GPU itself. vow doesn't do this, for three reasons:

- The benefit is unknown. It could help a frame that the GPU finishes just
  before the compositor's next repaint. The compositor would already have the
  commit, so sop's wake-up and commit couldn't make the frame miss that
  refresh. No measurement shows how often that happens, or whether latency
  drops at all.
- It can show a frame that failed. Today a frame that fails on the GPU, such as
  on a lost device, is never committed, and the window keeps its last good
  frame. With the earlier commit, the compositor shows the failed frame once
  its fence signals with the error.
- It adds complexity to sop's frames. A frame could be shown before sop sees
  the GPU finish it, so sop would track a new state in its most critical path,
  and `frameShown` would have to set the frame's rendered flag too.

Before reconsidering it, measure on a compositor with linux-drm-syncobj-v1 how
often a frame misses a refresh that the earlier commit would have made.

Memory the GPU and the CPU share
--------------------------------------------------------------------------------
The app's buffers live in memory that the app, the GPU, and the display server
all reach. sop gets that memory in one of two ways, depending on the driver:

- If the driver can import a shared mapping (`VK_EXT_external_memory_host`), sop
  imports the memfd that the app and the display server already map.
- If the driver can't, sop allocates host-visible memory and exports it as a
  dma-buf, which the app and the display server then map. RADV takes this path,
  because amdgpu refuses memory backed by a file.

sop tries the import in `createDevice`, so each driver takes the path that works
on it, not one guessed from its name. The memory belongs to the device, so a
buffer is valid only while a device exists. Each `createDevice` starts the
buffers over, on every driver alike.

Checked by: running the tests through a Vulkan layer that refuses imports of
memory backed by a file, as RADV does. With the layer, a driver that accepts
imports takes the export path instead. The check needs a driver that exports
host-visible memory as a dma-buf. NVIDIA's driver does, and lavapipe can't
without udmabuf.

Old drivers stay supported
--------------------------------------------------------------------------------
vow has to work on the drivers people already have. A feature that needs a
newer driver is optional, never the only path. vow has no permanent floor for
drivers. vow requires Vulkan 1.3, because vow started there, and
`allocDeviceList` marks an older device as missing it. Supporting an older
driver is worth considering when one comes up.

Every failure can be diagnosed
--------------------------------------------------------------------------------
Two processes, a display server, and a GPU driver give a problem many places to
hide. Many failures, such as driver hangs, happen too rarely to reproduce. So
vow is only usable if each failure carries the evidence that finds its cause.

This is vow's main measure of quality. A failure that leaves out what's needed
to find its cause is a bug in vow. So is a failure path that no test covers.
Four rules follow:

- Evidence is opt-out. vow's defaults keep everything that finds a failure's
  cause, in every build mode. An app loses evidence only by choosing to.
- Every place vow can hang, and every failure it can report, has a test, and
  each such test runs in all four build modes.
- Each such test injects a fault and checks that the evidence points at that
  fault, not only that evidence exists.
- Tests never change sop or vow, so they test the code that apps ship. A
  fault comes in through what sop doesn't control: the Vulkan driver, which
  a test layer stands in for at each entry point, and sop's other inputs,
  such as the app's requests and the display server, which the test drives.

vow keeps this evidence:

- Errors carry their cause, such as the Vulkan result, the errno, or what the
  display server sent.
- sop logs to its stderr, including its errors and why it exits. The app can
  have sop inherit the app's stderr, or pass any fd for sop to log to.
- sop stores each step of `createDevice` and `destroyDevice`, and of
  destroying its device at `Gpu.deinit`, in the memory it shares with the
  app, before taking the step. The last step is sop exiting. When the app
  gives up on sop in one of them, vow logs the step. The step says where sop
  is stuck even when sop's stack can't, since sop can be stripped or unable
  to print. sop can't print while it exits, and after a GPU fault NVIDIA's
  kernel driver can take seconds to free what an exiting sop had.
- When sop finds its device lost, it logs where. That's `vkCreateDevice`,
  with how long it took, or a wait or submit, and for a frame, its submit
  number and the time since that submit. It logs its pid, which NVIDIA's
  kernel driver names in its log of the fault, an Xid line. After a wait or
  submit, it also logs what the driver reports through `VK_EXT_device_fault`,
  or that the driver has no such report.
- When `Gpu.deinit` gives up on sop and kills it, sop first prints the stack
  that it's stuck on. vow signals sop and waits up to 2 seconds for it to
  print and exit. A call that times out leaves sop alone, so it prints no
  stack.
- Zig can't unwind through code without unwind information, which NVIDIA's
  driver has. So sop also prints the words on its stack that point just past
  a call instruction, and its executable mappings. The words include the
  return addresses, which the mappings place in a library.
- A crash on any thread prints its trace, even a stack overflow. Zig gives
  sop's own threads a signal stack to handle the fault on, and sop exports
  `pthread_create`, so each thread the driver starts gets one too. A stack
  overflow's recursion prints as one frame with a count, through a patch to
  Zig's standard library. When two threads crash at once, the first prints
  its trace, and the other waits up to 5 seconds for it to finish.
- sop can fail to exit in time. A thread in an uninterruptible wait in the
  kernel can't run the signal's handler, and a thread running in the kernel
  keeps sop from exiting. In a hang caught on NVIDIA's driver, a sop thread
  ran in the kernel. If sop doesn't exit in time, vow logs what the kernel
  shows its parent about sop:
  - Each thread's state, kernel wait, and syscall, with its stack and
    instruction pointers.
  - sop's executable mappings.
  - For each thread the kernel shows a stack pointer for, the words on its
    stack that point just past a call instruction.

  The kernel doesn't show the other registers, so vow can't unwind the
  stacks. Reading sop's mappings and memory waits for sop's `mmap_lock`,
  which a stuck sop thread can hold, and nothing can end that wait. So a
  child process of the app does those reads. If the child takes over a
  second, vow logs where it waits and gives up on it.

  The app can log the same view at any time with `logSopStacks`, which
  doesn't stop sop. A call that times out and then succeeds leaves no stack
  in sop's log, so an app that wants a record of where sop waited calls
  `logSopStacks` after the timeout. `test/create` calls it with sop held in
  `vkCreateDevice`, and then checks that the call still finishes.
- After it kills sop, `Gpu.deinit` waits up to 2 seconds for sop to exit. A
  thread stuck in the kernel can keep sop from exiting, so vow then logs each
  thread's state and kernel wait, and leaves sop.
- A test that fails or times out prints both processes' logs, and what each
  thread was waiting on, before anything is killed.

Enforced by: `test/deadline`, which says what a hung test was waiting for, and
`test/create`, which the test step builds in all four build modes, with sop
stripped and not. For each step of `createDevice` and `destroyDevice` but
`linear_exports`, the test layer hangs a driver call in that step, and
`Gpu.deinit` kills sop.
`test/create` checks that vow logged that step. It checks that sop's log has
the stack, scanned, and unless sop is stripped, unwound to sop's call that
hangs. A step that only some devices take is checked where the device takes
it, and the test says when it doesn't.
With every signal blocked in sop, it checks that vow's log has the main thread
and return addresses in sop's code.
The test layer also starts a thread, as a driver does, and overflows its stack.
`test/create` checks that sop's log has the fault and the scanned stack.
`test/stall` loses the device in a frame's submit, and checks that sop's log
names the submit, sop's pid, and what the driver reports.
`linear_exports` needs an X server without DRI3 1.2, so `test/cycle` checks it
on X11 the same way, telling sop that the X server has no DRI3 1.2. It runs on
Xvfb and on Xwayland, where the step is taken.
`test/unkillable` serves a FUSE file system that doesn't answer reads, and
checks that `Gpu.deinit` still closes every fd and file mapping of vow's in the
app in two cases:
- The test layer holds sop in a read of the file, which SIGKILL doesn't end.
  `Gpu.deinit` gives up on sop's exit and logs sop's main thread waiting in
  the read.
- The test layer maps the file into sop as code and leaves a pointer into it
  on the stack of a hang that blocks every signal. vow's scan of the stack
  reads the file's page through sop and waits while holding sop's
  `mmap_lock`. `Gpu.deinit` gives up on the scan and logs where it waits.

Errors, exits, and panics
--------------------------------------------------------------------------------
vow and sop handle a problem by what can cause it. If only a bug can, the
process stops where it finds the problem. If the system can cause it without a
bug, the code reports an error. What Linux or vow's protocol guarantees decides
which case applies:

- Each call that talks to sop returns its own error type, with a kind and a
  message. A kind exists only for a case that an app has a use case to handle
  differently, such as a lost device, which the app creates again. Every other
  cause has the kind other. The message names the cause, for the app's log.
- A problem that only a bug can cause stops the process, even in cleanup.
  Examples are an unknown protocol value, EBADF from a file descriptor vow
  owns, and a /proc file that breaks the format Linux guarantees. An error
  would let the app recover, for example by restarting sop, and the bug would
  go unreported.
- How the process stops depends on where the bug is. A bug in the process's
  own code panics, for the stack trace. Misuse of the API, or bad data from
  vow, makes sop exit and report what it got, because sop's stack can't show
  the code at fault. vow can't exit the app, so it panics on misuse and on bad
  data from sop.
- A failure that the system can cause is an error, never a panic. Examples are
  a process that the OOM killer ends and a /proc file that Yama won't open. The
  code reports it on an error path that already exists, with one message that
  names the possible causes.
- Cleanup can't fail. `Gpu.deinit` always releases vow's resources in the app,
  and logs the problems it finds as errors.
- Nothing falls back silently. An unexpected answer is an error.

The tests cover each misuse check that stops silent wrong output, such as a
frame written while sop reads the image's last one, and each check whose
condition is more than one comparison. Three kinds of check stay untested on
purpose:

- A check of a count or an index against its limit, of a NULL pointer, or of
  an unknown C enum value. Without the check, Zig's safety checks in a safe
  build still stop the misuse, with a less specific message.
- A check of a window call. Each case would need a window on a display server.
- sop's check of a request that vow already rejects in that state. Only a
  broken vow sends such a request.

sop's main loop never waits for the GPU
--------------------------------------------------------------------------------
A GPU or its driver can hang, so sop's main loop never waits on GPU work, and it
answers every request. The app sees whether each frame finished, decides how
long is too long, and gives up by killing sop.

sop learns that GPU work is done from the work's sync file, and waits on the
work's fence only after that. If a sync file fires with an error, sop exits
instead of waiting. NVIDIA's driver times out work that the GPU doesn't finish,
and fails its sync file. But the driver can leave the fence unsignaled with no
device loss, so a wait on that fence would never return.

Only CPU renderers lack sync files. Their work always finishes, so sop waits on
their fences directly. A GPU without sync files would block sop the same way.
If a frame then hung, sop would stop answering. No GPU we know of lacks sync
files.

Driver calls can hang too, and `vkCreateDevice` and `vkDestroyDevice` have
been seen to. sop acks each request as soon as it reads it, and replies when
the request is done. So the call's timeout bounds the driver calls in it, as
"Every wait for sop has a timeout" describes.

Enforced by: `test/stall` and `test/create`.

sop runs on one thread
--------------------------------------------------------------------------------
sop's code runs only on its main thread. The driver makes threads of its own
in sop, but sop makes none. More sop threads have no known benefit. These are
the ones considered, each of which vow already has:

- Watching a stuck driver call: vow already does it from outside sop. It has
  the step that sop stores before the call, the stack that sop prints on vow's
  signal, and what the kernel shows of each sop thread. A sop thread could
  read the stuck thread's stack without vow's wait on `mmap_lock`, but not the
  stuck thread's registers, so it couldn't unwind the stack any further than
  vow can.
- Waiting on fences on a device without sync files: only CPU renderers lack
  them, and their work always finishes.
- Answering requests during long work: sop's main loop never waits for the
  GPU, and vow knows whenever sop is out of it.
- Waking sooner: one poll waits on the frame eventfd, the sync files, and the
  sockets together, so sop wakes for whichever is ready first.
- Spreading a frame's work across cores: sop records one command buffer per
  frame. No measurement shows sop's CPU time limiting a frame.

One thread is what lets vow track what sop is doing as one state in shared
memory: one owner, one operation, one step. A second thread would make each of
those plural, and add places to hang that each need a test. sop is built
single-threaded, so Zig's standard library leaves out its locking.

A restarted sop starts clean
--------------------------------------------------------------------------------
An answer that the display server sends for a dead sop's frame never counts as
the new sop's. On X11, each sop's presents carry a generation number in their
serials. On Wayland, the app forgets the dead sop's presentation feedbacks.

Enforced by: the `display` package's tests, which hand it the answer for a dead
sop's frame. On X11 that answer is a `CompleteNotify`, and on Wayland it's a
presentation feedback.
