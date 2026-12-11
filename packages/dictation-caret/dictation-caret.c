/*
 * dictation-caret: Wayland zwp_input_method_v2 popup indicator at the text caret.
 *
 * Registers as the seat's Wayland input method WITHOUT grabbing the keyboard,
 * so physical typing and wtype virtual-keyboard input are unaffected. Reads
 * line commands on stdin ("on" / "off") and displays a small animated 3-dot
 * indicator in a click-through input-popup surface that the compositor
 * positions at the focused app's text-input-v3 cursor rectangle.
 */
#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

#include "input-method-unstable-v2-client-protocol.h"

#define LOGICAL_W 24
#define TOP_GAP 2 /* clear of the caret's bottom edge / underline */
#define PILL_H 10
#define LOGICAL_H (TOP_GAP + PILL_H)
#define MAX_SCALE 4

struct shm_buf {
    struct app *app;
    struct wl_buffer *wl_buf;
    uint32_t *pixels;
    size_t size;
    int width;
    int height;
    int scale;
    bool busy;
};

struct app {
    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct wl_seat *seat;
    struct zwp_input_method_manager_v2 *im_manager;
    struct zwp_input_method_v2 *im;
    struct wl_surface *surface;
    struct zwp_input_popup_surface_v2 *popup;
    struct wl_callback *frame_cb;

    struct shm_buf bufs[2];

    bool running;
    int exit_code;
    bool im_refused;
    bool pending_active;
    bool pending_activate;
    bool pending_deactivate;
    bool im_active;
    bool im_has_preedit;     /* true while this IM holds an active preedit */
    bool im_has_staged_edit; /* true when commit/preedit/delete is staged */
    bool im_ack_pending;     /* coalesced empty-commit ack awaiting flush */
    uint32_t im_serial;      /* count of zwp_input_method_v2.done events */
    bool indicator_on;
    bool visible;
    bool needs_render;
    int scale;
    uint64_t anim_start_ms;

    float fg_r, fg_g, fg_b;
    float bg_r, bg_g, bg_b;

    char stdin_buf[64];
    size_t stdin_len;
};

static volatile sig_atomic_t g_stop = 0;

static void handle_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static bool parse_hex_color(const char *s, float *r, float *g, float *b) {
    if (!s) return false;
    if (s[0] == '#') s++;
    if (strlen(s) != 6) return false;
    char *end = NULL;
    unsigned long v = strtoul(s, &end, 16);
    if (!end || *end != '\0') return false;
    *r = (float)((v >> 16) & 0xff) / 255.0f;
    *g = (float)((v >> 8) & 0xff) / 255.0f;
    *b = (float)(v & 0xff) / 255.0f;
    return true;
}

static float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static void render_frame(struct app *app);

static void destroy_shm_buf(struct shm_buf *buf) {
    if (buf->wl_buf) {
        wl_buffer_destroy(buf->wl_buf);
        buf->wl_buf = NULL;
    }
    if (buf->pixels) {
        munmap(buf->pixels, buf->size);
        buf->pixels = NULL;
    }
    buf->size = 0;
    buf->width = 0;
    buf->height = 0;
    buf->scale = 0;
    buf->busy = false;
}

static void buffer_release(void *data, struct wl_buffer *wl_buf) {
    (void)wl_buf;
    struct shm_buf *buf = data;
    buf->busy = false;
    struct app *app = buf->app;
    if (app->needs_render && app->visible && app->running) {
        app->needs_render = false;
        render_frame(app);
    }
}

static const struct wl_buffer_listener buffer_listener = {
    .release = buffer_release,
};

static bool ensure_shm_buf(struct app *app, struct shm_buf *buf, int scale) {
    if (buf->wl_buf && buf->scale == scale) return true;
    destroy_shm_buf(buf);

    int w = LOGICAL_W * scale;
    int h = LOGICAL_H * scale;
    int stride = w * 4;
    size_t size = (size_t)stride * (size_t)h;

    int fd = memfd_create("dictation-caret", MFD_CLOEXEC);
    if (fd < 0) return false;
    if (ftruncate(fd, (off_t)size) < 0) {
        close(fd);
        return false;
    }

    uint32_t *pixels = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (pixels == MAP_FAILED) {
        close(fd);
        return false;
    }

    struct wl_shm_pool *pool = wl_shm_create_pool(app->shm, fd, (int)size);
    close(fd);
    if (!pool) {
        munmap(pixels, size);
        return false;
    }

    struct wl_buffer *wl_buf =
        wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    if (!wl_buf) {
        munmap(pixels, size);
        return false;
    }

    wl_buffer_add_listener(wl_buf, &buffer_listener, buf);
    buf->app = app;
    buf->wl_buf = wl_buf;
    buf->pixels = pixels;
    buf->size = size;
    buf->width = w;
    buf->height = h;
    buf->scale = scale;
    buf->busy = false;
    return true;
}

