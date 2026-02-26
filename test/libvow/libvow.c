// Tests libvow through vow.h, as a C app uses it: vow_init's errors for an
// invalid configuration, the misuse checks that abort, and drawing into an
// image with no display server.

#define _GNU_SOURCE
#include <inttypes.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include <vow.h>

static const uint8_t solid_vert[] = {
#embed "solid.vert.spv"
};
static const uint8_t solid_frag[] = {
#embed "solid.frag.spv"
};
static const uint8_t rects_vert[] = {
#embed "rects.vert.spv"
};

enum { IMAGE_MAIN, IMAGE_COUNT };
enum { PIPELINE_SOLID, PIPELINE_BLENDED, PIPELINE_RECTS, PIPELINE_COUNT };
enum { BUFFER_RECTS, BUFFER_COUNT };

struct solid_push {
    float colors[3][4];
    float positions[3][2];
};

// rects.vert's, which draws an instance per rect.
struct rects_push {
    // The rects buffer's device address.
    uint64_t rects;
};

// In normalized device coordinates.
struct rect {
    float min[2];
    float max[2];
    float color[4];
};

enum { MAX_RECTS = 3, WIDTH = 64, HEIGHT = 48 };

// Beside the other tests, which create devices too, NVIDIA's driver can take
// longer than vow's default to load Vulkan or create a device.
enum { DEVICE_TIMEOUT_MS = 60000 };

// The whole test's limit.
enum { DEADLINE_S = 300 };

static const struct vow_frame_config images[IMAGE_COUNT] = {
    [IMAGE_MAIN] = {
        .name = "main",
        .limits = {.max_uploads = 1, .max_passes = 2, .max_draws = 2, .max_clips = 1},
    },
};

static const struct vow_blend half_over = {
    .color = {VOW_BLEND_FACTOR_SRC_ALPHA, VOW_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA, VOW_BLEND_OP_ADD},
    .alpha = {VOW_BLEND_FACTOR_ONE, VOW_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA, VOW_BLEND_OP_ADD},
};

static const struct vow_pipeline_config pipelines[PIPELINE_COUNT] = {
    [PIPELINE_SOLID] = {
        .name = "solid",
        .vertex_spirv = solid_vert,
        .vertex_spirv_size = sizeof solid_vert,
        .fragment_spirv = solid_frag,
        .fragment_spirv_size = sizeof solid_frag,
        .push_size = sizeof(struct solid_push),
        .topology = VOW_TOPOLOGY_TRIANGLE_LIST,
    },
    [PIPELINE_BLENDED] = {
        .name = "blended",
        .vertex_spirv = solid_vert,
        .vertex_spirv_size = sizeof solid_vert,
        .fragment_spirv = solid_frag,
        .fragment_spirv_size = sizeof solid_frag,
        .push_size = sizeof(struct solid_push),
        .topology = VOW_TOPOLOGY_TRIANGLE_LIST,
        .blend = &half_over,
    },
    [PIPELINE_RECTS] = {
        .name = "rects",
        .vertex_spirv = rects_vert,
        .vertex_spirv_size = sizeof rects_vert,
        .fragment_spirv = solid_frag,
        .fragment_spirv_size = sizeof solid_frag,
        .push_size = sizeof(struct rects_push),
        .topology = VOW_TOPOLOGY_TRIANGLE_LIST,
    },
};

static const struct vow_buffer_config buffers[BUFFER_COUNT] = {
    [BUFFER_RECTS] = {.name = "rects", .size = MAX_RECTS * sizeof(struct rect)},
};

// for the upload misuse cases, which need a texture and a buffer
static const struct vow_texture_config textures[] = {
    {.name = "pattern", .width = 4, .height = 4, .format = VOW_FORMAT_RGBA8_UNORM},
};

static const struct vow_config config = {
    .application_name = "libvow",
    .images = images,
    .image_count = IMAGE_COUNT,
    .pipelines = pipelines,
    .pipeline_count = PIPELINE_COUNT,
    .buffers = buffers,
    .buffer_count = BUFFER_COUNT,
    .textures = textures,
    .texture_count = sizeof textures / sizeof textures[0],
};

