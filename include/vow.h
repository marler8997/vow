// vow's C API, which libvow.a implements.  vow runs the Vulkan driver in a
// second process, sop (the shared object process).  A statically linked app
// can then use the GPU, and driver crashes and hangs stay out of the app's
// process.
//
// libvow.a embeds sop.  It calls the C program's libc for functions such as
// memcpy and strlen.  It calls the compiler's runtime library (libgcc or
// compiler-rt) for 128-bit integer arithmetic.  Every symbol that libvow.a
// defines starts with vow_, so it replaces none of the program's functions.
//
// Calling the API incorrectly is a bug in the app.  A libvow.a built with
// runtime safety (Debug or ReleaseSafe) calls the app's vow_on_panic with
// what was wrong.  Without runtime safety, misuse is undefined behavior.

#ifndef VOW_H
#define VOW_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The configuration
//
// The app describes everything sop draws with once, at vow_init: its windows,
// images, pipelines, textures, samplers, and buffers.  Each call names one of
// them by its index in the configuration's array.  vow's error messages and
// sop's log give each by its name, which can't be NULL or empty.  vow_init
// copies what it needs, so the app can free the configuration once vow_init
// returns.
//
// A field that the app leaves out of a designated initializer is 0.  An enum
// field that the app must set starts its values at 1, so a field left out is
// misuse.  A field that has a default has it at 0.

// The most uploads, passes, draws, and clips that one frame can have, across
// all its passes.
struct vow_frame_limits {
    uint32_t max_uploads;
    uint32_t max_passes;
    uint32_t max_draws;
    // Up to 65535.
    uint32_t max_clips;
};

// A window or an image.
struct vow_frame_config {
    const char *name;
    struct vow_frame_limits limits;
};

enum vow_topology {
    VOW_TOPOLOGY_POINT_LIST = 1,
    VOW_TOPOLOGY_LINE_LIST,
    VOW_TOPOLOGY_LINE_STRIP,
    VOW_TOPOLOGY_TRIANGLE_LIST,
    VOW_TOPOLOGY_TRIANGLE_STRIP,
};