static void draw_indicator(struct app *app, struct shm_buf *buf, uint64_t elapsed_ms) {
    const int w = buf->width;
    const int h = buf->height;
    const float inv_scale = 1.0f / (float)buf->scale;
    const float aa = (float)buf->scale;

    /* 3-dot traveling wave, 1.05 s period. */
    const float t = (float)(elapsed_ms % 1050ULL) / 1050.0f;
    const float two_pi = 6.28318530718f;

    float dot_x[3] = { 6.0f, 12.0f, 18.0f };
    float dot_y[3];
    float dot_r[3];
    float dot_a[3];
    const float pill_cx = (float)LOGICAL_W * 0.5f;
    const float pill_cy = (float)TOP_GAP + (float)PILL_H * 0.5f;
    const float pill_hy = (float)PILL_H * 0.5f - 0.5f;
    const float pill_span = (float)LOGICAL_W * 0.5f - 0.5f - pill_hy;

    for (int i = 0; i < 3; i++) {
        float sv = sinf(two_pi * t - (float)i * (two_pi / 3.0f));
        float s = 0.5f + 0.5f * sv;
        dot_y[i] = pill_cy - 1.35f * sv;
        dot_r[i] = 1.45f + 0.55f * s;
        dot_a[i] = 0.50f + 0.50f * s;
    }

    for (int py = 0; py < h; py++) {
        float ly = ((float)py + 0.5f) * inv_scale;
        uint32_t *row = buf->pixels + (size_t)py * (size_t)w;
        for (int px = 0; px < w; px++) {
            float lx = ((float)px + 0.5f) * inv_scale;

            /* Soft dark capsule backing so the dots stay legible on light and dark windows. */
            float qx = fmaxf(fabsf(lx - pill_cx) - pill_span, 0.0f);
            float d_pill = hypotf(qx, ly - pill_cy) - pill_hy;
            float cov_pill = clampf(0.5f - d_pill * aa, 0.0f, 1.0f);
            float a = cov_pill * 0.82f;
            float r = app->bg_r * a;
            float g = app->bg_g * a;
            float b = app->bg_b * a;

            /* Subtle 0.75 px accent rim along the pill edge. */
            float rim_cov = clampf(0.5f - fabsf(d_pill + 0.35f) * aa, 0.0f, 1.0f) * cov_pill;
            if (rim_cov > 0.0f) {
                float ra = rim_cov * 0.30f;
                r = app->fg_r * ra + r * (1.0f - ra);
                g = app->fg_g * ra + g * (1.0f - ra);
                b = app->fg_b * ra + b * (1.0f - ra);
                a = ra + a * (1.0f - ra);
            }

            /* Three animated dots. */
            for (int i = 0; i < 3; i++) {
                float d_dot = hypotf(lx - dot_x[i], ly - dot_y[i]) - dot_r[i];
                float cov = clampf(0.5f - d_dot * aa, 0.0f, 1.0f);
                if (cov > 0.0f) {
                    float da = cov * dot_a[i];
                    r = app->fg_r * da + r * (1.0f - da);
                    g = app->fg_g * da + g * (1.0f - da);
                    b = app->fg_b * da + b * (1.0f - da);
                    a = da + a * (1.0f - da);
                }
            }

            uint32_t ua = (uint32_t)lroundf(clampf(a, 0.0f, 1.0f) * 255.0f);
            uint32_t ur = (uint32_t)lroundf(clampf(r, 0.0f, 1.0f) * 255.0f);
            uint32_t ug = (uint32_t)lroundf(clampf(g, 0.0f, 1.0f) * 255.0f);
            uint32_t ub = (uint32_t)lroundf(clampf(b, 0.0f, 1.0f) * 255.0f);
            row[px] = (ua << 24) | (ur << 16) | (ug << 8) | ub;
        }
    }
}

static void frame_done(void *data, struct wl_callback *cb, uint32_t time_ms) {
    (void)time_ms;
    struct app *app = data;
    wl_callback_destroy(cb);
    app->frame_cb = NULL;
    if (app->visible && app->running) {
        render_frame(app);
    }
}

static const struct wl_callback_listener frame_listener = {
    .done = frame_done,
};