static const float red[4] = {1, 0, 0, 1};
static const float green[4] = {0, 1, 0, 1};
static const float blue[4] = {0, 0, 1, 1};
static const float black[4] = {0, 0, 0, 1};
static const float white[4] = {1, 1, 1, 1};

// Normalized device coordinates, -1 to 1 from the top left.
static const float top_left_half[3][2] = {{-1, -1}, {1, -1}, {-1, 1}};
static const float whole[3][2] = {{-1, -1}, {3, -1}, {-1, 3}};

struct point {
    uint32_t x;
    uint32_t y;
};

static const struct point in_top_left = {2, 2};
static const struct point in_top_right = {WIDTH - 3, 2};
static const struct point in_bottom_left = {2, HEIGHT - 3};
static const struct point in_bottom_right = {WIDTH - 3, HEIGHT - 3};

// sop's stderr, which fail prints, so a test that passes prints nothing and
// its run step can cache.
static int sop_log = -1;
static struct vow_options options;

// With only write, since the deadline's signal handler calls it too.
static void print_sop_log(void)
{
    char buffer[4096];
    off_t offset = 0;
    for (;;) {
        ssize_t size = pread(sop_log, buffer, sizeof buffer, offset);
        if (size < 0) {
            static const char message[] = "error: read of sop's log failed\n";
            // nothing can report a failed write to stderr
            [[maybe_unused]] ssize_t written = write(2, message, sizeof message - 1);
            return;
        }
        if (size == 0) return;
        if (write(2, buffer, (size_t)size) != size) return;
        offset += size;
    }
}

[[noreturn]] [[gnu::format(printf, 1, 2)]] static void fail(const char *format, ...)
{
    print_sop_log();
    fputs("error: ", stderr);
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
    fputc('\n', stderr);
    exit(1);
}

static void deadline_expired(int)
{
    static const char message[] = "error: the test took over its deadline\n";
    print_sop_log();
    // nothing can report a failed write to stderr
    [[maybe_unused]] ssize_t written = write(2, message, sizeof message - 1);
    _exit(1);
}

static void expect_misuse(void (*misuse)(void), const char *expected);
static void start_draw(struct vow *vow);
static const uint8_t *await_draw(struct vow *vow);

// The configuration that init_bad_config passes vow_init.
static const struct vow_config *bad_config;

static void init_bad_config(void)
{
    struct vow_init_error err;
    vow_init(bad_config, &options, &err);
}

static void expect_bad_config(const struct vow_config *bad, const char *expected)
{
    bad_config = bad;
    expect_misuse(init_bad_config, expected);
}

// The options that init_bad_options passes vow_init.
static const struct vow_options *bad_options;

static void init_bad_options(void)
{
    struct vow_init_error err;
    vow_init(&config, bad_options, &err);
}

