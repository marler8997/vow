// The triangle example in C: a window that sop draws a spinning triangle
// into, on Wayland or X11.  It talks to the display server through display's
// C API, and draws through libvow's, so it links no system library but libc.

#define _GNU_SOURCE
#include <display.h>
#include <vow.h>

#include <errno.h>
#include <inttypes.h>
#include <math.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

struct push {
    float colors[3][4];
    float positions[3][2];
};

static const uint8_t vertex_spirv[] = {
#embed "triangle.vert.spv"
};
static const uint8_t fragment_spirv[] = {
#embed "triangle.frag.spv"
};

enum { WINDOW_MAIN, WINDOW_COUNT };
enum { PIPELINE_TRIANGLE };

static const struct vow_frame_config windows[] = {
    [WINDOW_MAIN] = {.name = "main", .limits = {.max_passes = 1, .max_draws = 1}},
};
static const struct vow_pipeline_config pipelines[] = {
    [PIPELINE_TRIANGLE] = {
        .name = "triangle",
        .vertex_spirv = vertex_spirv,
        .vertex_spirv_size = sizeof vertex_spirv,
        .fragment_spirv = fragment_spirv,
        .fragment_spirv_size = sizeof fragment_spirv,
        .push_size = sizeof(struct push),
        .topology = VOW_TOPOLOGY_TRIANGLE_LIST,
    },
};
static const struct vow_config config = {
    .application_name = "triangle",
    .windows = windows,
    .window_count = WINDOW_COUNT,
    .pipelines = pipelines,
    .pipeline_count = 1,
};

static const float background[4] = {0.2f, 0.2f, 0.2f, 1};
static const float triangle[3][2] = {{-0.5f, 0.5f}, {0.5f, 0.5f}, {0, -0.5f}};
static const float colors[3][4] = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}};

enum { MAX_MODIFIERS = 64 };
// A new sop fixes sop exiting, a timed-out call and a lost device, but one
// that keeps failing would restart forever.
enum { MAX_RESTARTS = 3 };
// Each restart forgets a frame's feedback that may never be answered.
static_assert(MAX_RESTARTS <= DISPLAY_MAX_FORGOTTEN_FEEDBACKS);
// How long the GPU gets to finish a frame before the app takes it for hung.
enum { RENDER_TIMEOUT_MS = 5000 };

struct app {
    struct display *display;
    struct vow *vow;
    struct timespec start;
    // The compositor's, for vow, from the events before DISPLAY_EVENT_READY.
    uint64_t modifiers[MAX_MODIFIERS];
    uint16_t modifier_count;
    bool has_main_device;
    uint64_t main_device;
    bool explicit_sync;
    // From DISPLAY_EVENT_CREATED and DISPLAY_EVENT_RESIZE, to attach the
    // window to a new sop.
    bool has_window;
    uint32_t handle;
    uint16_t width;
    uint16_t height;
    bool presenting;
    // When the GPU has to finish the frame in flight, in seconds since start.
    double render_deadline;
    // Since a frame was last shown.
    int restarts;
};

[[noreturn]] [[gnu::format(printf, 1, 2)]] static void die(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    fputs("triangle: ", stderr);
    vfprintf(stderr, format, args);
    fputc('\n', stderr);
    va_end(args);
    exit(1);
}

static double seconds(const struct timespec *start)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) die("clock_gettime failed, errno %d", errno);
    return (double)(now.tv_sec - start->tv_sec) + (double)(now.tv_nsec - start->tv_nsec) / 1e9;
}

// Logs a vow call's failure that a new sop fixes, and returns false for the
// caller to return up to main, which restarts sop.  Once MAX_RESTARTS in a
// row showed no frame, it ends sop, which logs where sop is stuck after a
// timeout, and dies.
static bool restart_sop(struct app *app, const char *message)
{
    if (app->restarts == MAX_RESTARTS) {
        vow_deinit(app->vow, VOW_TIMEOUT_DEFAULT);
        die("%s, after restarting sop %d times in a row", message, MAX_RESTARTS);
    }
    app->restarts++;
    fprintf(stderr, "triangle: %s, restarting sop\n", message);
    return false;
}

static void flush(struct app *app)
{
    struct display_write_error err;
    if (!display_flush(app->display, &err)) die("%s", err.message);
}