static void render_frame(struct app *app) {
    if (!app->visible) return;

    struct shm_buf *buf = NULL;
    for (int i = 0; i < 2; i++) {
        if (!app->bufs[i].busy) {
            buf = &app->bufs[i];
            break;
        }
    }
    if (!buf) {
        /* Both buffers are held by the compositor: wait for buffer_release. */
        app->needs_render = true;
        return;
    }

    if (!ensure_shm_buf(app, buf, app->scale)) {
        fprintf(stderr, "dictation-caret: failed to allocate shm buffer\n");
        app->exit_code = 1;
        app->running = false;
        return;
    }

    draw_indicator(app, buf, monotonic_ms() - app->anim_start_ms);

    app->frame_cb = wl_surface_frame(app->surface);
    wl_callback_add_listener(app->frame_cb, &frame_listener, app);

    buf->busy = true;
    wl_surface_set_buffer_scale(app->surface, app->scale);
    wl_surface_attach(app->surface, buf->wl_buf, 0, 0);
    wl_surface_damage_buffer(app->surface, 0, 0, buf->width, buf->height);
    wl_surface_commit(app->surface);
}

static void update_visibility(struct app *app) {
    bool want = app->im_active && app->indicator_on;
    if (want == app->visible) return;

    app->visible = want;
    app->needs_render = false;
    if (!want) {
        if (app->frame_cb) {
            wl_callback_destroy(app->frame_cb);
            app->frame_cb = NULL;
        }
        wl_surface_attach(app->surface, NULL, 0, 0);
        wl_surface_commit(app->surface);
    } else {
        app->anim_start_ms = monotonic_ms();
        render_frame(app);
    }
}

/* --- zwp_input_method_v2 listener --- */

static void flush_im_ack(struct app *app) {
    if (!app->im_ack_pending) return;
    app->im_ack_pending = false;
    if (!app->im || app->im_refused || !app->im_active) return;
    if (!app->pending_active || app->pending_deactivate) return;
    if (app->im_has_preedit || app->im_has_staged_edit) return;
    /* Sway only emits zwp_text_input_v3.done on an IM commit; without an
     * acknowledgement, Electron/Chromium stops sending caret rectangles across
     * windows. Only acknowledge an active, idle context with no preedit or
     * staged edit, coalesced to the newest done serial; real edits stay in
     * their own transactions. */
    zwp_input_method_v2_commit(app->im, app->im_serial);
}

static void im_activate(void *data, struct zwp_input_method_v2 *im) {
    (void)im;
    struct app *app = data;
    app->pending_active = true;
    app->pending_activate = true;
    app->pending_deactivate = false;
    app->im_ack_pending = false;
}

static void im_deactivate(void *data, struct zwp_input_method_v2 *im) {
    (void)im;
    struct app *app = data;
    app->pending_active = false;
    app->pending_activate = false;
    app->pending_deactivate = true;
    app->im_ack_pending = false;
}

static void im_surrounding_text(void *data, struct zwp_input_method_v2 *im,
                                const char *text, uint32_t cursor, uint32_t anchor) {
    (void)data; (void)im; (void)text; (void)cursor; (void)anchor;
}

static void im_text_change_cause(void *data, struct zwp_input_method_v2 *im, uint32_t cause) {
    (void)data; (void)im; (void)cause;
}

static void im_content_type(void *data, struct zwp_input_method_v2 *im,
                            uint32_t hint, uint32_t purpose) {
    (void)data; (void)im; (void)hint; (void)purpose;
}

static void im_done(void *data, struct zwp_input_method_v2 *im) {
    (void)im;
    struct app *app = data;
    app->im_serial++;
    bool activated = app->pending_activate;
    app->pending_activate = false;
    app->pending_deactivate = false;
    app->im_active = app->pending_active;

    if (!app->im_active) {
        app->im_has_preedit = false;
        app->im_has_staged_edit = false;
        app->im_ack_pending = false;
    } else {
        if (activated) {
            app->im_has_preedit = false;
            app->im_has_staged_edit = false;
        }
        app->im_ack_pending = !app->im_has_preedit && !app->im_has_staged_edit;
    }
    update_visibility(app);
}

static void im_unavailable(void *data, struct zwp_input_method_v2 *im) {
    (void)im;
    struct app *app = data;
    fprintf(stderr, "dictation-caret: input method unavailable (another IME is active or seat lost)\n");
    app->im_refused = true;
    app->im_active = false;
    app->pending_active = false;
    app->im_ack_pending = false;
    app->exit_code = 1;
    app->running = false;
}

static const struct zwp_input_method_v2_listener im_listener = {
    .activate = im_activate,
    .deactivate = im_deactivate,
    .surrounding_text = im_surrounding_text,
    .text_change_cause = im_text_change_cause,
    .content_type = im_content_type,
    .done = im_done,
    .unavailable = im_unavailable,
};