static void check_bad_configs(void)
{
    struct vow_pipeline_config bad_pipelines[PIPELINE_COUNT];
    struct vow_config bad = config;
    bad.pipelines = bad_pipelines;

    memcpy(bad_pipelines, pipelines, sizeof pipelines);
    bad_pipelines[PIPELINE_RECTS].topology = 99;
    expect_bad_config(&bad, "pipeline rects has topology 99, which isn't valid");
    bad_pipelines[PIPELINE_RECTS].topology = 0;
    expect_bad_config(&bad, "pipeline rects has no topology");

    struct vow_blend bad_blend = half_over;
    bad_blend.alpha.op = 5;
    memcpy(bad_pipelines, pipelines, sizeof pipelines);
    bad_pipelines[PIPELINE_BLENDED].blend = &bad_blend;
    expect_bad_config(&bad, "pipeline blended has blend.alpha.op 5, which isn't valid");
    bad_blend = half_over;
    bad_blend.color.dst = 0;
    expect_bad_config(&bad, "pipeline blended has no blend.color.dst");

    memcpy(bad_pipelines, pipelines, sizeof pipelines);
    bad_pipelines[PIPELINE_SOLID].vertex_spirv_size -= 1;
    expect_bad_config(&bad, "pipeline solid's SPIR-V isn't whole words");

    static const uint32_t not_spirv[5] = {0};
    memcpy(bad_pipelines, pipelines, sizeof pipelines);
    bad_pipelines[PIPELINE_SOLID].fragment_spirv = not_spirv;
    bad_pipelines[PIPELINE_SOLID].fragment_spirv_size = sizeof not_spirv;
    expect_bad_config(
        &bad,
        "the configuration's fragment shader of pipeline 0 starts with 0x00000000, not "
        "SPIR-V's magic number 0x07230203");

    struct vow_buffer_config huge = {.name = "huge", .size = (size_t)1 << 32};
    bad = config;
    bad.buffers = &huge;
    bad.buffer_count = 1;
    expect_bad_config(&bad, "buffer huge is 4294967296 bytes, more than 4 GiB");

    struct vow_sampler_config bad_sampler = {.name = "bad", .filter = 7};
    bad = config;
    bad.samplers = &bad_sampler;
    bad.sampler_count = 1;
    expect_bad_config(&bad, "sampler bad has filter 7, which isn't valid");

    bad_sampler = (struct vow_sampler_config){
        .name = "bad",
        .filter = VOW_FILTER_NEAREST,
        .address_mode = 9,
    };
    bad = config;
    bad.samplers = &bad_sampler;
    bad.sampler_count = 1;
    expect_bad_config(&bad, "sampler bad has address_mode 9, which isn't valid");

    // fields left out of a designated initializer
    struct vow_options left_out = {.envp = options.envp, .display = {.kind = VOW_DISPLAY_HEADLESS}};
    bad_options = &left_out;
    expect_misuse(init_bad_options, "a sop_stderr of 0, stdin");
    left_out = (struct vow_options){.envp = options.envp, .sop_stderr = -1};
    expect_misuse(init_bad_options, "a display of kind 0");
}

// Returns, so each misuse case checks that libvow aborts after it.
void vow_on_panic(const char *message, size_t size, const uintptr_t *trace, size_t trace_count)
{
    (void)trace;
    fprintf(stderr, "panic: %.*s\ntrace: %zu addresses\n", (int)size, message, trace_count);
}

// The vow that the misuse cases use.
static struct vow *misuse_vow;

// Runs misuse in a child, and checks that it aborts with expected.
static void expect_misuse(void (*misuse)(void), const char *expected)
{
    int pipe_fds[2];
    if (pipe(pipe_fds) != 0) fail("pipe failed: %m");
    pid_t pid = fork();
    if (pid < 0) fail("fork failed: %m");
    if (pid == 0) {
        if (dup2(pipe_fds[1], 2) < 0) fail("dup2 failed: %m");
        // so the abort writes no core dump, which takes seconds
        if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0) fail("prctl failed: %m");
        misuse();
        _exit(0);
    }
    close(pipe_fds[1]);
    static char output[16384];
    size_t size = 0;
    for (;;) {
        char discard[4096];
        char *into = size < sizeof output - 1 ? output + size : discard;
        size_t room = size < sizeof output - 1 ? sizeof output - 1 - size : sizeof discard;
        ssize_t received = read(pipe_fds[0], into, room);
        if (received < 0) fail("read of a child's stderr failed: %m");
        if (received == 0) break;
        if (into != discard) size += (size_t)received;
    }
    output[size] = 0;
    close(pipe_fds[0]);
    int status;
    if (waitpid(pid, &status, 0) != pid) fail("waitpid failed: %m");
    char line[512];
    snprintf(line, sizeof line, "panic: API misuse: %s\n", expected);
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGABRT || strstr(output, line) == NULL ||
        strstr(output, "trace: 0 addresses") != NULL) {
        fail("the misuse wasn't caught as '%s' (status 0x%x), its stderr:\n%s", expected, status, output);
    }
}

static void null_vow(void) { vow_fd(NULL); }