// libvow expects each enum to be the size of an int.  -fshort-enums makes
// enums smaller, so this assert rejects it.
#ifdef __cplusplus
static_assert(sizeof(enum vow_topology) == sizeof(int),
#else
_Static_assert(sizeof(enum vow_topology) == sizeof(int),
#endif
    "vow.h needs int-sized enums; don't build with -fshort-enums");

enum vow_blend_factor {
    VOW_BLEND_FACTOR_ZERO = 1,
    VOW_BLEND_FACTOR_ONE,
    VOW_BLEND_FACTOR_SRC_COLOR,
    VOW_BLEND_FACTOR_ONE_MINUS_SRC_COLOR,
    VOW_BLEND_FACTOR_DST_COLOR,
    VOW_BLEND_FACTOR_ONE_MINUS_DST_COLOR,
    VOW_BLEND_FACTOR_SRC_ALPHA,
    VOW_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
    VOW_BLEND_FACTOR_DST_ALPHA,
    VOW_BLEND_FACTOR_ONE_MINUS_DST_ALPHA,
};

// MIN and MAX ignore the factors.
enum vow_blend_op {
    VOW_BLEND_OP_ADD,
    VOW_BLEND_OP_SUBTRACT,
    VOW_BLEND_OP_REVERSE_SUBTRACT,
    VOW_BLEND_OP_MIN,
    VOW_BLEND_OP_MAX,
};

// Combines a fragment's value with the value already in the target:
// op(src * fragment, dst * target).
struct vow_blend_equation {
    enum vow_blend_factor src;
    enum vow_blend_factor dst;
    enum vow_blend_op op;
};

struct vow_blend {
    struct vow_blend_equation color;
    struct vow_blend_equation alpha;
};

struct vow_pipeline_config {
    const char *name;
    // SPIR-V, such as a compiled shader that #embed included.  Each size is
    // in bytes, a multiple of 4.
    const void *vertex_spirv;
    size_t vertex_spirv_size;
    const void *fragment_spirv;
    size_t fragment_spirv_size;
    // The size of each draw's push constants: a multiple of 4, up to 128.
    uint32_t push_size;
    enum vow_topology topology;
    // NULL turns blending off, so each fragment replaces the target's value.
    const struct vow_blend *blend;
};

// A shader samples the SRGB formats as linear values, decoded from sRGB.
enum vow_format {
    VOW_FORMAT_BGRA8_UNORM = 1,
    VOW_FORMAT_R8_UNORM,
    VOW_FORMAT_RGBA8_UNORM,
    VOW_FORMAT_RG8_UNORM,
    VOW_FORMAT_BGRA8_SRGB,
    VOW_FORMAT_RGBA8_SRGB,
};

struct vow_texture_config {
    const char *name;
    uint16_t width;
    uint16_t height;
    enum vow_format format;
};

enum vow_filter { VOW_FILTER_NEAREST = 1, VOW_FILTER_LINEAR };

// What a sampler reads for coordinates outside 0 to 1, on both axes.
enum vow_address_mode {
    VOW_ADDRESS_MODE_CLAMP_TO_EDGE = 1,
    VOW_ADDRESS_MODE_REPEAT,
    VOW_ADDRESS_MODE_MIRRORED_REPEAT,
};

struct vow_sampler_config {
    const char *name;
    enum vow_filter filter;
    enum vow_address_mode address_mode;
};

struct vow_buffer_config {
    const char *name;
    size_t size;
};

// How many images each window has, which it shows its frames from in turn:
// its wl_buffers on Wayland, its pixmaps on X11.
enum vow_window_buffering {
    // Disabled until an app needs it.  On Wayland, the compositor keeps the
    // shown buffer until another buffer replaces it, so a window with one
    // image stops after its first frame.
    // VOW_X11_SINGLE_BUFFERED = 0,
    VOW_DOUBLE_BUFFERED = 1,
    VOW_TRIPLE_BUFFERED = 2,
    // Disabled until an app needs it.  A fourth image helps only if the
    // compositor holds three buffers at once, and no compositor we know of
    // does.
    // VOW_QUAD_BUFFERED = 3,
};

struct vow_config {
    const char *application_name;
    uint32_t application_version;
    const struct vow_frame_config *windows;
    uint32_t window_count;
    // Anything with no windows.
    enum vow_window_buffering window_buffering;
    const struct vow_frame_config *images;
    uint32_t image_count;
    const struct vow_pipeline_config *pipelines;
    uint32_t pipeline_count;
    const struct vow_texture_config *textures;
    uint32_t texture_count;
    const struct vow_sampler_config *samplers;
    uint32_t sampler_count;
    const struct vow_buffer_config *buffers;
    uint32_t buffer_count;
};

// vow_init's options

// What sop needs of the X server, which the app connected to.
struct vow_x11 {
    // A second connection to the X server, already set up, that sop presents
    // from.  vow_init closes it, even when it fails.
    int socket;
    // From that connection's setup reply.
    uint32_t resource_id_base;
    uint32_t resource_id_mask;
    // The windows' depth.
    uint8_t depth;
    // From the app's connection.
    uint8_t shm_opcode;
    uint8_t present_opcode;
    // Whether the X server has DRI3.  Without it, windows show frames
    // through MIT-SHM.
    bool dri3;
    uint8_t dri3_opcode;
    // Whether the X server has DRI3 1.2, which takes dma-bufs with modifiers.
    bool dri3_modifiers;
    // The screen's root window.
    uint32_t root;
    // sop's Present serials start at it and count up in the low 24 bits.  Give
    // it top bits that the app's own Present serials don't use.
    uint32_t present_serial_base;
};

// What sop needs of the Wayland compositor, which the app connected to.
struct vow_wayland {
    // The app's connection to the compositor.  vow_init gives sop a copy, and
    // leaves this fd open.  sop writes requests on the copy and never reads
    // it, so both processes share the connection.  The app sends each
    // message whole in one send, so that sop's messages can't land in the
    // middle of the app's.  The app also makes every Wayland object, and never
    // attaches a buffer to a window's surface or commits it, since sop does
    // both.  The socket must stay blocking.  sop's copy shares its O_NONBLOCK
    // flag, and a send that fails with EAGAIN ends sop.
    int socket;
    // Whether linux-dmabuf's main_device event named the compositor's GPU.
    // Without it, windows show frames through wl_shm.
    bool has_main_device;
    uint64_t main_device;
};

enum vow_display_kind {
    VOW_DISPLAY_X11 = 1,
    VOW_DISPLAY_WAYLAND,
    // No display server.  The app can't attach windows.
    VOW_DISPLAY_HEADLESS,
};

struct vow_display {
    enum vow_display_kind kind;
    union {
        struct vow_x11 x11;
        struct vow_wayland wayland;
    };
};

enum vow_log_level {
    // INFO.
    VOW_LOG_DEFAULT,
    VOW_LOG_ERR,
    VOW_LOG_WARN,
    VOW_LOG_INFO,
    VOW_LOG_DEBUG,
};

struct vow_options {
    // The environment that sop runs with, such as main's envp or environ.
    char *const *envp;
    struct vow_display display;
    // The fd that sop writes its log and crash traces to, such as a pipe or
    // a log file.  vow_init doesn't close it.  Pass -1 for the app's stderr.
    // 0, stdin, is misuse, since it's what a field left out holds.
    int sop_stderr;
    // The least severe level that sop logs.
    enum vow_log_level sop_log_level;
};

// Sets the fd that vow writes its own log to, which is the app's stderr until
// then.  The setting covers every vow in the process, because they share one
// log.  vow writes each message with one write, and doesn't close the fd.
void vow_set_log_fd(int fd);

// Panics
//
// libvow calls vow_on_panic for every panic.  libvow panics on states that
// only a bug in the app or in vow can reach, such as misuse of the API or
// data from sop that breaks the protocol.  A build with runtime safety also
// panics when a safety check fails, such as an integer overflow or an index
// out of bounds.  The app defines vow_on_panic, and an app that doesn't
// define it fails to link.
//
// message is size bytes, with no terminating NUL.  trace holds trace_count
// return addresses, innermost first.
//
// vow_on_panic must end the process.  If it returns, libvow aborts.  If
// several threads panic at once, libvow calls vow_on_panic only on the
// first.  The other threads wait for it to end the process.
void vow_on_panic(
    const char *message,
    size_t size,
    const uintptr_t *trace,
    size_t trace_count);

// Errors
//
// Each call that can fail returns false and fills its error.  The error's
// kind says what the app can do, and its message is for the app's log.  A
// cause that an app has no use case to handle differently has the kind OTHER.
//
// Most calls' error kinds include these:
//
// - SOP_EXITED: sop exited.  Call vow_deinit, and start a new vow.
// - TIMED_OUT: sop didn't take the request or reply within the call's
//   timeout, and the request is still out.  To wait longer, call the
//   function's _resume variant.  To give up, call vow_deinit, which logs where
//   sop is stuck, and start a new vow.  Until one of them, vow_dispatch and
//   every function that has a _resume variant are API misuse.  Calls that
//   have no _resume variant, such as vow_frame_rendered, are still allowed.
//   vow_read_device has no _resume variant, so to wait longer, call it again.
// - OTHER: the app can only report the message.

enum { VOW_ERROR_MESSAGE_SIZE = 512 };

struct vow_init_error {
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_dispatch_error_kind {
    VOW_DISPATCH_ERROR_SOP_EXITED,
};
struct vow_dispatch_error {
    enum vow_dispatch_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_load_vulkan_error_kind {
    VOW_LOAD_VULKAN_ERROR_SOP_EXITED,
    // To wait longer, call vow_load_vulkan_resume.
    VOW_LOAD_VULKAN_ERROR_TIMED_OUT,
    // The system has no Vulkan.  The app can only continue without the GPU.
    VOW_LOAD_VULKAN_ERROR_NO_VULKAN,
    VOW_LOAD_VULKAN_ERROR_OTHER,
};
struct vow_load_vulkan_error {
    enum vow_load_vulkan_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_alloc_device_list_error_kind {
    VOW_ALLOC_DEVICE_LIST_ERROR_SOP_EXITED,
    // To wait longer, call vow_alloc_device_list_resume.
    VOW_ALLOC_DEVICE_LIST_ERROR_TIMED_OUT,
    VOW_ALLOC_DEVICE_LIST_ERROR_OTHER,
};
struct vow_alloc_device_list_error {
    enum vow_alloc_device_list_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_read_device_error_kind {
    VOW_READ_DEVICE_ERROR_SOP_EXITED,
    // To wait longer, call vow_read_device again.
    VOW_READ_DEVICE_ERROR_TIMED_OUT,
};
struct vow_read_device_error {
    enum vow_read_device_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_dealloc_device_list_error_kind {
    VOW_DEALLOC_DEVICE_LIST_ERROR_SOP_EXITED,
    // To wait longer, call vow_dealloc_device_list_resume.
    VOW_DEALLOC_DEVICE_LIST_ERROR_TIMED_OUT,
};
struct vow_dealloc_device_list_error {
    enum vow_dealloc_device_list_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_create_device_error_kind {
    VOW_CREATE_DEVICE_ERROR_SOP_EXITED,
    // The driver lost the device.  Create it again.
    VOW_CREATE_DEVICE_ERROR_DEVICE_LOST,
    // The driver might still be creating the device, and might never finish.
    // To wait longer, call vow_create_device_resume.  To give up, call
    // vow_deinit, and start a new vow.
    VOW_CREATE_DEVICE_ERROR_TIMED_OUT,
    // Another device might have enough memory.
    VOW_CREATE_DEVICE_ERROR_OUT_OF_DEVICE_MEMORY,
    VOW_CREATE_DEVICE_ERROR_OTHER,
};
struct vow_create_device_error {
    enum vow_create_device_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_destroy_device_error_kind {
    VOW_DESTROY_DEVICE_ERROR_SOP_EXITED,
    // The GPU or the driver might still be destroying the device, and might
    // never finish.  To wait longer, call vow_destroy_device_resume.  To give
    // up, call vow_deinit.
    VOW_DESTROY_DEVICE_ERROR_TIMED_OUT,
};
struct vow_destroy_device_error {
    enum vow_destroy_device_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_attach_window_error_kind {
    VOW_ATTACH_WINDOW_ERROR_SOP_EXITED,
    // To wait longer, call vow_attach_window_resume.
    VOW_ATTACH_WINDOW_ERROR_TIMED_OUT,
    // The window's frames take over 2^31 - 1 bytes.  A smaller window fits.
    VOW_ATTACH_WINDOW_ERROR_TOO_LARGE,
    // A smaller window might fit.
    VOW_ATTACH_WINDOW_ERROR_OUT_OF_HOST_MEMORY,
    VOW_ATTACH_WINDOW_ERROR_OUT_OF_DEVICE_MEMORY,
    VOW_ATTACH_WINDOW_ERROR_OTHER,
};
struct vow_attach_window_error {
    enum vow_attach_window_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_detach_window_error_kind {
    VOW_DETACH_WINDOW_ERROR_SOP_EXITED,
    // To wait longer, call vow_detach_window_resume.
    VOW_DETACH_WINDOW_ERROR_TIMED_OUT,
};
struct vow_detach_window_error {
    enum vow_detach_window_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_resize_window_error_kind {
    VOW_RESIZE_WINDOW_ERROR_SOP_EXITED,
    // To wait longer, call vow_resize_window_resume.
    VOW_RESIZE_WINDOW_ERROR_TIMED_OUT,
    // The window's frames take over 2^31 - 1 bytes.  A smaller size fits.
    VOW_RESIZE_WINDOW_ERROR_TOO_LARGE,
    // A smaller size might fit.
    VOW_RESIZE_WINDOW_ERROR_OUT_OF_HOST_MEMORY,
    VOW_RESIZE_WINDOW_ERROR_OUT_OF_DEVICE_MEMORY,
    VOW_RESIZE_WINDOW_ERROR_OTHER,
};
struct vow_resize_window_error {
    enum vow_resize_window_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_new_window_images_error_kind {
    VOW_NEW_WINDOW_IMAGES_ERROR_SOP_EXITED,
    // To wait longer, call vow_new_window_images_resume.
    VOW_NEW_WINDOW_IMAGES_ERROR_TIMED_OUT,
    VOW_NEW_WINDOW_IMAGES_ERROR_OTHER,
};
struct vow_new_window_images_error {
    enum vow_new_window_images_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_set_window_buffers_error_kind {
    VOW_SET_WINDOW_BUFFERS_ERROR_SOP_EXITED,
    // To wait longer, call vow_set_window_buffers_resume.
    VOW_SET_WINDOW_BUFFERS_ERROR_TIMED_OUT,
};
struct vow_set_window_buffers_error {
    enum vow_set_window_buffers_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_create_image_error_kind {
    VOW_CREATE_IMAGE_ERROR_SOP_EXITED,
    // To wait longer, call vow_create_image_resume.
    VOW_CREATE_IMAGE_ERROR_TIMED_OUT,
    // The image's pixels take over 2^31 - 1 bytes.  A smaller image fits.
    VOW_CREATE_IMAGE_ERROR_TOO_LARGE,
    // A smaller image might fit.
    VOW_CREATE_IMAGE_ERROR_OUT_OF_HOST_MEMORY,
    VOW_CREATE_IMAGE_ERROR_OUT_OF_DEVICE_MEMORY,
    VOW_CREATE_IMAGE_ERROR_OTHER,
};
struct vow_create_image_error {
    enum vow_create_image_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_destroy_image_error_kind {
    VOW_DESTROY_IMAGE_ERROR_SOP_EXITED,
    // To wait longer, call vow_destroy_image_resume.
    VOW_DESTROY_IMAGE_ERROR_TIMED_OUT,
};
struct vow_destroy_image_error {
    enum vow_destroy_image_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

enum vow_draw_image_error_kind {
    VOW_DRAW_IMAGE_ERROR_SOP_EXITED,
    // To wait longer, call vow_draw_image_resume.
    VOW_DRAW_IMAGE_ERROR_TIMED_OUT,
};
struct vow_draw_image_error {
    enum vow_draw_image_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

// Why a window's frame, or an image's draw, failed.
enum vow_frame_error_kind {
    // The driver lost the device.  To recover, detach every window, destroy
    // every image, and destroy the device, then create them all again.  Or
    // call vow_deinit, and start a new vow.
    VOW_FRAME_ERROR_DEVICE_LOST,
    VOW_FRAME_ERROR_OTHER,
};
struct vow_frame_error {
    enum vow_frame_error_kind kind;
    char message[VOW_ERROR_MESSAGE_SIZE];
};

// Timeouts
//
// A driver can hang in any call, so each call that can block takes timeout_ms,
// how long it blocks.  Past it, the call fails with its TIMED_OUT kind.  With
// 0, the call takes only what sop has sent and never blocks.  Work a call
// leaves sop, such as a frame or a draw, has its own timeout, which a later
// call that waits for sop to finish the work fails at.

enum { VOW_TIMEOUT_DEFAULT = 5000 };
// Waits forever.  A hang then blocks the call, and vow logs nothing.
#define VOW_TIMEOUT_INFINITE UINT32_MAX

// Starting and ending sop

struct vow;

// Checks the configuration, starts sop, and returns a vow, which every other
// call takes.  An invalid configuration is API misuse.  If sop doesn't start,
// vow_init returns NULL and fills err.
//
// A vow isn't safe to use from two threads at once.  The app can make vow calls
// from any thread, but only from one thread at a time.
//
// The kernel kills sop when the thread that called vow_init exits, so that
// thread must outlive the vow.  Until vow_deinit, nothing else in the app may
// reap sop.  Don't call waitpid(-1), and don't set SIGCHLD to SIG_IGN.
struct vow *vow_init(
    const struct vow_config *config,
    const struct vow_options *options,
    struct vow_init_error *err);

// Ends sop, and frees the vow.  sop first waits for the GPU to finish the
// device's work, and destroys the device.  If that takes longer than
// timeout_ms, vow logs where sop is stuck and kills it.  After a call timed out
// and wasn't resumed, vow first takes what sop has sent since.  If sop still
// hasn't finished the call, vow logs where it's stuck and kills it at once.
void vow_deinit(struct vow *vow, uint32_t timeout_ms);

// Logs each of sop's threads to vow's log, without stopping sop: its state,
// and the kernel wait and syscall it's in.  For a thread in a syscall, it
// also logs the words on the thread's stack that point just past a call,
// which include its return addresses, with sop's executable mappings to
// place them.  It takes up to a second.  It sends sop nothing, so the app
// can call it while a call is timed out, to record where sop is stuck.
void vow_log_sop_stacks(const struct vow *vow);

// Readable when vow_dispatch has something to do.  Poll it along with the
// display server's socket.  After a call times out, it's readable once sop
// sends what the call waits for.
int vow_fd(const struct vow *vow);

// Takes what sop sent: a frame's failure, an image's finished draw, or sop's
// exit.  It never blocks: if another call already took it since the app's
// poll, or only part of a message came, it returns at once.  While a call is
// timed out, call that call's _resume variant instead.
bool vow_dispatch(struct vow *vow, struct vow_dispatch_error *err);

// Devices

enum vow_device_type {
    VOW_DEVICE_TYPE_OTHER,
    VOW_DEVICE_TYPE_INTEGRATED_GPU,
    VOW_DEVICE_TYPE_DISCRETE_GPU,
    VOW_DEVICE_TYPE_VIRTUAL_GPU,
    VOW_DEVICE_TYPE_CPU,
};

// What vow needs that the device doesn't have.
enum vow_device_missing {
    VOW_DEVICE_MISSING_NOTHING,
    VOW_DEVICE_MISSING_VULKAN_1_3,
    VOW_DEVICE_MISSING_GRAPHICS_QUEUE,
    VOW_DEVICE_MISSING_RUNTIME_DESCRIPTOR_ARRAY,
    VOW_DEVICE_MISSING_SHADER_SAMPLED_IMAGE_ARRAY_DYNAMIC_INDEXING,
    VOW_DEVICE_MISSING_SHARED_MEMORY,
    VOW_DEVICE_MISSING_TEXTURE_SIZE,
    VOW_DEVICE_MISSING_TEXTURE_COUNT,
    VOW_DEVICE_MISSING_SAMPLER_COUNT,
};

// sop can export images as dma-bufs, which the display server reads without
// a copy.
#define VOW_DEVICE_DMA_BUF (1u << 0)
// The display server said it uses this GPU, which dma-bufs need.
#define VOW_DEVICE_DISPLAY (1u << 1)
// sop can wait for the device's work in its main loop.  Without it, sop waits
// in the driver for each frame.  Only CPU renderers lack it.
#define VOW_DEVICE_SYNC_FILES (1u << 2)

struct vow_device {
    // NUL-terminated.
    char name[256];
    enum vow_device_type type;
    uint32_t vendor_id;
    uint32_t device_id;
    // Vulkan's packed version, as VK_MAKE_API_VERSION makes.
    uint32_t api_version;
    enum vow_device_missing missing;
    // VOW_DEVICE_* flags.
    uint32_t flags;
};

// Has sop load Vulkan.  Call it before any other request.  After a failure,
// the app can call it again.
bool vow_load_vulkan(struct vow *vow, struct vow_load_vulkan_error *err, uint32_t timeout_ms);
bool vow_load_vulkan_resume(
    struct vow *vow,
    struct vow_load_vulkan_error *err,
    uint32_t timeout_ms);

// Has sop list Vulkan's devices, and sets count to how many there are.  sop
// keeps the list until vow_dealloc_device_list.  Read each device with
// vow_read_device before making any other request.
bool vow_alloc_device_list(
    struct vow *vow,
    struct vow_alloc_device_list_error *err,
    uint32_t *count,
    uint32_t timeout_ms);
bool vow_alloc_device_list_resume(
    struct vow *vow,
    struct vow_alloc_device_list_error *err,
    uint32_t *count,
    uint32_t timeout_ms);
bool vow_read_device(
    struct vow *vow,
    struct vow_read_device_error *err,
    struct vow_device *device,
    uint32_t timeout_ms);
bool vow_dealloc_device_list(
    struct vow *vow,
    struct vow_dealloc_device_list_error *err,
    uint32_t timeout_ms);
bool vow_dealloc_device_list_resume(
    struct vow *vow,
    struct vow_dealloc_device_list_error *err,
    uint32_t timeout_ms);

// Wayland: the compositor takes linux-drm-syncobj-v1 timelines.  Windows that
// get dma-bufs then get explicit sync, if the device has syncobj timelines.
#define VOW_CREATE_DEVICE_EXPLICIT_SYNC (1u << 0)

// Has sop create the device at index in the device list, and waits for the
// driver.  The device must be missing nothing.  flags holds
// VOW_CREATE_DEVICE_* flags.  To keep the app's loop running while the driver
// works, pass a timeout_ms of 0, and call vow_create_device_resume each time
// vow_fd is readable, until it doesn't time out.
//
// On Wayland, modifiers are the modifiers that the compositor takes for
// XRGB8888 dma-bufs, at most 256.  On X11, pass none, because sop asks the X server.
bool vow_create_device(
    struct vow *vow,
    struct vow_create_device_error *err,
    uint32_t index,
    const uint64_t *modifiers,
    uint16_t modifier_count,
    uint32_t flags,
    uint32_t timeout_ms);
bool vow_create_device_resume(
    struct vow *vow,
    struct vow_create_device_error *err,
    uint32_t timeout_ms);
// Has sop destroy the device once the GPU finishes with it, and waits.
// Detach every window and destroy every image first.  vow_deinit destroys the
// device too, so an app needs this only to create another device with the
// same sop.
bool vow_destroy_device(
    struct vow *vow,
    struct vow_destroy_device_error *err,
    uint32_t timeout_ms);
bool vow_destroy_device_resume(
    struct vow *vow,
    struct vow_destroy_device_error *err,
    uint32_t timeout_ms);
// The buffer's memory, which belongs to the device.  It's valid only while a
// device exists, and each vow_create_device gives new memory.  Write a buffer
// only while no frame that reads it is in flight.
uint8_t *vow_buffer(struct vow *vow, uint32_t buffer);
// The buffer's device address, a multiple of 16, for shaders to read the
// buffer through push constants.  Each vow_create_device gives a new address.
uint64_t vow_buffer_address(const struct vow *vow, uint32_t buffer);

// Windows

// Has sop present into the window.  handle is the X11 window, or the
// wl_surface's object id.  On Wayland, give the window its images right
// after, with vow_new_window_images and then vow_set_window_buffers.
bool vow_attach_window(
    struct vow *vow,
    struct vow_attach_window_error *err,
    uint32_t window,
    uint32_t handle,
    uint16_t width,
    uint16_t height,
    uint32_t timeout_ms);
bool vow_attach_window_resume(
    struct vow *vow,
    struct vow_attach_window_error *err,
    uint32_t timeout_ms);

// X11 only: the X server reported the window destroyed.  sop drops the frame
// in flight, because the X server never reports it shown.
#define VOW_DETACH_WINDOW_DESTROYED (1u << 0)

// Has sop stop presenting into the window.  The window must have no frame in
// flight, unless it was destroyed.  flags holds VOW_DETACH_WINDOW_* flags.
// retire_timeout_ms bounds sop freeing the window's renderer once the GPU is
// done with it.
bool vow_detach_window(
    struct vow *vow,
    struct vow_detach_window_error *err,
    uint32_t window,
    uint32_t flags,
    uint32_t retire_timeout_ms,
    uint32_t timeout_ms);
bool vow_detach_window_resume(
    struct vow *vow,
    struct vow_detach_window_error *err,
    uint32_t timeout_ms);

// Tells sop the window's new size.  On Wayland, give the window its new images
// right after.  Once vow_resize_window returns, sop commits none of the old
// buffers, so the app can destroy them.  After a failed resize, the window
// takes no frame until a resize succeeds.  retire_timeout_ms bounds sop
// freeing the window's old renderer once the GPU is done with it.
bool vow_resize_window(
    struct vow *vow,
    struct vow_resize_window_error *err,
    uint32_t window,
    uint16_t width,
    uint16_t height,
    uint32_t retire_timeout_ms,
    uint32_t timeout_ms);
bool vow_resize_window_resume(
    struct vow *vow,
    struct vow_resize_window_error *err,
    uint32_t timeout_ms);

enum vow_window_images_memory { VOW_WINDOW_IMAGES_SHM, VOW_WINDOW_IMAGES_DMABUF };

// Wayland: XRGB8888 images for the window's buffers.  The app makes buffer i
// from image i.  Its layout is display's struct display_window_images, so the
// app can pass it to display as one.  Its arrays stay valid until the
// window's next vow_new_window_images, or vow_deinit.
//
// vow owns every fd in the images, and the app must not close them.  vow
// closes the dma-buf and timeline fds at vow_set_window_buffers, at the
// window's next resize or detach, or at vow_deinit.  It closes the memfd at
// vow_deinit.
struct vow_window_images {
    uint16_t width;
    uint16_t height;
    // vow_config.window_buffering's.
    uint32_t count;
    enum vow_window_images_memory memory;
    union {
        // For one wl_shm pool.
        struct {
            int memfd;
            uint32_t size;
            uint32_t stride;
            const uint32_t *offsets;
        } shm;
        // For zwp_linux_dmabuf_v1: one single-plane dma-buf per image.
        struct {
            const int *fds;
            const uint64_t *modifiers;
            const uint32_t *offsets;
            const uint32_t *strides;
            // With explicit sync, each image's DRM syncobj timeline, for
            // wp_linux_drm_syncobj_manager_v1, else NULL.
            const int *timelines;
        } dmabuf;
    };
};

// Wayland: sets has_images to whether the window has new images, from
// vow_attach_window or vow_resize_window, and fills images if so.  The app
// makes a wl_buffer from each image, and passes them to
// vow_set_window_buffers.
bool vow_new_window_images(
    struct vow *vow,
    struct vow_new_window_images_error *err,
    uint32_t window,
    bool *has_images,
    struct vow_window_images *images,
    uint32_t timeout_ms);
bool vow_new_window_images_resume(
    struct vow *vow,
    struct vow_new_window_images_error *err,
    bool *has_images,
    struct vow_window_images *images,
    uint32_t timeout_ms);

// Wayland: the wl_buffers the app made from vow_new_window_images' images.
// Its layout is display's struct display_window_buffers, so the app can pass
// display's as one.
struct vow_window_buffers {
    // The wl_buffers' object ids, in the images' order.
    const uint32_t *ids;
    // vow_config.window_buffering's.
    uint32_t count;
    // NULL unless the images came with timelines.  Then syncobj_surface is
    // the window's wp_linux_drm_syncobj_surface_v1, and syncobj_timelines are
    // each buffer's wp_linux_drm_syncobj_timeline_v1.
    const uint32_t *syncobj_timelines;
    uint32_t syncobj_surface;
};

// Wayland: gives sop the wl_buffers that the app made from
// vow_new_window_images' images.  Until then, the window takes no frame.
bool vow_set_window_buffers(
    struct vow *vow,
    struct vow_set_window_buffers_error *err,
    uint32_t window,
    const struct vow_window_buffers *buffers,
    uint32_t timeout_ms);
bool vow_set_window_buffers_resume(
    struct vow *vow,
    struct vow_set_window_buffers_error *err,
    uint32_t timeout_ms);

// Wayland, without explicit sync: call it at the buffer's wl_buffer.release
// event.
void vow_release_window_buffer(struct vow *vow, uint32_t window, uint32_t index);

enum vow_presenting {
    // dma-bufs, which the display server reads without a copy.
    VOW_PRESENTING_DMABUF,
    // Frames copied into shared memory, for MIT-SHM or wl_shm.
    VOW_PRESENTING_SHM,
    // Frames the GPU copies into linear dma-bufs, on an X server without
    // DRI3 1.2.
    VOW_PRESENTING_LINEAR_DMABUF,
};

// How sop presents the attached window's frames.
enum vow_presenting vow_presenting(const struct vow *vow, uint32_t window);

// Frames

struct vow_frame;

// Whether sop can present a frame into the window.  The window must be
// attached, have no frame in flight, and have no failed frame or resize that
// waits for a vow_resize_window.  On Wayland it must also have its buffers.
bool vow_window_ready(const struct vow *vow, uint32_t window);

// Empties the window's frame, and returns it for the app to write before
// vow_submit.  The window must have no frame in flight.
struct vow_frame *vow_begin_frame(struct vow *vow, uint32_t window);

// Has sop draw and present the window's frame.  The frame stays in flight
// until the display server reports it shown and the app calls
// vow_frame_shown, or until vow_frame_failure reports its failure.
//
// On Wayland, request the frame's presentation feedback and flush the
// connection before vow_submit, so the request reaches the compositor before
// sop's commit.
//
// frame_timeout_ms bounds sop each time it's out of its main loop for the
// frame: taking it, and finishing it once the GPU is done.  It doesn't bound
// the GPU.
void vow_submit(struct vow *vow, uint32_t window, uint32_t frame_timeout_ms);

// Whether the GPU finished the window's frame in flight.  If it never does,
// the GPU or its driver hung.  The app decides how long to wait, then gives
// up with vow_deinit.
bool vow_frame_rendered(const struct vow *vow, uint32_t window);

// Tells vow that the display server showed the window's frame in flight.
// Call it at Present's CompleteNotify event on X11, or at the frame's
// presentation feedback on Wayland.
void vow_frame_shown(struct vow *vow, uint32_t window);

// Returns true and fills err if the window's last frame failed.  Any call
// that reads from sop can take the failure, so check it before waiting on
// vow_fd.  After a failure, the window takes no frame until
// vow_resize_window.
bool vow_frame_failure(const struct vow *vow, uint32_t window, struct vow_frame_error *err);

// A frame's uploads run first, then its passes, each drawing the draws added
// after it.

// Copies the texture's pixels from the buffer, starting offset bytes into it.
void vow_frame_upload(struct vow_frame *frame, uint32_t buffer, uint32_t texture, uint32_t offset);

// What a pass starts its target with, as VkAttachmentLoadOp.  In a window's
// first pass, LOAD gives undefined contents: an older frame or the last one,
// depending on how sop presents the window.  DONT_CARE leaves them undefined,
// for a pass that draws every pixel.
enum vow_load_op {
    VOW_LOAD_OP_CLEAR,
    VOW_LOAD_OP_LOAD,
    VOW_LOAD_OP_DONT_CARE,
};

// Starts a pass, which starts its target as load_op says.  clear is the color
// for VOW_LOAD_OP_CLEAR, and NULL otherwise.
void vow_frame_pass(struct vow_frame *frame, enum vow_load_op load_op, const float clear[4]);

// A rectangle in the target, in pixels, that limits a draw.
struct vow_clip {
    uint16_t x;
    uint16_t y;
    uint16_t width;
    uint16_t height;
};

enum { VOW_CLIP_NONE = 0xffff };

// Adds a clip, and returns its index for vow_frame_draw.
uint16_t vow_frame_clip(struct vow_frame *frame, struct vow_clip clip);

// Adds a draw to the last pass.  push holds the draw's push constants, and
// push_size must be the pipeline's.  clip is VOW_CLIP_NONE or an index from
// vow_frame_clip.
void vow_frame_draw(
    struct vow_frame *frame,
    uint32_t pipeline,
    const void *push,
    uint32_t push_size,
    uint32_t vertex_count,
    uint32_t instance_count,
    uint16_t clip);

// Images

// Has sop create an image of width by height, for frames that the app reads
// back instead of showing.  Call it after vow_create_device.  If the image
// exists, destroy it first.
bool vow_create_image(
    struct vow *vow,
    struct vow_create_image_error *err,
    uint32_t image,
    uint16_t width,
    uint16_t height,
    uint32_t timeout_ms);
bool vow_create_image_resume(
    struct vow *vow,
    struct vow_create_image_error *err,
    uint32_t timeout_ms);

// retire_timeout_ms bounds sop freeing the image's renderer once the GPU is
// done with it.
bool vow_destroy_image(
    struct vow *vow,
    struct vow_destroy_image_error *err,
    uint32_t image,
    uint32_t retire_timeout_ms,
    uint32_t timeout_ms);
bool vow_destroy_image_resume(
    struct vow *vow,
    struct vow_destroy_image_error *err,
    uint32_t timeout_ms);

// Empties the image's frame, and returns it for the app to write before
// vow_draw_image.  The image must not be drawing.
struct vow_frame *vow_begin_image_frame(struct vow *vow, uint32_t image);

// Has sop draw the image's frame, without waiting for the GPU.
// vow_image_drawn or vow_image_failure reports when the draw is done.  Until
// then, leave the frame and the buffers it draws from unchanged.
// draw_timeout_ms bounds sop each time it's out of its main loop for the draw:
// drawing, and finishing once the GPU is done.  It doesn't bound the GPU.
bool vow_draw_image(
    struct vow *vow,
    struct vow_draw_image_error *err,
    uint32_t image,
    uint32_t draw_timeout_ms,
    uint32_t timeout_ms);
bool vow_draw_image_resume(
    struct vow *vow,
    struct vow_draw_image_error *err,
    uint32_t timeout_ms);

// Whether the image's last draw succeeded, so that vow_image_pixels returns
// its pixels.
bool vow_image_drawn(const struct vow *vow, uint32_t image);

// Returns true and fills err if the image's last draw failed.  After a
// failure, the image takes no draw until the app destroys it and creates it
// again.
bool vow_image_failure(const struct vow *vow, uint32_t image, struct vow_frame_error *err);

// The pixels of the image's last draw, once vow_image_drawn returns true:
// BGRA rows packed at the image's width, width * height * 4 bytes.  They stay
// valid until the image's next vow_draw_image, vow_create_image or
// vow_destroy_image, or until vow_deinit.
const uint8_t *vow_image_pixels(const struct vow *vow, uint32_t image);

#ifdef __cplusplus
}
#endif

#endif