/* --- wl_surface listener (HiDPI scale via wl_compositor v6) --- */

static void surface_enter(void *data, struct wl_surface *surface, struct wl_output *output) {
    (void)data; (void)surface; (void)output;
}

static void surface_leave(void *data, struct wl_surface *surface, struct wl_output *output) {
    (void)data; (void)surface; (void)output;
}

static void surface_preferred_buffer_scale(void *data, struct wl_surface *surface, int32_t factor) {
    (void)surface;
    struct app *app = data;
    if (factor >= 1 && factor <= MAX_SCALE) {
        app->scale = factor;
    }
}

static void surface_preferred_buffer_transform(void *data, struct wl_surface *surface,
                                               uint32_t transform) {
    (void)data; (void)surface; (void)transform;
}

static const struct wl_surface_listener surface_listener = {
    .enter = surface_enter,
    .leave = surface_leave,
    .preferred_buffer_scale = surface_preferred_buffer_scale,
    .preferred_buffer_transform = surface_preferred_buffer_transform,
};

/* --- wl_registry listener --- */

static void registry_global(void *data, struct wl_registry *reg, uint32_t name,
                            const char *interface, uint32_t version) {
    struct app *app = data;
    if (strcmp(interface, wl_compositor_interface.name) == 0) {
        uint32_t v = version < 6 ? version : 6;
        app->compositor = wl_registry_bind(reg, name, &wl_compositor_interface, v);
    } else if (strcmp(interface, wl_shm_interface.name) == 0) {
        app->shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
    } else if (strcmp(interface, wl_seat_interface.name) == 0 && !app->seat) {
        app->seat = wl_registry_bind(reg, name, &wl_seat_interface, 1);
    } else if (strcmp(interface, zwp_input_method_manager_v2_interface.name) == 0) {
        app->im_manager = wl_registry_bind(reg, name, &zwp_input_method_manager_v2_interface, 1);
    }
}

static void registry_global_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data; (void)reg; (void)name;
}

static const struct wl_registry_listener registry_listener = {
    .global = registry_global,
    .global_remove = registry_global_remove,
};

/* --- stdin command handling --- */

static void handle_command(struct app *app, char *line) {
    size_t len = strlen(line);
    if (len > 0 && line[len - 1] == '\r') {
        line[--len] = '\0';
    }
    if (strcmp(line, "on") == 0) {
        app->indicator_on = true;
        update_visibility(app);
    } else if (strcmp(line, "off") == 0) {
        app->indicator_on = false;
        update_visibility(app);
    }
}

static void handle_stdin(struct app *app) {
    char tmp[128];
    for (;;) {
        ssize_t n = read(STDIN_FILENO, tmp, sizeof(tmp));
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) return;
            if (errno == EINTR) continue;
            app->exit_code = 1;
            app->running = false;
            return;
        }
        if (n == 0) {
            app->running = false;
            return;
        }
        for (ssize_t i = 0; i < n; i++) {
            char c = tmp[i];
            if (c == '\n') {
                app->stdin_buf[app->stdin_len] = '\0';
                handle_command(app, app->stdin_buf);
                app->stdin_len = 0;
            } else if (app->stdin_len + 1 < sizeof(app->stdin_buf)) {
                app->stdin_buf[app->stdin_len++] = c;
            }
        }
    }
}