static void init_with_pipeline_name(const char *name)
{
    struct vow_pipeline_config bad_pipelines[PIPELINE_COUNT];
    memcpy(bad_pipelines, pipelines, sizeof pipelines);
    bad_pipelines[PIPELINE_BLENDED].name = name;
    struct vow_config bad = config;
    bad.pipelines = bad_pipelines;
    struct vow_init_error err;
    vow_init(&bad, &options, &err);
}

static void null_name(void) { init_with_pipeline_name(NULL); }

static void empty_name(void) { init_with_pipeline_name(""); }

static void null_array(void)
{
    struct vow_config bad = config;
    bad.pipelines = NULL;
    struct vow_init_error err;
    vow_init(&bad, &options, &err);
}

// Fails only if sop does, so libvow must check err up front.
static void null_err(void) { vow_dispatch(misuse_vow, NULL); }

static void image_out_of_range(void) { vow_begin_image_frame(misuse_vow, IMAGE_COUNT); }

static void buffer_out_of_range(void) { vow_buffer(misuse_vow, BUFFER_COUNT); }

static void bad_create_device_flags(void)
{
    struct vow_create_device_error err;
    vow_create_device(misuse_vow, &err, 0, NULL, 0, 1u << 5, VOW_TIMEOUT_DEFAULT);
}

static void draw_pipeline_out_of_range(void)
{
    struct vow_frame *frame = vow_begin_image_frame(misuse_vow, IMAGE_MAIN);
    vow_frame_pass(frame, VOW_LOAD_OP_CLEAR, black);
    struct solid_push push = {0};
    vow_frame_draw(frame, PIPELINE_COUNT, &push, sizeof push, 3, 1, VOW_CLIP_NONE);
}

static void draw_wrong_push_size(void)
{
    struct vow_frame *frame = vow_begin_image_frame(misuse_vow, IMAGE_MAIN);
    vow_frame_pass(frame, VOW_LOAD_OP_CLEAR, black);
    struct rects_push push = {0};
    vow_frame_draw(frame, PIPELINE_SOLID, &push, sizeof push, 3, 1, VOW_CLIP_NONE);
}

static void upload_texture_out_of_range(void)
{
    struct vow_frame *frame = vow_begin_image_frame(misuse_vow, IMAGE_MAIN);
    vow_frame_upload(frame, BUFFER_RECTS, 1, 0);
}

// The rects buffer is 96 bytes, and the pattern texture 64.
static void upload(uint32_t offset)
{
    vow_frame_upload(vow_begin_image_frame(misuse_vow, IMAGE_MAIN), BUFFER_RECTS, 0, offset);
}

static void upload_misaligned(void) { upload(2); }

static void upload_past_buffer(void) { upload(100); }

static void upload_over_buffer_end(void) { upload(64); }

static void begin_while_drawing(void) { vow_begin_image_frame(misuse_vow, IMAGE_MAIN); }

static void draw_while_drawing(void)
{
    struct vow_draw_image_error err;
    vow_draw_image(misuse_vow, &err, IMAGE_MAIN, VOW_TIMEOUT_DEFAULT, VOW_TIMEOUT_DEFAULT);
}

static void destroy_while_drawing(void)
{
    struct vow_destroy_image_error err;
    vow_destroy_image(misuse_vow, &err, IMAGE_MAIN, VOW_TIMEOUT_DEFAULT, VOW_TIMEOUT_DEFAULT);
}

static void pixels_before_draw(void) { vow_image_pixels(misuse_vow, IMAGE_MAIN); }

static void create_created_image(void)
{
    struct vow_create_image_error err;
    vow_create_image(misuse_vow, &err, IMAGE_MAIN, WIDTH, HEIGHT, VOW_TIMEOUT_DEFAULT);
}

// sop is this child's own, which the kernel reaps at its exit, since SIGCHLD
// is ignored.
static void ignore_sigchld(void)
{
    struct vow_init_error init_err;
    struct vow *vow = vow_init(&config, &options, &init_err);
    if (vow == NULL) fail("vow error: %s", init_err.message);
    if (signal(SIGCHLD, SIG_IGN) == SIG_ERR) fail("signal failed: %m");
    vow_deinit(vow, VOW_TIMEOUT_DEFAULT);
}