// Draws and submits the next frame, if vow can present into the window and
// no frame is in flight.
static void draw(struct app *app)
{
    if (app->presenting || !vow_window_ready(app->vow, WINDOW_MAIN)) return;
    float angle = (float)seconds(&app->start);
    struct push push;
    memcpy(push.colors, colors, sizeof colors);
    for (int i = 0; i < 3; i++) {
        push.positions[i][0] = cosf(angle) * triangle[i][0] - sinf(angle) * triangle[i][1];
        push.positions[i][1] = sinf(angle) * triangle[i][0] + cosf(angle) * triangle[i][1];
    }
    struct vow_frame *frame = vow_begin_frame(app->vow, WINDOW_MAIN);
    vow_frame_pass(frame, VOW_LOAD_OP_CLEAR, background);
    vow_frame_draw(frame, PIPELINE_TRIANGLE, &push, sizeof push, 3, 1, VOW_CLIP_NONE);
    // Wayland: the feedback request has to reach the compositor before sop's
    // commit, so it's written and flushed first
    struct display_write_error err;
    if (!display_write_presentation_feedback(app->display, &err, WINDOW_MAIN)) {
        die("%s", err.message);
    }
    flush(app);
    vow_submit(app->vow, WINDOW_MAIN, VOW_TIMEOUT_DEFAULT);
    app->presenting = true;
    app->render_deadline = seconds(&app->start) + RENDER_TIMEOUT_MS / 1000.0;
}

// Returns false if sop has to restart.
static bool set_buffers(struct app *app, const struct display_window_buffers *buffers)
{
    struct vow_window_buffers vow_buffers = {
        .syncobj_surface = buffers->syncobj_surface,
    };
    memcpy(vow_buffers.ids, buffers->ids, sizeof vow_buffers.ids);
    memcpy(vow_buffers.syncobj_timelines, buffers->syncobj_timelines,
        sizeof vow_buffers.syncobj_timelines);
    struct vow_set_window_buffers_error err;
    if (!vow_set_window_buffers(app->vow, &err, WINDOW_MAIN, &vow_buffers, VOW_TIMEOUT_DEFAULT)) {
        return restart_sop(app, err.message);
    }
    return true;
}

// Wayland: makes buffers from the images vow made for the window at its attach
// or resize.  On X11, vow makes no images.  Returns false if sop has to
// restart.
static bool give_window_images(struct app *app)
{
    bool has_images;
    struct vow_window_images images;
    {
        struct vow_new_window_images_error err;
        if (!vow_new_window_images(app->vow, &err, WINDOW_MAIN, &has_images, &images,
                VOW_TIMEOUT_DEFAULT)) {
            if (err.kind == VOW_NEW_WINDOW_IMAGES_ERROR_SOP_EXITED ||
                err.kind == VOW_NEW_WINDOW_IMAGES_ERROR_TIMED_OUT) {
                return restart_sop(app, err.message);
            }
            die("%s", err.message);
        }
    }
    if (!has_images) return true;
    struct display_window_images display_images = {
        .width = images.width,
        .height = images.height,
        .count = VOW_WINDOW_BUFFER_COUNT,
    };
    if (images.memory == VOW_WINDOW_IMAGES_SHM) {
        display_images.memory = DISPLAY_WINDOW_IMAGES_SHM;
        display_images.shm.memfd = images.shm.memfd;
        display_images.shm.size = images.shm.size;
        display_images.shm.stride = images.shm.stride;
        memcpy(display_images.shm.offsets, images.shm.offsets, sizeof images.shm.offsets);
    } else {
        display_images.memory = DISPLAY_WINDOW_IMAGES_DMABUF;
        memcpy(display_images.dmabuf.fds, images.dmabuf.fds, sizeof images.dmabuf.fds);
        memcpy(display_images.dmabuf.modifiers, images.dmabuf.modifiers,
            sizeof images.dmabuf.modifiers);
        memcpy(display_images.dmabuf.offsets, images.dmabuf.offsets,
            sizeof images.dmabuf.offsets);
        memcpy(display_images.dmabuf.strides, images.dmabuf.strides,
            sizeof images.dmabuf.strides);
        memcpy(display_images.dmabuf.timelines, images.dmabuf.timelines,
            sizeof images.dmabuf.timelines);
    }
    bool has_buffers;
    struct display_window_buffers buffers;
    struct display_write_error err;
    if (!display_write_window_buffers(app->display, &err, WINDOW_MAIN, &display_images,
            &has_buffers, &buffers)) {
        die("%s", err.message);
    }
    // otherwise they come with DISPLAY_EVENT_WINDOW_BUFFERS
    return !has_buffers || set_buffers(app, &buffers);
}