int main(int argc, char **argv) {
    struct app app;
    memset(&app, 0, sizeof(app));
    app.running = true;
    app.scale = 1;
    parse_hex_color("f2777a", &app.fg_r, &app.fg_g, &app.fg_b);
    parse_hex_color("2d2d2d", &app.bg_r, &app.bg_g, &app.bg_b);

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--color") == 0 && i + 1 < argc) {
            if (!parse_hex_color(argv[++i], &app.fg_r, &app.fg_g, &app.fg_b)) {
                fprintf(stderr, "dictation-caret: invalid --color\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--bg") == 0 && i + 1 < argc) {
            if (!parse_hex_color(argv[++i], &app.bg_r, &app.bg_g, &app.bg_b)) {
                fprintf(stderr, "dictation-caret: invalid --bg\n");
                return 2;
            }
        } else {
            fprintf(stderr, "usage: dictation-caret [--color RRGGBB] [--bg RRGGBB]\n");
            return 2;
        }
    }

    signal(SIGINT, handle_signal);
    signal(SIGTERM, handle_signal);
    signal(SIGPIPE, SIG_IGN);

    int flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK);
    }

    app.display = wl_display_connect(NULL);
    if (!app.display) {
        fprintf(stderr, "dictation-caret: failed to connect to Wayland display\n");
        return 1;
    }

    app.registry = wl_display_get_registry(app.display);
    wl_registry_add_listener(app.registry, &registry_listener, &app);
    if (wl_display_roundtrip(app.display) < 0) {
        fprintf(stderr, "dictation-caret: Wayland roundtrip failed\n");
        wl_display_disconnect(app.display);
        return 1;
    }

    if (!app.compositor || !app.shm || !app.seat || !app.im_manager) {
        fprintf(stderr,
                "dictation-caret: missing Wayland globals (compositor=%d shm=%d seat=%d im=%d)\n",
                !!app.compositor, !!app.shm, !!app.seat, !!app.im_manager);
        wl_display_disconnect(app.display);
        return 1;
    }

    app.im = zwp_input_method_manager_v2_get_input_method(app.im_manager, app.seat);
    zwp_input_method_v2_add_listener(app.im, &im_listener, &app);

    /* Confirm the seat granted us the IME before creating a popup: wlroots
     * ignores get_input_popup_surface on an unavailable IM, so destroying that
     * popup later would trigger a Wayland invalid-object protocol error. */
    if (wl_display_roundtrip(app.display) < 0) {
        app.exit_code = 1;
        app.running = false;
    }

    if (app.running) {
        app.surface = wl_compositor_create_surface(app.compositor);
        wl_surface_add_listener(app.surface, &surface_listener, &app);

        /* Click-through: empty input region so pointer events reach the window beneath. */
        struct wl_region *empty = wl_compositor_create_region(app.compositor);
        wl_surface_set_input_region(app.surface, empty);
        wl_region_destroy(empty);

        app.popup = zwp_input_method_v2_get_input_popup_surface(app.im, app.surface);

        /* Commit initial unmapped state and process any immediate activate/unavailable events. */
        wl_surface_commit(app.surface);
        if (wl_display_roundtrip(app.display) < 0) {
            app.exit_code = 1;
            app.running = false;
        }
    }

    int wl_fd = wl_display_get_fd(app.display);

    while (app.running && !g_stop) {
        bool prepared = false;
        while (wl_display_prepare_read(app.display) != 0) {
            if (wl_display_dispatch_pending(app.display) < 0) {
                app.exit_code = 1;
                app.running = false;
                break;
            }
        }
        if (!app.running) break;
        prepared = true;

        if (g_stop) {
            wl_display_cancel_read(app.display);
            break;
        }

        flush_im_ack(&app);

        int flush_err = 0;
        if (wl_display_flush(app.display) < 0) {
            if (errno == EAGAIN) {
                flush_err = EAGAIN;
            } else {
                wl_display_cancel_read(app.display);
                app.exit_code = 1;
                app.running = false;
                break;
            }
        }

        struct pollfd fds[2] = {
            { .fd = wl_fd, .events = (short)(POLLIN | (flush_err == EAGAIN ? POLLOUT : 0)) },
            { .fd = STDIN_FILENO, .events = POLLIN },
        };

        int ret = poll(fds, 2, -1);
        if (ret < 0) {
            wl_display_cancel_read(app.display);
            if (errno == EINTR) continue;
            app.exit_code = 1;
            break;
        }

        if (fds[0].revents & POLLIN) {
            if (wl_display_read_events(app.display) < 0 ||
                wl_display_dispatch_pending(app.display) < 0) {
                app.exit_code = 1;
                app.running = false;
                break;
            }
            prepared = false;
        }
        if (prepared) {
            wl_display_cancel_read(app.display);
        }

        if (fds[0].revents & (POLLERR | POLLHUP)) {
            app.exit_code = 1;
            app.running = false;
            break;
        }
        if (fds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
            handle_stdin(&app);
        }
    }

    if (app.frame_cb) wl_callback_destroy(app.frame_cb);
    if (app.popup) {
        if (app.im_refused) {
            wl_proxy_destroy((struct wl_proxy *)app.popup);
        } else {
            zwp_input_popup_surface_v2_destroy(app.popup);
        }
    }
    if (app.surface) wl_surface_destroy(app.surface);
    zwp_input_method_v2_destroy(app.im);
    zwp_input_method_manager_v2_destroy(app.im_manager);
    destroy_shm_buf(&app.bufs[0]);
    destroy_shm_buf(&app.bufs[1]);
    wl_seat_destroy(app.seat);
    wl_shm_destroy(app.shm);
    wl_compositor_destroy(app.compositor);
    wl_registry_destroy(app.registry);
    wl_display_disconnect(app.display);
    return app.exit_code;
}
