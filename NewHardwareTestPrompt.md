# Run vow's tests on this machine and report

You are running the test suite of vow, a Zig library that draws with Vulkan
in a separate process, on a machine it hasn't been tested on.  Your job is to
run every test this machine can run, without changing vow, and write a report
of the machine and the results.  The report tells vow's developer which
hardware and software the tests now cover.

## Rules

- Don't change any file in the vow checkout to make a test pass.  If a test
  fails, report it.
- Don't use this machine's own display.  `./runtests` starts its own display
  servers and unsets `DISPLAY` and `WAYLAND_DISPLAY`.  Never open windows on
  the desktop of whoever uses this machine.
- Never stop processes by pattern, as with `pkill -f`.  Kill only a process
  whose pid you checked and that the tests started.
- A test that hangs prints its threads' stacks and exits after its own
  deadline.  Don't kill one early.  If something runs 10 minutes past what
  the log says it waits for, record `cat /proc/<pid>/stack` and
  `cat /proc/<pid>/task/*/stack` for its processes before you stop it.
- Don't push, open pull requests, or file issues anywhere.
- Run the tests directly on the host, not inside Bubblewrap, a container, or
  any sandbox with its own PID namespace.  In one, the tests' Xvfb can't see
  the pid in the desktop's `/tmp/.X0-lock`, takes display `:0`, and replaces
  the desktop's X socket.  If you can't install a package, ask the person
  running you to install it.

## Set up

1. Clone the repository and check out the `test2` branch, a fixed snapshot
   for this run.  In an existing checkout, run `git fetch` instead of
   cloning.

   ```sh
   git clone https://github.com/marler8997/vow
   cd vow
   git checkout test2
   git log -1 --format='%H %s'
   ```