// Attaches the window to sop, and draws its first frame.  Returns false if
// sop has to restart.
static bool attach(struct app *app)
{
    struct vow_attach_window_error err;
    if (!vow_attach_window(app->vow, &err, WINDOW_MAIN, app->handle, app->width, app->height,
            VOW_TIMEOUT_DEFAULT)) {
        if (err.kind == VOW_ATTACH_WINDOW_ERROR_SOP_EXITED || err.kind == VOW_ATTACH_WINDOW_ERROR_TIMED_OUT) {
            return restart_sop(app, err.message);
        }
        die("%s", err.message);
    }
    if (!give_window_images(app)) return false;
    draw(app);
    return true;
}

// Starts sop and creates a device on the best GPU: a discrete one, then an
// integrated one.  Returns false if sop has to restart.
static bool start_vow(struct app *app)
{
    struct vow_display vow_display;
    struct display_x11 x11;
    if (display_x11(app->display, &x11)) {
        if (!x11.has_shm) die("the X server has no MIT-SHM 1.2, which vow needs");
        if (!x11.has_present) die("the X server has no Present extension, which vow needs");
        struct display_renderer renderer;
        struct display_connect_error err;
        if (!display_connect_renderer(app->display, &err, &renderer)) die("%s", err.message);
        vow_display = (struct vow_display){.kind = VOW_DISPLAY_X11, .x11 = {
            .socket = renderer.socket,
            .resource_id_base = renderer.resource_id_base,
            .resource_id_mask = renderer.resource_id_mask,
            .depth = x11.depth,
            .shm_opcode = x11.shm_opcode,
            .present_opcode = x11.present_opcode,
            .dri3 = x11.has_dri3,
            .dri3_opcode = x11.dri3_opcode,
            .dri3_modifiers = x11.dri3_modifiers,
            .root = x11.root,
            .present_serial_base = renderer.present_serial_base,
        }};
    } else {
        vow_display = (struct vow_display){.kind = VOW_DISPLAY_WAYLAND, .wayland = {
            .socket = display_socket(app->display),
            .has_main_device = app->has_main_device,
            .main_device = app->main_device,
        }};
    }
    {
        struct vow_init_error err;
        app->vow = vow_init(&config, &(struct vow_options){
            .envp = environ,
            .display = vow_display,
            .sop_stderr = -1,
        }, &err);
        if (!app->vow) die("starting sop failed: %s", err.message);
    }
    {
        struct vow_load_vulkan_error err;
        if (!vow_load_vulkan(app->vow, &err, VOW_TIMEOUT_DEFAULT)) {
            if (err.kind == VOW_LOAD_VULKAN_ERROR_SOP_EXITED || err.kind == VOW_LOAD_VULKAN_ERROR_TIMED_OUT) {
                return restart_sop(app, err.message);
            }
            die("%s", err.message);
        }
    }
    uint32_t device_count;
    {
        struct vow_alloc_device_list_error err;
        if (!vow_alloc_device_list(app->vow, &err, &device_count, VOW_TIMEOUT_DEFAULT)) {
            if (err.kind == VOW_ALLOC_DEVICE_LIST_ERROR_SOP_EXITED ||
                err.kind == VOW_ALLOC_DEVICE_LIST_ERROR_TIMED_OUT) {
                return restart_sop(app, err.message);
            }
            die("%s", err.message);
        }
    }
    int best = -1, best_rank = 0;
    for (uint32_t i = 0; i < device_count; i++) {
        struct vow_device device;
        struct vow_read_device_error err;
        // both of its kinds, sop exiting and a timeout, a new sop fixes
        if (!vow_read_device(app->vow, &err, &device, VOW_TIMEOUT_DEFAULT)) {
            return restart_sop(app, err.message);
        }
        fprintf(stderr, "triangle: device %u: %s, missing %u\n", i, device.name, device.missing);
        if (device.missing != VOW_DEVICE_MISSING_NOTHING) continue;
        int rank = device.type == VOW_DEVICE_TYPE_DISCRETE_GPU ? 3
            : device.type == VOW_DEVICE_TYPE_INTEGRATED_GPU ? 2
            : 1;
        if (rank > best_rank) {
            best = (int)i;
            best_rank = rank;
        }
    }
    if (best < 0) die("vow found no GPU it can use");
    {
        struct vow_create_device_error err;
        if (!vow_create_device(app->vow, &err, (uint32_t)best, app->modifiers,
                app->modifier_count, app->explicit_sync ? VOW_CREATE_DEVICE_EXPLICIT_SYNC : 0,
                VOW_TIMEOUT_DEFAULT)) {
            if (err.kind == VOW_CREATE_DEVICE_ERROR_SOP_EXITED ||
                err.kind == VOW_CREATE_DEVICE_ERROR_DEVICE_LOST ||
                err.kind == VOW_CREATE_DEVICE_ERROR_TIMED_OUT) {
                return restart_sop(app, err.message);
            }
            die("%s", err.message);
        }
    }
    struct vow_dealloc_device_list_error err;
    // both of its kinds, sop exiting and a timeout, a new sop fixes
    if (!vow_dealloc_device_list(app->vow, &err, VOW_TIMEOUT_DEFAULT)) {
        return restart_sop(app, err.message);
    }
    return true;
}