static void clear_without_color(void)
{
    vow_frame_pass(vow_begin_image_frame(misuse_vow, IMAGE_MAIN), VOW_LOAD_OP_CLEAR, NULL);
}

static void load_with_color(void)
{
    vow_frame_pass(vow_begin_image_frame(misuse_vow, IMAGE_MAIN), VOW_LOAD_OP_LOAD, black);
}

static void check_misuse(struct vow *vow)
{
    misuse_vow = vow;
    expect_misuse(null_vow, "a NULL vow");
    expect_misuse(null_name, "pipeline 1 has a NULL name");
    expect_misuse(empty_name, "pipeline 1 has an empty name");
    expect_misuse(null_array, "the configuration's pipelines are NULL, with a count of 3");
    expect_misuse(null_err, "a NULL struct vow_dispatch_error *");
    expect_misuse(image_out_of_range, "image 1, but the configuration has 1 images");
    expect_misuse(buffer_out_of_range, "buffer 1, but the configuration has 1 buffers");
    expect_misuse(bad_create_device_flags, "vow_create_device's flags are 0x20");
    expect_misuse(
        draw_pipeline_out_of_range,
        "a draw with pipeline 3, but the configuration has 3 pipelines");
    expect_misuse(
        draw_wrong_push_size,
        "a draw with 8 bytes of push constants, but pipeline solid takes 72");
    expect_misuse(clear_without_color, "a pass with VOW_LOAD_OP_CLEAR and a NULL clear");
    expect_misuse(load_with_color, "a pass with load_op 1, which takes no clear, and a clear");
    expect_misuse(
        upload_texture_out_of_range,
        "an upload to texture 1, but the configuration has 1 textures");
    expect_misuse(
        upload_misaligned,
        "an upload of texture pattern, 64 bytes of 4 byte texels, from offset 2 in a 96 byte "
        "buffer");
    expect_misuse(
        upload_past_buffer,
        "an upload of texture pattern, 64 bytes of 4 byte texels, from offset 100 in a 96 byte "
        "buffer");
    expect_misuse(
        upload_over_buffer_end,
        "an upload of texture pattern, 64 bytes of 4 byte texels, from offset 64 in a 96 byte "
        "buffer");
    expect_misuse(
        ignore_sigchld,
        "waitid sop failed with ECHILD: something else in the app reaped sop, such as a "
        "waitpid(-1), or SIGCHLD set to SIG_IGN");

    // vow's image calls, while main draws
    start_draw(vow);
    expect_misuse(begin_while_drawing, "beginImageFrame for image main while it's drawing");
    expect_misuse(draw_while_drawing, "drawImage of image main while it's drawing");
    expect_misuse(destroy_while_drawing, "destroyImage of image main while it's drawing");
    await_draw(vow);

    // and after main is created again, with no draw
    {
        struct vow_destroy_image_error err;
        if (!vow_destroy_image(vow, &err, IMAGE_MAIN, VOW_TIMEOUT_DEFAULT, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
    }
    {
        struct vow_create_image_error err;
        if (!vow_create_image(vow, &err, IMAGE_MAIN, WIDTH, HEIGHT, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
    }
    expect_misuse(pixels_before_draw, "imagePixels of image main with no draw that succeeded");
    expect_misuse(create_created_image, "createImage of image main, which is created");
}

// On the best GPU sop lists: a discrete one, then an integrated one.
static void create_device(struct vow *vow)
{
    uint32_t count;
    {
        struct vow_alloc_device_list_error err;
        if (!vow_alloc_device_list(vow, &err, &count, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
    }
    int best_rank = -1;
    uint32_t best = 0;
    for (uint32_t index = 0; index < count; index++) {
        struct vow_device device;
        struct vow_read_device_error err;
        if (!vow_read_device(vow, &err, &device, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
        if (device.missing != VOW_DEVICE_MISSING_NOTHING) continue;
        int rank = device.type == VOW_DEVICE_TYPE_DISCRETE_GPU     ? 3
                 : device.type == VOW_DEVICE_TYPE_INTEGRATED_GPU ? 2
                                                                 : 1;
        if (rank > best_rank) {
            best_rank = rank;
            best = index;
        }
    }
    if (best_rank < 0) fail("vow found no GPU it can use");
    for (int attempt = 1;; attempt++) {
        struct vow_create_device_error err;
        if (vow_create_device(vow, &err, best, NULL, 0, 0, DEVICE_TIMEOUT_MS)) break;
        // NVIDIA's vkCreateDevice sometimes fails with device_lost
        if (err.kind == VOW_CREATE_DEVICE_ERROR_DEVICE_LOST && attempt < 3) continue;
        fail("vow error: %s", err.message);
    }
    struct vow_dealloc_device_list_error err;
    if (!vow_dealloc_device_list(vow, &err, VOW_TIMEOUT_DEFAULT)) fail("vow error: %s", err.message);
}

static struct solid_push solid_push(const float color[4], const float positions[3][2])
{
    struct solid_push push;
    for (int i = 0; i < 3; i++) {
        memcpy(push.colors[i], color, sizeof push.colors[i]);
        memcpy(push.positions[i], positions[i], sizeof push.positions[i]);
    }
    return push;
}

static void start_draw(struct vow *vow)
{
    struct vow_draw_image_error err;
    if (!vow_draw_image(vow, &err, IMAGE_MAIN, VOW_TIMEOUT_DEFAULT, VOW_TIMEOUT_DEFAULT)) {
        fail("vow error: %s", err.message);
    }
}

static const uint8_t *await_draw(struct vow *vow)
{
    while (!vow_image_drawn(vow, IMAGE_MAIN)) {
        struct vow_frame_error failure;
        if (vow_image_failure(vow, IMAGE_MAIN, &failure)) fail("vow error: %s", failure.message);
        struct pollfd fds[] = {{.fd = vow_fd(vow), .events = POLLIN}};
        if (poll(fds, 1, -1) < 0) fail("poll failed: %m");
        struct vow_dispatch_error err;
        if (!vow_dispatch(vow, &err)) fail("vow error: %s", err.message);
    }
    return vow_image_pixels(vow, IMAGE_MAIN);
}

static const uint8_t *draw(struct vow *vow)
{
    start_draw(vow);
    return await_draw(vow);
}

// Within 1 of expected, since 0.5 can round either way.
static void check(const uint8_t *pixels, const char *frame, struct point point, const uint8_t expected[4])
{
    const uint8_t *actual = pixels + (point.y * WIDTH + point.x) * 4;
    for (int i = 0; i < 4; i++) {
        if (abs(actual[i] - expected[i]) > 1) {
            fail("the %s frame's pixel at %" PRIu32 ",%" PRIu32 " is BGRA %u %u %u %u, not %u %u %u %u",
                frame, point.x, point.y,
                actual[0], actual[1], actual[2], actual[3],
                expected[0], expected[1], expected[2], expected[3]);
        }
    }
}

// vow logs to stderr, so the check points stderr at a memfd while
// vow_log_sop_stacks runs, and a test that passes still prints nothing.
// in linkage.cpp
int vow_test_fd_from_cpp(const struct vow *vow);

static void check_log_sop_stacks(const struct vow *vow)
{
    int log = memfd_create("vow log", MFD_CLOEXEC);
    if (log < 0) fail("memfd_create failed: %m");
    int saved_stderr = dup(STDERR_FILENO);
    if (saved_stderr < 0) fail("dup of stderr failed: %m");
    if (dup2(log, STDERR_FILENO) < 0) fail("dup2 of the log onto stderr failed: %m");
    vow_log_sop_stacks(vow);
    if (dup2(saved_stderr, STDERR_FILENO) < 0) {
        fail("dup2 to restore stderr failed: %m");
    }
    if (close(saved_stderr) != 0) fail("close of the saved stderr failed: %m");

    static char text[64 * 1024];
    ssize_t size = pread(log, text, sizeof text - 1, 0);
    if (size < 0) fail("read of vow's log failed: %m");
    if (close(log) != 0) fail("close of vow's log failed: %m");
    text[size] = 0;
    static const char *const expected[] = {
        "the app asked for sop's stacks",
        "sop thread ",
        "sop's executable mappings:\n",
    };
    for (size_t i = 0; i < sizeof expected / sizeof expected[0]; i++) {
        if (strstr(text, expected[i]) == NULL) {
            fail("vow_log_sop_stacks didn't log '%s', but this:\n%s", expected[i], text);
        }
    }
}

static void check_drawing(struct vow *vow)
{
    {
        struct vow_create_image_error err;
        if (!vow_create_image(vow, &err, IMAGE_MAIN, WIDTH, HEIGHT, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
    }

    // red over blue, then half green over both
    struct vow_frame *frame = vow_begin_image_frame(vow, IMAGE_MAIN);
    vow_frame_pass(frame, VOW_LOAD_OP_CLEAR, blue);
    struct solid_push push = solid_push(red, top_left_half);
    vow_frame_draw(frame, PIPELINE_SOLID, &push, sizeof push, 3, 1, VOW_CLIP_NONE);
    vow_frame_pass(frame, VOW_LOAD_OP_LOAD, NULL);
    push = solid_push((const float[4]){0, 1, 0, 0.5f}, whole);
    vow_frame_draw(frame, PIPELINE_BLENDED, &push, sizeof push, 3, 1, VOW_CLIP_NONE);
    const uint8_t *pixels = draw(vow);
    check(pixels, "blended", in_top_left, (const uint8_t[4]){0, 128, 128, 255});
    check(pixels, "blended", in_bottom_right, (const uint8_t[4]){128, 128, 0, 255});

    // a rect in each quadrant but the bottom right
    struct rect *rects = (struct rect *)vow_buffer(vow, BUFFER_RECTS);
    rects[0] = (struct rect){.min = {-1, -1}, .max = {0, 0}};
    rects[1] = (struct rect){.min = {0, -1}, .max = {1, 0}};
    rects[2] = (struct rect){.min = {-1, 0}, .max = {0, 1}};
    memcpy(rects[0].color, red, sizeof red);
    memcpy(rects[1].color, green, sizeof green);
    memcpy(rects[2].color, blue, sizeof blue);
    frame = vow_begin_image_frame(vow, IMAGE_MAIN);
    vow_frame_pass(frame, VOW_LOAD_OP_CLEAR, black);
    struct rects_push rects_push = {.rects = vow_buffer_address(vow, BUFFER_RECTS)};
    vow_frame_draw(frame, PIPELINE_RECTS, &rects_push, sizeof rects_push, 6, MAX_RECTS, VOW_CLIP_NONE);
    pixels = draw(vow);
    check(pixels, "instanced", in_top_left, (const uint8_t[4]){0, 0, 255, 255});
    check(pixels, "instanced", in_top_right, (const uint8_t[4]){0, 255, 0, 255});
    check(pixels, "instanced", in_bottom_left, (const uint8_t[4]){255, 0, 0, 255});
    check(pixels, "instanced", in_bottom_right, (const uint8_t[4]){0, 0, 0, 255});

    memcpy(rects[0].color, white, sizeof white);
    pixels = draw(vow);
    check(pixels, "rewritten buffer", in_top_left, (const uint8_t[4]){255, 255, 255, 255});

    // red clipped to x 16 to 47 and y 8 to 39
    frame = vow_begin_image_frame(vow, IMAGE_MAIN);
    vow_frame_pass(frame, VOW_LOAD_OP_CLEAR, black);
    uint16_t clip = vow_frame_clip(frame, (struct vow_clip){.x = 16, .y = 8, .width = 32, .height = 32});
    push = solid_push(red, whole);
    vow_frame_draw(frame, PIPELINE_SOLID, &push, sizeof push, 3, 1, clip);
    pixels = draw(vow);
    check(pixels, "clipped", (struct point){16, 8}, (const uint8_t[4]){0, 0, 255, 255});
    check(pixels, "clipped", (struct point){47, 39}, (const uint8_t[4]){0, 0, 255, 255});
    check(pixels, "clipped", (struct point){15, 30}, (const uint8_t[4]){0, 0, 0, 255});
    check(pixels, "clipped", (struct point){20, 7}, (const uint8_t[4]){0, 0, 0, 255});
    check(pixels, "clipped", (struct point){48, 30}, (const uint8_t[4]){0, 0, 0, 255});
    check(pixels, "clipped", (struct point){20, 40}, (const uint8_t[4]){0, 0, 0, 255});
}

// A texture wider than any device's maxImageDimension2D: no device can create
// it, and each says so before createDevice.
static void check_texture_over_device_limit(void)
{
    static const struct vow_texture_config wide[] = {
        {.name = "wide", .width = 65535, .height = 1, .format = VOW_FORMAT_RGBA8_UNORM},
    };
    struct vow_config wide_config = config;
    wide_config.textures = wide;
    wide_config.texture_count = 1;
    struct vow *vow;
    {
        struct vow_init_error err;
        vow = vow_init(&wide_config, &options, &err);
        if (vow == NULL) fail("vow error: %s", err.message);
    }
    {
        struct vow_load_vulkan_error err;
        if (!vow_load_vulkan(vow, &err, DEVICE_TIMEOUT_MS)) fail("vow error: %s", err.message);
    }
    uint32_t count;
    {
        struct vow_alloc_device_list_error err;
        if (!vow_alloc_device_list(vow, &err, &count, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
    }
    uint32_t too_small = 0;
    for (uint32_t index = 0; index < count; index++) {
        struct vow_device device;
        struct vow_read_device_error err;
        if (!vow_read_device(vow, &err, &device, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
        if (device.missing == VOW_DEVICE_MISSING_NOTHING) {
            fail("device %s can create a texture 65535 wide", device.name);
        }
        if (device.missing == VOW_DEVICE_MISSING_TEXTURE_SIZE) too_small++;
    }
    if (too_small == 0) fail("no device says a texture 65535 wide is too large");
    struct vow_dealloc_device_list_error err;
    if (!vow_dealloc_device_list(vow, &err, VOW_TIMEOUT_DEFAULT)) fail("vow error: %s", err.message);
    vow_deinit(vow, VOW_TIMEOUT_DEFAULT);
}

int main(int, char **, char **envp)
{
    if (signal(SIGALRM, deadline_expired) == SIG_ERR) fail("signal failed: %m");
    alarm(DEADLINE_S);
    sop_log = memfd_create("sop log", 0);
    if (sop_log < 0) fail("memfd_create failed: %m");
    options = (struct vow_options){
        .envp = envp,
        .display = {.kind = VOW_DISPLAY_HEADLESS},
        .sop_stderr = sop_log,
    };

    check_bad_configs();
    check_texture_over_device_limit();

    struct vow *vow;
    {
        struct vow_init_error err;
        vow = vow_init(&config, &options, &err);
        if (vow == NULL) fail("vow error: %s", err.message);
    }
    {
        struct vow_load_vulkan_error err;
        if (!vow_load_vulkan(vow, &err, DEVICE_TIMEOUT_MS)) fail("vow error: %s", err.message);
    }
    create_device(vow);
    check_drawing(vow);
    check_log_sop_stacks(vow);
    if (vow_test_fd_from_cpp(vow) != vow_fd(vow)) fail("vow_fd from C++ returned another fd");
    // without runtime safety, misuse is undefined behavior
    if (VOW_TEST_RUNTIME_SAFETY) check_misuse(vow);
    {
        struct vow_destroy_image_error err;
        if (!vow_destroy_image(vow, &err, IMAGE_MAIN, VOW_TIMEOUT_DEFAULT, VOW_TIMEOUT_DEFAULT)) {
            fail("vow error: %s", err.message);
        }
    }
    {
        struct vow_destroy_device_error err;
        if (!vow_destroy_device(vow, &err, DEVICE_TIMEOUT_MS)) fail("vow error: %s", err.message);
    }
    vow_deinit(vow, VOW_TIMEOUT_DEFAULT);
    return 0;
}