2. Install Zig 0.17.1, the version in `build.zig.zon`'s `zig_version`.
   [anyzig](https://github.com/marler8997/anyzig) picks it from that field.
3. Install the display servers and tools the tests start.  On Debian or
   Ubuntu:

   ```sh
   sudo apt-get install -y libvulkan1 mesa-vulkan-drivers fuse3 xvfb weston \
     xwayland vulkan-validationlayers sway grim vulkan-tools
   ```

   Use the equivalent packages on other distributions.  The tests also run
   KWin (`kwin_wayland`, `kwin_x11`) and GNOME Shell (`gnome-shell`)
   headless, if they're installed.  Install them if the machine's
   distribution has them.  If you can't install them, pass `-Dskip-desktops`
   and say so in the report.  Without `-Dskip-desktops`, every one of these
   programs that is missing fails its test cases.  For example, `x11_kwin`
   fails without `kwin_x11`.  Report those failures as a missing program,
   not as a vow failure.

## Pick the build options

`./runtests` passes its arguments to `zig build`.  Choose them from what the
machine has, and record which you used and why:

- `-Dskip-gpu-stalls` if the GPU's Vulkan driver is one of Mesa's (RADV,
  ANV, NVK, lavapipe, and so on).  Mesa's drivers hold a stalled submit in
  their own queue, which the stall tests can't use.  First run without it,
  and only add it if the stall cases fail that way.
- `-Dskip-render-node` if `/dev/dri/renderD*` doesn't exist.
- `-Dskip-desktops` if neither KWin nor GNOME Shell is installed.

## Run the tests

1. Record the machine's configuration before the run.  Save each command's
   output in the report.  Skip a command whose program isn't installed, and
   say so.

   ```sh
   uname -a
   cat /etc/os-release
   lscpu | head -20
   free -h
   lspci -nnk | grep -A3 -Ei 'vga|3d|display'
   ls -l /dev/dri
   vulkaninfo --summary
   ldd --version | head -1
   zig version
   cat /proc/sys/vm/memfd_noexec
   nvidia-smi --query-gpu=name,driver_version --format=csv
   Xvfb -version; weston --version; Xwayland -version; sway --version
   kwin_wayland --version; kwin_x11 --version; gnome-shell --version
   Xorg -version
   echo "$XDG_SESSION_TYPE $XDG_CURRENT_DESKTOP"
   sudo dmesg | tail -5
   ```

   The last `dmesg` output marks where the run starts, for the GPU errors you
   collect afterwards.

2. Run the whole suite from the repository root, with the options you
   picked, and keep its whole output:

   ```sh
   ./runtests <options> 2>&1 | tee runtests.log
   ```

   It runs every test in `test/`, then fuzzes 100 inputs.  On a fast
   machine it takes about 20 minutes.  If the output shows `DISPLAY ':0'`
   and the desktop uses display `:0` too, stop the run.  Then record the
   output of `cat /tmp/.X0-lock`, `ls -l /tmp/.X11-unix`, and
   `ps -o pid,cmd -p "$(cat /tmp/.X0-lock)"`.

3. If the machine has more than one GPU, run the examples' tests once more
   for each GPU's Vulkan driver.  `VK_DRIVER_FILES` limits the Vulkan
   loader to one driver's manifest in `/usr/share/vulkan/icd.d`, whose name
   varies by distribution, such as `intel_icd.json` or
   `intel_icd.x86_64.json`.  Add `-Dskip-gpu-stalls` for a Mesa driver, such
   as Intel's:

   ```sh
   cd test
   VK_DRIVER_FILES=/usr/share/vulkan/icd.d/intel_icd.json \
     env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE \
     zig build run-examples -Dskip-gpu-stalls --summary all 2>&1 | tee ../run-examples-intel.log
   cd ..
   ```

4. Build the examples:

   ```sh
   (cd examples && zig build --summary all) 2>&1 | tee examples.log
   ```

5. If a test fails, run its step alone 3 times from `test/`, as in
   `zig build stall --summary line`, to tell a consistent failure from an
   intermittent one.  `zig build -l` in `test/` lists the steps.  Run each
   with `env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE`.
6. Collect the GPU driver's kernel messages since the run started:
   `sudo dmesg` lines after the mark from step 1 that mention the GPU, such
   as NVIDIA's `Xid`, `amdgpu`, `i915`, `xe` or `nouveau`.

## Write the report

Write the report to `vow-test-report.md` in the repository root, then print
it.  It has these sections:

1. **Commit.**  The hash from `git log -1`.
2. **Machine.**  A table of CPU and architecture, RAM, each GPU with its PCI
   id and kernel driver, the Vulkan driver and version for each device
   `vulkaninfo` lists, kernel, distribution, libc, `vm.memfd_noexec`, and the
   version of each display server and desktop.  Say whether the machine has
   more than one GPU, and which one the display uses.
3. **Options.**  The `./runtests` options you used, and why.  Say how you
   ran the tests: directly on the host, or otherwise.
4. **Results.**  Pass and fail counts from each Build Summary, and the fuzz
   result line.  For each failure, give:
   - the step name;
   - the `error:` lines;
   - sop's log and any stacks the test printed;
   - how many of the 3 reruns failed.

   Leave out "failed command:" lines for runs that passed: the build runner
   prints one for any run that writes to stderr.
5. **Kernel messages.**  The GPU driver lines from step 6 of the run, or
   "none".
6. **New coverage.**  Compare the machine with what the tests have already
   run on, listed below.  List each way it differs, such as a new GPU
   vendor, Vulkan driver, display server version, desktop, distribution,
   libc, or CPU architecture.  For each, say whether every test on it
   passed.  Then go through the open testing items below and say which of
   them this run covers, partly or fully.

### What the tests have already run on

- A desktop with an NVIDIA GeForce GTX 1650 on NVIDIA's driver 580.196.07,
  x86_64, Ubuntu 24.04.3, glibc 2.39, Linux 7.0.  Its display servers were
  Xvfb, weston 13.0.0, Xwayland 23.2.6, sway 1.9, KWin 5.27.11 and GNOME
  Shell 46.0.
- GitHub's `ubuntu-latest` runners, with no GPU, on Mesa's lavapipe, with
  `-Dskip-gpu-stalls -Dskip-render-node -Dskip-desktops`.
- vow's libc test only, on lavapipe, in containers of Ubuntu 20.04
  (glibc 2.31, device list only), Alpine (musl), Fedora and Arch.
- An earlier snapshot, the `test` branch, on a hybrid laptop.  It had an
  Intel Raptor Lake UHD on Mesa ANV 26.2.5, which drove the display, and an
  NVIDIA RTX 4070 Laptop on NVIDIA's driver 615.78.08.  It ran Arch with
  glibc 2.44, Linux 7.2.11, Hyprland, sway 1.12, Xwayland 24.1.14, weston
  15.0.1, KWin 6.8.1 and GNOME Shell 51.1, without `kwin_x11`.  That run
  was inside Bubblewrap, and its failing expectations have since been fixed.
  If this is that machine, compare each failure with that run's.

### Open testing items

- An X server without DRI3 1.2 other than Xorg with NVIDIA's driver, such
  as Xorg with xf86-video-intel, for vow's linear dma-buf path.
- A hybrid-GPU laptop, for sop giving the display server dma-bufs only from
  the GPU it renders with, with every test passing.
- AMD hardware, for RADV's dma-buf export path.
- Any hardware Mesa driver (RADV, ANV, NVK).  So far only NVIDIA's driver
  and lavapipe have run the tests.
- KDE Plasma 6, whose KWin has wp_presentation.  KWin's QPainter renderer
  can fail dma-bufs whose modifiers it advertised.  The examples then
  restart sop without dma-bufs, and the `kwin_qpainter` cases check that
  frames still show.
- NixOS, where `/usr/bin/env`'s dynamic linker is a `/nix/store` path.
- aarch64, especially with pointer authentication.
- musl, beyond CI's libc test.
- A Wayland compositor with linux-drm-syncobj-v1, such as sway 1.11 or
  newer, for explicit sync.  The tests expect explicit sync wherever the
  compositor offers it.
- Xwayland 24.1 or newer.