// Ends sop, starts a new one, and attaches the window to it again.
static void restart(struct app *app)
{
    for (;;) {
        if (!display_forget_renderer(app->display, WINDOW_MAIN)) {
            die("the compositor didn't answer the window's last %d frames' feedbacks",
                DISPLAY_MAX_FORGOTTEN_FEEDBACKS);
        }
        vow_deinit(app->vow, VOW_TIMEOUT_DEFAULT);
        app->vow = NULL;
        app->presenting = false;
        if (start_vow(app) && (!app->has_window || attach(app))) return;
    }
}

enum handled { HANDLED, HANDLED_CLOSE, HANDLED_RESTART };

static enum handled handle(struct app *app, const struct display_event *event)
{
    switch (event->kind) {
    case DISPLAY_EVENT_DMABUF_MODIFIER:
        if (app->modifier_count == MAX_MODIFIERS) die("over %d dma-buf modifiers", MAX_MODIFIERS);
        app->modifiers[app->modifier_count++] = event->dmabuf_modifier;
        break;
    case DISPLAY_EVENT_DMABUF_MAIN_DEVICE:
        app->has_main_device = true;
        app->main_device = event->dmabuf_main_device;
        break;
    case DISPLAY_EVENT_EXPLICIT_SYNC:
        app->explicit_sync = true;
        break;
    case DISPLAY_EVENT_READY: {
        struct display_write_error err;
        if (!display_write_create_window(app->display, &err, WINDOW_MAIN, 640, 480) ||
            !display_write_set_title(app->display, &err, WINDOW_MAIN, "triangle") ||
            !display_write_show_window(app->display, &err, WINDOW_MAIN)) {
            die("%s", err.message);
        }
        if (!start_vow(app)) return HANDLED_RESTART;
        break;
    }
    case DISPLAY_EVENT_CREATED:
        app->has_window = true;
        app->handle = event->created.handle;
        app->width = event->created.width;
        app->height = event->created.height;
        if (!attach(app)) return HANDLED_RESTART;
        break;
    case DISPLAY_EVENT_RESIZE: {
        app->width = event->resize.width;
        app->height = event->resize.height;
        struct vow_resize_window_error err;
        if (!vow_resize_window(app->vow, &err, WINDOW_MAIN, event->resize.width,
                event->resize.height, VOW_TIMEOUT_DEFAULT, VOW_TIMEOUT_DEFAULT)) {
            if (err.kind == VOW_RESIZE_WINDOW_ERROR_SOP_EXITED ||
                err.kind == VOW_RESIZE_WINDOW_ERROR_TIMED_OUT) {
                restart_sop(app, err.message);
                return HANDLED_RESTART;
            }
            die("%s", err.message);
        }
        if (!give_window_images(app)) return HANDLED_RESTART;
        draw(app);
        break;
    }
    case DISPLAY_EVENT_SHOWN:
        app->restarts = 0;
        vow_frame_shown(app->vow, WINDOW_MAIN);
        app->presenting = false;
        draw(app);
        break;
    case DISPLAY_EVENT_BUFFER_RELEASED:
        vow_release_window_buffer(app->vow, WINDOW_MAIN, event->buffer_released.index);
        break;
    case DISPLAY_EVENT_WINDOW_BUFFERS:
        if (!set_buffers(app, &event->window_buffers.buffers)) return HANDLED_RESTART;
        draw(app);
        break;
    case DISPLAY_EVENT_WINDOW_BUFFERS_REFUSED:
        // sop picks shared memory without the compositor's modifiers
        fprintf(stderr, "triangle: the compositor refused the window's dma-bufs, so sop restarts "
            "without them\n");
        app->modifier_count = 0;
        return HANDLED_RESTART;
    case DISPLAY_EVENT_CLOSE:
    case DISPLAY_EVENT_DESTROYED:
        return HANDLED_CLOSE;
    case DISPLAY_EVENT_X11_ERROR:
        die("X11 error: %s", event->x11_error.message);
    case DISPLAY_EVENT_POINTER:
        die("a pointer event, which the configuration didn't ask for");
    }
    return HANDLED;
}

// The poll timeout until the frame in flight's render deadline, or -1 if the
// GPU already finished it or there is none.
static int render_wait_ms(const struct app *app)
{
    if (!app->presenting || vow_frame_rendered(app->vow, WINDOW_MAIN)) return -1;
    double left = app->render_deadline - seconds(&app->start);
    return left <= 0 ? 0 : (int)(left * 1000) + 1;
}

// Prints a bug that libvow found, with addresses for addr2line, and ends the
// process.
void vow_on_panic(const char *message, size_t size, const uintptr_t *trace, size_t trace_count)
{
    fprintf(stderr, "vow panic: %.*s\n", (int)size, message);
    for (size_t i = 0; i < trace_count; i++) fprintf(stderr, "  0x%" PRIxPTR "\n", trace[i]);
    abort();
}

int main(void)
{
    struct app app = {0};
    if (clock_gettime(CLOCK_MONOTONIC, &app.start) != 0) die("clock_gettime failed, errno %d", errno);
    {
        struct display_connect_error err;
        app.display = display_connect(&(struct display_config){.window_count = WINDOW_COUNT},
            environ, &err);
        if (!app.display) die("%s", err.message);
    }
    for (;;) {
        for (;;) {
            bool has_event;
            struct display_event event;
            struct display_event_error err;
            if (!display_handle_buffered_events(app.display, &err, &has_event, &event)) {
                die("display error: %s", err.message);
            }
            if (!has_event) break;
            switch (handle(&app, &event)) {
            case HANDLED:
                break;
            case HANDLED_CLOSE:
                if (app.vow) vow_deinit(app.vow, VOW_TIMEOUT_DEFAULT);
                display_close(app.display);
                return 0;
            case HANDLED_RESTART:
                restart(&app);
                break;
            }
        }
        if (app.vow) {
            struct vow_frame_error err;
            if (vow_frame_failure(app.vow, WINDOW_MAIN, &err)) {
                if (err.kind != VOW_FRAME_ERROR_DEVICE_LOST) die("a frame failed: %s", err.message);
                restart_sop(&app, err.message);
                restart(&app);
                continue;
            }
        }
        flush(&app);
        int wait_ms = app.vow ? render_wait_ms(&app) : -1;
        if (wait_ms == 0) {
            restart_sop(&app, "the GPU didn't finish a frame in time");
            restart(&app);
            continue;
        }
        struct pollfd fds[2] = {
            {.fd = display_socket(app.display), .events = POLLIN},
            // poll skips a negative fd
            {.fd = app.vow ? vow_fd(app.vow) : -1, .events = POLLIN},
        };
        if (poll(fds, 2, wait_ms) < 0) die("poll failed, errno %d", errno);
        if (fds[1].revents) {
            struct vow_dispatch_error err;
            // its one kind, sop exiting, a new sop fixes
            if (!vow_dispatch(app.vow, &err)) {
                restart_sop(&app, err.message);
                restart(&app);
                continue;
            }
            draw(&app);
        }
        if (fds[0].revents) {
            struct display_read_error err;
            if (!display_fill_more(app.display, &err)) die("%s", err.message);
        }
    }
}
